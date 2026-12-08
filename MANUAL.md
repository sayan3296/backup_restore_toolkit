# Operating manual — backup_restore_toolkit

Worked examples for `backup.sh`, `verify.sh` and `restore.sh`.

`README.md` explains *why* the design is what it is. This file is the
cookbook: what to type, what you should see, and what to do when something
looks wrong.

The toolkit works on **any directory tree**, not just a home — `/etc`,
`/srv`, a data volume, another user's home. Several sources can share one
disk, each with its own history.

Throughout, the external disk is assumed to be mounted at
**`/run/media/$USER/MYSSD`** (Fedora's GNOME automount path) and the toolkit
lives in **`~/projects/ai-workspace/topics/backup_restore_toolkit`**. Substitute
your own paths.

**Backup paths have four levels**, and you need the innermost one for every
`--backup` argument:

```
/run/media/$USER/MYSSD/fedora-backup/$HOSTNAME/home-$USER/20261117-144802
└─ the disk ──────────┘ └─ fixed ───┘ └host─┘ └─ source ┘ └─ timestamp ──┘
```

The *source slug* comes from the source path: `/home/$USER` →
`home-$USER`, `/etc` → `etc`, `/srv/data` → `srv-data`. If you lose track,
point `--backup` at any parent and the script lists what it can find:

```bash
./restore.sh --backup /run/media/$USER/MYSSD/fedora-backup --target /tmp/x
```
```
[ERROR] ... is not a backup set, but it contains these - pass one of them to --backup:
    /run/media/$USER/MYSSD/fedora-backup/$HOSTNAME/etc/20261117-150000
    /run/media/$USER/MYSSD/fedora-backup/$HOSTNAME/home-$USER/20261117-144802
    /run/media/$USER/MYSSD/fedora-backup/$HOSTNAME/srv-data/20261117-151200
```

---

## Contents

1. [Before the first backup](#1-before-the-first-backup)
2. [Backup recipes](#2-backup-recipes)
3. [Verification recipes](#3-verification-recipes)
4. [Inspecting a backup without restoring](#4-inspecting-a-backup-without-restoring)
5. [Restore recipes](#5-restore-recipes)
6. [System metadata snapshots](#6-system-metadata-snapshots)
7. [Full disaster recovery onto a new Fedora machine](#7-full-disaster-recovery-onto-a-new-fedora-machine)
8. [Reading the output](#8-reading-the-output)
9. [Troubleshooting](#9-troubleshooting)
10. [Quick reference card](#10-quick-reference-card)

---

## 1. Before the first backup

### 1.0 Check prerequisites

Everything needed is on a default Fedora install. Run this once on any
machine you will back up *or restore* from — a minimal install, container or
rescue environment may be missing pieces:

```bash
sudo dnf install -y tar zstd coreutils findutils util-linux-core gawk \
                    acl attr policycoreutils libselinux-utils

# tar must be LINKED against libacl and libselinux, not merely accept the flags
ldd "$(command -v tar)" | grep -E 'libacl|libselinux'
```

If that `ldd` prints nothing, stop: `tar` will accept `--acls` and
`--selinux` and silently store nothing, and you will not find out until a
restore comes back with default permissions. See the Requirements table in
`README.md` for what each package is for and which are optional.

### 1.1 Find and mount the disk

```bash
lsblk -o NAME,FSTYPE,SIZE,LABEL,MOUNTPOINT
```

```
NAME        FSTYPE   SIZE LABEL    MOUNTPOINT
sda                  1.8T
└─sda1      exfat    1.8T MYSSD    /run/media/$USER/MYSSD
```

If it is not mounted, plug it in and open it once in Files, or mount it
manually. Confirm the filesystem the toolkit will actually write to:

```bash
findmnt -no FSTYPE,SIZE,AVAIL -T /run/media/$USER/MYSSD
```

`exfat` or `ntfs3` is expected. **`vfat` is refused** — its 4 GiB per-file
limit cannot hold the archives.

### 1.2 Decide what to leave out

Three exclude profiles ship with the toolkit, and `backup.sh` picks one for
you based on the source:

| Profile | File | Chosen when | Skips |
|---|---|---|---|
| `home` | `profiles/excludes-home.conf` | `--source` is a user's home directory | caches, trash, container storage, Flatpak data, VM images, browser caches |
| `system` | `profiles/excludes-system.conf` | anything else (default) | `/proc`, `/sys`, `/dev`, `/run`, `/tmp`, `/var/cache`, `/var/tmp`, crash dumps, container and VM image stores, swapfiles |
| `minimal` | `profiles/excludes-minimal.conf` | never automatic — ask for it | only `lost+found`, systemd scratch dirs and `.Trash-*` |

The preflight tells you which one it used:

```
Exclude profile ... home (auto-selected) -> excludes-home.conf
Exclude profile ... system (auto-selected) -> excludes-system.conf
Exclude profile ... minimal -> excludes-minimal.conf
```

Override it explicitly, or bring your own file:

```bash
./backup.sh --source /srv/photos --dest "$DISK" --profile minimal
./backup.sh --source /home/$USER --dest "$DISK" --excludes ./my-excludes.conf
```

> **Check the home profile before your first run.** If you keep anything you
> care about in `~/.local/share/containers` (podman volumes) or
> `~/.local/share/libvirt/images` (VM disks), delete those lines — otherwise
> they are silently not backed up.

Pattern rules in one line each:

| Pattern | Matches |
|---|---|
| `.cache` | only `<source>/.cache` |
| `*/.cache` | a `.cache` directory at any depth |
| `.config/*/Cache*` | `*` matches `/` too, so this also catches `.config/a/b/CacheX` |
| `/var/cache` | **absolute** — rewritten relative to the source, or dropped if outside it |
| `#.m2/repository` | commented out — not applied |

Absolute patterns are what make one system profile work for several sources.
With `--source /var`, `/var/cache` becomes `cache` and `/proc` is dropped;
with `--source /etc`, almost everything in the profile is dropped and you
are told so:

```
[INFO ] exclude profile 'system' (excludes-system.conf): 4 pattern(s) applied, 19 outside this source
```

Whatever actually applied is written into the backup as `excludes.used` —
read that file if a run skipped something you did not expect.

### 1.3 Sources that need root

`/etc`, `/var` and other users' homes are only fully readable by root.
`backup.sh` probes the source before it starts and refuses to proceed
silently:

```
!! Not running as root, and some entries under the source cannot be
!! read by $USER. They would be MISSING from the backup. Examples:
!!   /etc/grub2.cfg
!!   /etc/NetworkManager/system-connections/home-wifi.nmconnection
!! (checked to depth 4 only; there may be more deeper down)
!! Re-run with sudo to capture the whole tree.
Start backup anyway, knowing it will be incomplete? [y/N]
```

Answer `n` and re-run with `sudo`.

### 1.4 Dry-run the size question

```bash
cd ~/projects/ai-workspace/topics/backup_restore_toolkit
./backup.sh --source /home/$USER --dest /run/media/$USER/MYSSD --estimate
```

This prints free space on the disk and walks the source to report its
apparent size, then **stops at a confirmation prompt** — answer `n` if you
only wanted the numbers. `--estimate` is slow on a 221 GB tree; omit it on
routine runs and you just get `df` output.

### 1.5 Put a copy of the toolkit on the disk

The restore scripts have to exist on whatever machine you are restoring *to*.
Nothing does this for you:

```bash
cp -a ~/projects/ai-workspace/topics/backup_restore_toolkit \
      /run/media/$USER/MYSSD/fedora-backup-toolkit
```

Refresh that copy whenever you change the scripts.

---

## 2. Backup recipes

### 2.1 The normal run

```bash
cd ~/projects/ai-workspace/topics/backup_restore_toolkit
./backup.sh --source /home/$USER --dest /run/media/$USER/MYSSD
```

You get a preflight summary, the plaintext-credentials warning, and a
confirmation prompt. Then, one line per top-level directory:

```
[INFO ] top-level entries: 38 directories, 24 loose files/symlinks
[INFO ] part 000 [ROOTFILES]: creating 000--ROOTFILES.tar.zst
[INFO ] part 000 [ROOTFILES]: done in 1s, 24 object(s), 412KB
[INFO ] part 001 [.cache]: fully excluded, no archive written
[INFO ] part 002 [.config]: creating 002--.config.tar.zst
...
[INFO ] assembling manifest.tsv
[INFO ] running verify.sh --quick
[INFO ] backup ok: 34 part(s), 812493 object(s), 96GB, 0 warning(s), 0 failed part(s)
[INFO ] backup directory: /run/media/$USER/MYSSD/fedora-backup/$HOSTNAME/home-$USER/20261117-144802
```

**Write down that last path** — every other command takes it as `--backup`.

### 2.2 Unattended run (no prompts)

```bash
./backup.sh --source /home/$USER --dest /run/media/$USER/MYSSD --yes
```

Useful from a terminal you are walking away from. Without a TTY, `--yes` is
mandatory; otherwise the script refuses rather than hanging.

### 2.3 Label a run so you can recognise it later

```bash
./backup.sh --source /home/$USER --dest /run/media/$USER/MYSSD \
            --name pre-fedora44-upgrade --yes
```

Produces `.../fedora-backup/$HOSTNAME/home-$USER/20261117-144802_pre-fedora44-upgrade/`.

### 2.4 Back up something other than a home

`--source` is any directory. Each source gets its own slug directory on the
disk, so these can all live side by side:

```bash
DISK=/run/media/$USER/MYSSD

# one project tree out of a home
./backup.sh --source /home/$USER/projects --dest "$DISK"

# system configuration - needs root to read it all
sudo ./backup.sh --source /etc --dest "$DISK"

# a service's data directory
sudo ./backup.sh --source /var/lib/myapp --dest "$DISK"

# a data volume you want copied in full, no cleverness
sudo ./backup.sh --source /srv/photos --dest "$DISK" --profile minimal

# another user's home
sudo ./backup.sh --source /home/alice --dest "$DISK" --profile home
```

Resulting layout:

```
MYSSD/fedora-backup/$HOSTNAME/
├── etc/20261117-150000/
├── home-alice/20261117-152000/
├── home-$USER-projects/20261117-144802/
├── srv-photos/20261117-151200/
└── var-lib-myapp/20261117-150500/
```

A source with many top-level entries produces many small archives — `/etc`
gives about 200. That is intentional: it is what lets `--only ssh` read a
single 30 KB file instead of the whole backup.

### 2.5 Back up the root filesystem

```bash
sudo ./backup.sh --source / --dest "$DISK" --force
```

`--force` is required, and you should understand what you get: with
`--one-file-system` this captures the **root filesystem only**. Separate
mounts — `/home`, `/boot`, `/boot/efi` — are *not* included, and the result
is not a bootable system image. Back those up as their own sources:

```bash
sudo ./backup.sh --source /      --dest "$DISK" --force
sudo ./backup.sh --source /boot  --dest "$DISK"
./backup.sh      --source /home/$USER --dest "$DISK"
```

### 2.6 Trade CPU for space

```bash
# faster, bigger  (default is 3)
./backup.sh --source /home/$USER --dest /run/media/$USER/MYSSD --compress-level 1

# slower, smaller — worth it on a nearly-full disk
./backup.sh --source /home/$USER --dest /run/media/$USER/MYSSD --compress-level 12
```

zstd runs multi-threaded (`-T0`) regardless, so level 3 is rarely the
bottleneck — the disk usually is.

### 2.7 Use a different exclude list

Pick a different shipped profile:

```bash
./backup.sh --source /srv/photos --dest "$DISK" --profile minimal
./backup.sh --source /home/$USER --dest "$DISK" --profile system
```

Or keep your own list rather than editing a shipped profile:

```bash
cp profiles/excludes-home.conf my-excludes.conf
# ... edit my-excludes.conf ...
./backup.sh --source /home/$USER --dest "$DISK" --excludes ./my-excludes.conf
```

`--profile` and `--excludes` are mutually exclusive. Either way, the patterns
as actually applied — absolute ones already rewritten relative to the source
— are stored in the backup as `excludes.used`:

```bash
grep -v '^#' "$BK/excludes.used"          # what was applied
grep '^# dropped' "$BK/excludes.used"     # what did not apply to this source
```

### 2.8 Resume an interrupted run

If the disk was unplugged, the laptop slept, or you hit Ctrl-C, re-run the
same command with `--resume`:

```bash
./backup.sh --source /home/$USER --dest /run/media/$USER/MYSSD --resume --yes
```

```
Resuming .......... existing backup 20261117-144802
[INFO ] part 000 [ROOTFILES]: already present, skipped (--resume)
[INFO ] part 001 [.config]: already present, skipped (--resume)
[INFO ] part 002 [projects]: creating 002--projects.tar.zst
```

`--resume` continues the **most recent existing backup directory for this
host** — you do not have to name it. Completed parts are skipped; a
half-written `*.tar.zst.partial` is discarded and that part redone. The
manifest and checksums are rebuilt across all parts at the end, so the
resumed set is indistinguishable from one written in a single run.

With `--name`, only directories carrying that label are considered:

```bash
./backup.sh --source /home/$USER --dest "$DISK" --name pre-upgrade --resume --yes
```

If no previous directory exists, `--resume` simply starts a new backup and
says so.

### 2.9 Skip the automatic verification

```bash
./backup.sh --source /home/$USER --dest /run/media/$USER/MYSSD --no-verify --yes
```

Saves one full read-back of the archives. Only do this if you will run
`verify.sh` yourself afterwards — otherwise nothing has confirmed the data
actually landed on the disk.

---

## 3. Verification recipes

### 3.1 After every backup (already automatic)

`backup.sh` runs `verify.sh --quick` for you. It `sync`s, reads every archive
back off the disk and writes `SHA256SUMS`.

### 3.2 Routine check of an existing backup

```bash
./verify.sh --backup /run/media/$USER/MYSSD/fedora-backup/$HOSTNAME/home-$USER/20261117-144802
```

`--standard` is the default: checksums, plus every archive re-listed and
diffed against the `manifest.tsv` recorded at backup time.

```
[INFO ] part 000: checksum OK
[INFO ] part 000: contents match manifest (24 object(s))
...
[INFO ] standard verification finished: 0 failure(s), 0 drift item(s)
```

### 3.3 Is this months-old disk still readable?

```bash
./verify.sh --backup .../20261117-144802 --quick
```

The fastest meaningful check — proves every byte still reads back and
matches its recorded SHA256. This is the one to run before trusting an old
backup, and the one that catches a dying SSD.

### 3.4 Deep check: does the archive really hold the ACLs and contexts?

```bash
sudo ./verify.sh --backup .../20261117-144802 --deep
```

**Run it with `sudo`.** Unprivileged, the scratch extraction may not be able
to apply SELinux labels, and the script will tell you it skipped that check
rather than report a false mismatch.

```
[INFO ] --- deep: comparing against live source /home/$USER ---
[INFO ] part 003: identical to the live source
[WARN ] part 007: 412 difference(s) vs the live source (see verify.log)
[INFO ] --- deep: sampled metadata check (up to 200 file(s)) ---
[INFO ] sampled 198 file(s): 0 metadata mismatch(es)
[INFO ] deep verification finished: 0 failure(s), 2 drift item(s)
```

Differences against the live source are **drift**, not failure — the source
tree has legitimately changed since the backup was taken. Exit code 1 means
"drift only".

### 3.5 Deep check against a source that has moved

```bash
sudo ./verify.sh --backup .../20261117-144802 --deep --source /mnt/oldhome
```

### 3.6 Make the sampling heavier or turn it off

```bash
sudo ./verify.sh --backup .../20261117-144802 --deep --sample 2000   # thorough
sudo ./verify.sh --backup .../20261117-144802 --deep --sample 0      # tar --compare only
```

### 3.7 Verify from a script

```bash
if ./verify.sh --backup "$BK" --quick --yes >/dev/null 2>&1; then
    echo "backup intact"
else
    case $? in
        1) echo "warnings/drift only" ;;
        2) echo "VERIFICATION FAILED - do not trust this backup" ;;
        3) echo "bad invocation" ;;
    esac
fi
```

---

## 4. Inspecting a backup without restoring

### 4.1 What is in this backup?

```bash
./restore.sh --backup .../20261117-144802 --list
```

```
Backup .......... /run/media/$USER/MYSSD/fedora-backup/$HOSTNAME/home-$USER/20261117-144802
Taken on ........ $USER (2026-11-17T14:48:55+05:30)
Original source . /home/$USER (user $USER)
Status .......... ok
Objects ......... 812493

PART   ARCHIVE                                      TOP-LEVEL ENTRY
000    000--ROOTFILES.tar.zst                       ROOTFILES
002    002--.config.tar.zst                         .config
003    003--projects.tar.zst                        projects
```

`ROOTFILES` is the synthetic part holding loose files and symlinks that sat
directly in the source root (`.bashrc`, `.gitconfig`, …).

### 4.2 Find a specific file

`manifest.tsv` is tab-separated:
`part_id, type, mode, owner, group, size, mtime, path, link_target`

```bash
BK=/run/media/$USER/MYSSD/fedora-backup/$HOSTNAME/home-$USER/20261117-144802

# does it contain my ssh key?
grep -P '\t\.ssh/id_ed25519$' "$BK/manifest.tsv"

# every file under one project, with modes
awk -F'\t' '$8 ~ /^projects\/myrepo\//' "$BK/manifest.tsv" | cut -f3,4,6,8

# the 20 largest files
awk -F'\t' '$2=="-"' "$BK/manifest.tsv" | sort -t$'\t' -k6 -rn | head -20 | cut -f6,8

# how many objects per part
cut -f1 "$BK/manifest.tsv" | grep -v '^#' | uniq -c

# anything with a setuid bit
awk -F'\t' '$3 ~ /^..s/' "$BK/manifest.tsv" | cut -f3,4,8
```

Paths in the manifest are relative to **that backup's own source**, so the
same queries against a system backup drop the leading directory:

```bash
ETC=$DISK/fedora-backup/$HOSTNAME/etc/20261117-150000

# /etc/ssh/sshd_config is stored as "ssh/sshd_config"
grep -P '\tssh/sshd_config$' "$ETC/manifest.tsv" | cut -f3,4,6,8

# every root-only file captured (mode 0600 or 0400, owner root)
awk -F'\t' '$4=="root" && $3 ~ /^-r[w-]-------$/' "$ETC/manifest.tsv" | cut -f3,8

# which top-level entry is in which part, when you need --only
cut -f1,8 "$ETC/manifest.tsv" | grep -v '^#' | awk -F'\t' '{split($2,p,"/"); print $1, p[1]}' | uniq
```

### 4.3 What would a restore actually write?

```bash
./restore.sh --backup "$BK" --target /tmp/anywhere --only projects/myrepo --dry-run
```

`--dry-run` writes **nothing at all** — not even the target directory. It
lists the exact members the real run would extract.

### 4.4 What did the backup run complain about?

```bash
cat "$BK/backup.log"                 # the run as a whole
grep -c . "$BK"/logs/*.stderr        # per-part tar messages
cat "$BK/excludes.used"              # what this run actually skipped
cat "$BK/backup.meta"                # host, user/uid, SELinux mode, tool versions
```

---

## 5. Restore recipes

> **Use `sudo` for every real restore.** Only root can set file ownership and
> SELinux contexts. Running unprivileged is refused unless you add `--force`,
> which gives you a degraded restore where everything ends up owned by you
> with default labels.

### 5.1 Pull back one directory you deleted by accident

The common case. Restore it *beside* the real thing first, look at it, then
move it into place yourself:

```bash
BK=/run/media/$USER/MYSSD/fedora-backup/$HOSTNAME/home-$USER/20261117-144802

sudo ./restore.sh --backup "$BK" --target /home/$USER/restored \
                  --only projects/myrepo
```

Only the archive containing `projects` is opened. `projects/` is created with
its archived mode, owner, mtime, ACL and SELinux context — not with default
permissions.

```
[INFO ] part 003 [projects]: extracting 1 selected path(s)
[INFO ] part 003 [projects]: done
[INFO ] parent directory projects: metadata restored from the archive
[INFO ] restore complete: /home/$USER/restored
```

Then move it yourself once you are happy:

```bash
mv /home/$USER/restored/projects/myrepo /home/$USER/projects/myrepo
```

### 5.2 Restore several paths at once

`--only` is repeatable:

```bash
sudo ./restore.sh --backup "$BK" --target /home/$USER/restored \
                  --only projects/myrepo \
                  --only .config/nvim \
                  --only .ssh
```

### 5.3 Restore a single loose dotfile

```bash
sudo ./restore.sh --backup "$BK" --target /tmp/pick --only .bashrc
diff /tmp/pick/.bashrc /home/$USER/.bashrc
```

Loose root-level files live in the `ROOTFILES` part; you do not need to know
that — just give the path.

### 5.4 Restore one file in place, over the live copy

```bash
sudo ./restore.sh --backup "$BK" --target /home/$USER --only .gitconfig
```

`--only` restores do not require `--force` even though `/home/$USER` is
obviously non-empty — only a *whole-set* restore does. Existing files on the
selected paths are overwritten.

### 5.5 Restore everything into an empty directory

```bash
sudo ./restore.sh --backup "$BK" --target /mnt/newhome
```

### 5.6 Restore everything over an existing home

```bash
sudo ./restore.sh --backup "$BK" --target /home/$USER --force
```

`--force` is required here, deliberately. This **overwrites** files that
exist in both and **leaves alone** files that exist only in the target — it
is not a mirror, nothing gets deleted. Log out of the desktop session first;
restoring over a live session's dotfiles while it is running will confuse it.

### 5.7 Restore from a system-source backup (`/etc`, `/var/lib/...`)

Two things differ from the home recipes.

**`--only` paths are relative to that backup's own source.** For a backup of
`/etc`, the ssh config is `ssh`, **not** `etc/ssh`:

```bash
ETC=$DISK/fedora-backup/$HOSTNAME/etc/20261117-150000

./restore.sh --backup "$ETC" --list          # confirm the source it came from
sudo ./restore.sh --backup "$ETC" --target /tmp/etc-recovered \
                  --only ssh --only NetworkManager --yes
```

```
[INFO ] part 111 [NetworkManager]: extracting 1 selected path(s)
[INFO ] part 163 [ssh]: extracting 1 selected path(s)
[INFO ] restore complete: /tmp/etc-recovered
```

Two of roughly 200 archives were opened. Modes, ownership, mtimes and SELinux
contexts come back exactly as archived, including root-owned `0600` files
such as the NetworkManager connection profiles.

**Restore to a scratch directory, then copy back by hand.** Do *not* point
`--target` at the live `/etc`:

```bash
sudo diff -r /tmp/etc-recovered/ssh /etc/ssh
sudo cp -a --preserve=all /tmp/etc-recovered/ssh/sshd_config /etc/ssh/sshd_config
sudo restorecon /etc/ssh/sshd_config
```

Wholesale-replacing `/etc` drags in the backup host's `fstab`, `machine-id`,
network connections and user database. On the *same* machine after a
configuration mistake that is sometimes what you want; from a *different*
machine it is almost never correct.

The same reasoning applies to any service data directory — restore
`/var/lib/myapp` to a scratch path, stop the service, then move it into
place, rather than writing underneath a running daemon.

### 5.8 Restore under a different account name

The default already does the right thing when the username matches: tar
resolves the stored name `$USER` against the new machine's `/etc/passwd`, so
the files get whatever uid `$USER` has there. You only need a mapping when
the *name* differs:

```bash
sudo ./restore.sh --backup "$BK" --target /home/NEWUSER \
                  --map-owner USER:NEWUSER --map-group USER:NEWUSER --force
```

```
Ownership ....... by name, resolved on this host (e.g. $USER -> local $USER),
                  then chown USER -> NEWUSER, then chgrp USER -> NEWUSER
[INFO ] owner remap under /home/NEWUSER: 418229 path(s) USER -> NEWUSER
[INFO ] group remap under /home/NEWUSER: 418229 path(s) USER -> NEWUSER
```

The three cases, all supported:

| Situation | What to pass |
|---|---|
| Same username, **different uid** on the target | nothing — name resolution handles it |
| **Different username** | `--map-owner alice:bob --map-group alice:bob` |
| Old account **does not exist** here | `--map-owner 1000:bob` — the old side may be numeric |

`--map-group` is **not** implied by `--map-owner`. Pass only `--map-owner`
and you get `bob:alice`, which is usually not what you want:

```bash
# the old account no longer exists anywhere - match on its uid
sudo ./restore.sh --backup "$BK" --target /mnt/forensics \
                  --map-owner 1000:NEWUSER --map-group 1000:NEWUSER --force
```

Everything except ownership is untouched by the remap — modes, mtimes, ACLs
and SELinux contexts all survive it. Contexts port between users without
relabelling, because a home's `user_home_t` type carries no Linux username.

**What this cannot fix:** file *contents* that hard-code the old path. A
config holding `/home/alice` still holds it after restoring to `/home/bob`.
Check afterwards:

```bash
sudo grep -rIl '/home/alice' /home/bob | head
```

### 5.9 Keep the original numeric uid/gid

For a forensic or byte-exact restore, ignore names entirely:

```bash
sudo ./restore.sh --backup "$BK" --target /mnt/exact --numeric-owner
```

Cannot be combined with `--map-owner`/`--map-group`; the script refuses.

### 5.10 Restoring to a path other than the original

Stored SELinux contexts are correct for the path they came from. Restoring
`/home/$USER` content into `/mnt/newhome` keeps labels like `user_home_t`
that do not match that location's policy. The preflight tells you so:

```
SELinux ......... replay stored contexts
                  NOTE: target differs from the original path, so the
                  stored contexts may not match this location's policy.
                  Consider --restorecon.
```

Two ways to handle it:

```bash
# relabel from the target system's policy after extracting
sudo ./restore.sh --backup "$BK" --target /mnt/newhome --restorecon

# or skip context replay entirely and let the filesystem default apply
sudo ./restore.sh --backup "$BK" --target /mnt/newhome --no-selinux
```

When restoring back to the original path, use neither — the default verbatim
replay is exactly what you want.

### 5.11 Restore without root (degraded, for a quick look)

```bash
./restore.sh --backup "$BK" --target /tmp/peek --only projects/myrepo --force
```

```
[WARN ] running unprivileged: all restored files will belong to $USER and
        SELinux contexts will not be set
```

Fine for reading a file's contents. Never use this to restore anything you
intend to keep.

### 5.12 Confirm a restore was faithful

```bash
R=/home/$USER/restored
S=/home/$USER

# content
sudo diff -r --no-dereference "$S/projects/myrepo" "$R/projects/myrepo"

# modes, ownership, sizes, mtimes
cmp_meta() { ( cd "$1" && find . -printf '%p|%M|%U:%G|%s|%T@|%l\n' | sort ); }
diff <(cmp_meta "$S/projects/myrepo") <(cmp_meta "$R/projects/myrepo")

# SELinux contexts  (note: your `ls` is aliased to eza, so call it by path)
/usr/bin/ls -ZR "$R/projects/myrepo" | head

# ACLs
getfacl -R -p "$R/projects/myrepo" | head

# a restored git repo should report what the original reported
git -C "$R/projects/myrepo" status
```

---

## 6. System metadata snapshots

`collect-system-snapshot.sh` captures system configuration, packages, running services,
hardware info and environment without backing up file contents. It answers questions like
"what packages were installed?", "what services were enabled?", "what hardware did I have?"
during recovery or auditing.

A snapshot is **~1 MB of text files** — highly compressible. It includes raw
process listings (`ps aux`, which can expose secrets passed as command-line
arguments), the first 50 sorted environment variables, and an unredacted copy
of `~/.claude/settings.json` — review it before sharing with anyone.

### 6.1 Take a snapshot

```bash
cd ~/projects/ai-workspace/topics/backup_restore_toolkit
./collect-system-snapshot.sh --output ~/snapshot-$(date +%Y%m%d)
```

```
[2026-11-27 10:15:23] collecting packages
[2026-11-27 10:15:24] collecting system information
[2026-11-27 10:15:24] collecting services and timers
[2026-11-27 10:15:25] collecting running processes
[2026-11-27 10:15:25] collecting security information
[2026-11-27 10:15:25] collecting network configuration
[2026-11-27 10:15:26] collecting user accounts
[2026-11-27 10:15:26] collecting container information
[2026-11-27 10:15:27] collecting hardware information
[2026-11-27 10:15:27] collecting kernel information
[2026-11-27 10:15:28] collecting AI tool configuration
[2026-11-27 10:15:28] collecting cron configuration
[2026-11-27 10:15:29] collecting VPN configuration
[2026-11-27 10:15:30] collecting DMI information
[2026-11-27 10:15:31] collecting filesystem information
[2026-11-27 10:15:32] collecting memory and CPU information
[2026-11-27 10:15:33] collecting environment information
Snapshot complete: ~/snapshot-20261127
Total size: 1.2 MB
```

Output layout:

```
snapshot-20261127/
├── packages/              rpm-installed.tsv, flatpak-apps.tsv, snap-list.txt, repositories.txt
├── system/                os-release, uname.txt, lsblk.txt, mount-points.txt, fstab, crypttab
├── services/              systemd-units.tsv, timers.tsv, timers-detailed.txt
├── running/               processes.txt, systemd-status.txt
├── security/              selinux-status.txt, sudo-config.txt
├── network/               hostname.txt, nmcli-devices.txt, ip-config.txt
├── users/                 passwd, group, uid-gid-map.tsv
├── containers/            podman-ps.txt, podman-images.txt, podman-info.txt, docker-ps.txt, docker-images.txt
├── hardware/              lscpu.txt, lsmem.txt, lspci.txt, lsusb.txt
├── kernel/                cmdline.txt, loaded-modules.txt, sysctl.txt
├── ai/                    ollama-models.txt, claude-cli-config.txt, lmstudio-models.txt, comfyui-models.txt
├── cron/                  system-cron-d.txt, cron-directories.txt, user-crontabs.txt
├── vpn/                   netbird-status.txt, netbird-config.txt, openvpn-config.txt, wireguard-config.txt, networkmanager-vpn.txt
├── dmi/                   dmi-full.txt, dmi-summary.txt, firmware-info.txt, acpi-tables.txt, pci-devices-drivers.txt, usb-devices.txt, cpu-flags.txt, uefi-variables.txt
├── filesystems/           df-usage.txt, btrfs-info.txt, xfs-info.txt, lvm-info.txt, partition-details.txt, raid-info.txt, swap-info.txt
├── memory/                memory-summary.txt, cpu-details.txt, numa-info.txt
└── environment/           global-env.txt, shell-config-files.txt, system-env-files.txt, locale-tz.txt
```

### 6.2 Include system-only data with sudo

Some data (`/etc/fstab`, `/etc/crypttab`, full dmidecode) requires root:

```bash
sudo ./collect-system-snapshot.sh --output ~/snapshot-with-root --include-configs
```

### 6.3 Include journalctl logs

Optionally capture the last 50 systemd journal entries:

```bash
./collect-system-snapshot.sh --output ~/snapshot-with-logs --include-logs
```

### 6.4 Archive for external storage

Compress for backup onto the external SSD or for offline review:

```bash
tar czf /run/media/$USER/MYSSD/system-snapshot-$(date +%Y%m%d).tar.gz ~/snapshot-20261127
# or for Zstd compression (more space savings)
tar cf /run/media/$USER/MYSSD/system-snapshot-$(date +%Y%m%d).tar.zst \
    --use-compress-program 'zstd -T0' ~/snapshot-20261127
```

### 6.5 Inspect a snapshot

Query what packages were installed, what hardware you had, what services were running:

```bash
# All installed RPM packages (3600+ on a Fedora Workstation)
wc -l ~/snapshot-20261127/packages/rpm-installed.tsv
head ~/snapshot-20261127/packages/rpm-installed.tsv
```

```
3612 rpm-installed.tsv
name                          version             release             architecture
abattis-cantarell-fonts       0.304               2.fc43              noarch
acl                           2.3.2               2.fc43              x86_64
...
```

```bash
# How much RAM and what CPU?
cat ~/snapshot-20261127/memory/memory-summary.txt
```

```
# Memory Summary
              total        used        free      shared  buff/cache   available
Mem:           125Gi       32Gi        45Gi       2.0Gi        48Gi        92Gi
Swap:          8.0Gi          0B       8.0Gi
```

```bash
# What services are enabled/running?
awk '$NF ~ /enabled/ {print $1, $NF}' ~/snapshot-20261127/services/systemd-units.tsv | head
```

```
accounts-daemon.service enabled
avahi-daemon.service enabled
bluetooth.service enabled
...
```

```bash
# Did I have RAID or LVM?
head ~/snapshot-20261127/filesystems/raid-info.txt
head ~/snapshot-20261127/filesystems/lvm-info.txt
```

```bash
# What Ollama models had I downloaded?
cat ~/snapshot-20261127/ai/ollama-models.txt
```

```
# Ollama status
NAME                           SIZE     MODIFIED
llama2:latest                  3.8 GB   2 weeks ago
mistral:latest                 4.1 GB   1 week ago
neural-chat:latest             4.1 GB   3 days ago
```

```bash
# What cron jobs were running?
head -20 ~/snapshot-20261127/cron/user-crontabs.txt
```

```
## User: $USER (/home/$USER)
0 2 * * * /usr/bin/backup-home
30 */4 * * * /usr/local/bin/check-disk-space
```

### 6.6 Integrate with filesystem backup workflow

Take a snapshot **alongside** your filesystem backup to have both filesystem data and metadata:

```bash
DISK=/run/media/$USER/MYSSD

# 1. take a snapshot first
./collect-system-snapshot.sh --output ~/snapshot-backup-$(date +%Y%m%d) --include-configs --include-logs

# 2. archive the snapshot to the backup disk
tar czf "$DISK/system-snapshot-$(date +%Y%m%d).tar.gz" ~/snapshot-backup-*

# 3. do your filesystem backup (which also verifies)
./backup.sh --source /home/$USER --dest "$DISK"
./backup.sh --source /etc --dest "$DISK"

# 4. verify everything is on the disk
ls -lh "$DISK/system-snapshot-"*
./verify.sh --backup "$DISK/fedora-backup/$HOSTNAME/home-$USER/$(ls -1t "$DISK/fedora-backup/$HOSTNAME/home-$USER" | head -1)"
```

Now you have:
- **Filesystem backups:** `.tar.zst` archives with all file contents, modes, ACLs, SELinux contexts
- **System snapshot:** `.tar.gz` with all metadata — packages, services, hardware, environment

**During recovery:**
- Extract the filesystem backup to restore data
- Read the snapshot to know what packages to reinstall, what services to enable, what your hardware was

---

## 7. Full disaster recovery onto a new Fedora machine

Start-to-finish, assuming a fresh Fedora install and the SSD in hand.

```bash
# 1. the toolkit needs to exist here. Use the copy on the disk (§1.5).
sudo dnf install -y tar zstd acl policycoreutils attr
cp -a /run/media/ALTUSER/MYSSD/fedora-backup-toolkit ~/bktool
cd ~/bktool

# 2. see every backup set on the disk, whatever its source
find /run/media/ALTUSER/MYSSD/fedora-backup -name backup.meta -printf '%h\n' | sort
#    or let the script tell you:
./restore.sh --backup /run/media/ALTUSER/MYSSD/fedora-backup --target /tmp/x

BK=/run/media/ALTUSER/MYSSD/fedora-backup/$HOSTNAME/home-$USER/20261117-144802

# 3. confirm it is intact BEFORE relying on it
./verify.sh --backup "$BK" --quick
#    exit 0 required. exit 2 means do not trust it - try an older backup.

# 4. see what it holds
./restore.sh --backup "$BK" --list

# 5. rehearse
./restore.sh --backup "$BK" --target /home/NEWUSER --dry-run | head -50

# 6. restore for real, from a TTY (Ctrl-Alt-F3), not inside a desktop session
sudo ./restore.sh --backup "$BK" --target /home/NEWUSER \
                  --map-owner USER:NEWUSER --map-group USER:NEWUSER --force

# 7. if the username or path changed, relabel
sudo restorecon -R /home/NEWUSER

# 8. sanity checks
ls -la /home/NEWUSER | head
git -C /home/NEWUSER/projects/myrepo status
sudo /usr/bin/ls -Zd /home/NEWUSER/.ssh

# 9. restore the system pieces too, if you backed them up as their own sources
ETC=/run/media/ALTUSER/MYSSD/fedora-backup/$HOSTNAME/etc/20261117-150000
sudo ./restore.sh --backup "$ETC" --target /tmp/etc-recovered   # NOT over /etc
#    then copy back only the files you actually need, by hand
sudo diff -r /tmp/etc-recovered/ssh /etc/ssh
```

Step 9 deliberately restores `/etc` to a scratch directory rather than over
the live one. Wholesale-replacing `/etc` on a different machine mixes in the
old host's fstab, machine-id, network connections and user database — copy
back the specific files you want instead.

Step 6 runs from a TTY on purpose: overwriting `~/.config`, `~/.cache` and
the keyring of a *running* GNOME session is how you end up with a broken
desktop.

---

## 8. Reading the output

### Exit codes (all three scripts)

| Code | Meaning | What to do |
|---|---|---|
| `0` | success | nothing |
| `1` | warnings or drift only | read the log; usually benign (files changed during the backup, or the source moved on since) |
| `2` | the operation or verification **failed** | do not trust the backup; investigate |
| `3` | bad invocation or failed preflight | fix the command |

### Files inside a backup directory

| File | Use it for |
|---|---|
| `backup.meta` | which host/user/source/SELinux mode this came from |
| `parts.index` | which archive holds which top-level entry |
| `manifest.tsv` | the full inventory — grep it (§4.2) |
| `SHA256SUMS` | integrity reference, written on the first `--quick` run |
| `logs/<id>.stderr` | what tar said about one specific part |
| `backup.log`, `verify.log`, `restore.log` | run history |
| `excludes.used` | exactly what this run skipped |

### Messages you will see and should not worry about

| Message | Meaning |
|---|---|
| `part 001 [.cache]: fully excluded, no archive written` | the whole top-level entry matched the exclude list; no empty archive is created |
| `tar reported N file(s) changing during read` | normal when backing up a live home; the paths are in `logs/<id>.stderr` |
| `N difference(s) vs the live source` during `--deep` | the source changed since the backup; this is drift, not corruption |
| `not running as root: ... checks are limited` | run `sudo verify.sh --deep` if you want the SELinux check |

---

## 9. Troubleshooting

**`destination filesystem is vfat, whose 4 GiB maximum file size…`**
The disk is FAT32. Reformat the partition as exFAT (Windows-compatible) or
ext4 (Linux-only) — FAT32 cannot hold the archives.

**`backup directory already exists`**
You re-ran within the same second, or an earlier run was interrupted. Add
`--resume` to continue it, or just run again a moment later for a fresh one.

**`destination is not writable`**
The automount gave you a read-only mount, or an NTFS volume was left dirty by
Windows' fast startup. Boot Windows, shut it down fully (Shift-click Shut
down), and re-plug.

**Backup is very slow**
Check what it is chewing on: `tail -f "$BK/backup.log"`. Usually a VM image
or a container store that should be in your exclude profile. Dropping
`--compress-level` to 1 helps only if the CPU, not the USB bus, is the limit.

**`part NNN: tar failed with exit status 2`**
A real read error. Look at `logs/NNN.stderr`. Almost always a file the
running user cannot read — expected on a system source such as `/etc`, and
the fix is to re-run the whole backup under `sudo`. (The preflight probe
normally catches this before the run starts; it only samples to depth 4, so
something deeper can still surface here.) Otherwise exclude the path. The run
continues and the remaining parts still complete, but the backup is marked
`failed` in `backup.meta` — treat it as incomplete.

**`part NNN: CHECKSUM MISMATCH`**
The archive on disk no longer matches what was written. Treat the backup as
untrustworthy, check `dmesg` and the disk's SMART data, and take a new backup
to different media.

**`path not present in this backup: X`**
Your `--only` path is not in this set. Check spelling against the manifest —
it must be relative to the original source, so `projects/myrepo`, not
`/home/$USER/projects/myrepo` and not `~/projects/myrepo`. For an `/etc`
backup it is `ssh`, not `etc/ssh`.

**`... is not a backup set, but it contains these`**
You pointed `--backup` at a parent directory. Backup paths are four levels
deep (`.../fedora-backup/<host>/<source-slug>/<stamp>`); copy one of the
listed paths.

**A backup skipped something I expected it to keep**
Read `"$BK/excludes.used"` — that is the exact, already-translated pattern
list the run applied, and `backup.meta` records which profile it came from.
Re-run with `--profile minimal` or your own `--excludes` file.

**Were my dotfiles backed up?**
Yes — all of them, at every level. The source is enumerated with `find`, not
shell globbing, so there is no `.*` blind spot: loose dotfiles land in the
`ROOTFILES` part, dot-directories each become their own part, and anything
nested below comes along with tar's recursion. The only dotfiles absent are
the ones your profile names — `.cache` and friends under `home`. Confirm for
any specific file:

```bash
grep -P '\t\.ssh/id_ed25519$' "$BK/manifest.tsv"   # present = backed up
grep -v '^#' "$BK/excludes.used"                    # what was skipped
```

**Restored files are owned by the right name but the wrong group**
You passed `--map-owner` without `--map-group`. The two are independent by
design; pass both.

**`refusing to back up / without --force`**
Deliberate. `--source /` captures the root filesystem only, not `/home` or
`/boot`, and is not a bootable image. Back those up as separate sources, or
pass `--force` if the root filesystem alone is what you want.

**Restored files are all owned by me instead of the right users**
You ran without `sudo` and passed `--force`. Redo it as root.

**Restored files have the wrong SELinux label / services won't start**
You restored to a different path than the original. Run
`sudo restorecon -R <target>`, or redo the restore with `--restorecon`.

**`git status` shows everything as modified after a restore**
That should not happen — modes and nanosecond mtimes are preserved. If it
does, you almost certainly restored without root (ownership and modes got
rewritten). Redo as root.

---

## 10. Quick reference card

```bash
cd ~/projects/ai-workspace/topics/backup_restore_toolkit
DISK=/run/media/$USER/MYSSD
BK=$DISK/fedora-backup/$HOSTNAME/home-$USER/20261117-144802

# ---- BACKUP -------------------------------------------------------------
./backup.sh --source /home/$USER --dest "$DISK"                    # normal
./backup.sh --source /home/$USER --dest "$DISK" --yes              # no prompts
./backup.sh --source /home/$USER --dest "$DISK" --name pre-upgrade # labelled
./backup.sh --source /home/$USER --dest "$DISK" --resume           # continue
./backup.sh --source /home/$USER --dest "$DISK" --compress-level 12

# any source; each gets its own slug directory on the disk
sudo ./backup.sh --source /etc        --dest "$DISK"
sudo ./backup.sh --source /var/lib/myapp --dest "$DISK"
sudo ./backup.sh --source /srv/photos --dest "$DISK" --profile minimal
sudo ./backup.sh --source /home/alice --dest "$DISK" --profile home
sudo ./backup.sh --source /          --dest "$DISK" --force   # root fs only

# ---- FIND A BACKUP ------------------------------------------------------
find "$DISK/fedora-backup" -name backup.meta -printf '%h\n' | sort
./restore.sh --backup "$DISK/fedora-backup" --target /tmp/x    # lists the sets

# ---- VERIFY -------------------------------------------------------------
./verify.sh --backup "$BK" --quick            # is the media still good
./verify.sh --backup "$BK"                    # --standard, the default
sudo ./verify.sh --backup "$BK" --deep        # vs live source + ACL/SELinux

# ---- INSPECT ------------------------------------------------------------
./restore.sh --backup "$BK" --list
grep -P '\tprojects/myrepo/' "$BK/manifest.tsv" | cut -f3,4,6,8
./restore.sh --backup "$BK" --target /tmp/x --only projects/myrepo --dry-run

# ---- RESTORE ------------------------------------------------------------
sudo ./restore.sh --backup "$BK" --target /home/$USER/restored --only projects/myrepo
sudo ./restore.sh --backup "$BK" --target /mnt/newhome                 # all, empty target
sudo ./restore.sh --backup "$BK" --target /home/$USER --force         # all, over existing
sudo ./restore.sh --backup "$BK" --target /home/NEWUSER --force \
                  --map-owner USER:NEWUSER --map-group USER:NEWUSER    # renamed account
sudo ./restore.sh --backup "$BK" --target /mnt/newhome --restorecon    # relabel after

# ---- SYSTEM METADATA SNAPSHOT -----------------------------------------------
./collect-system-snapshot.sh --output ~/snapshot-$(date +%Y%m%d)       # basic
sudo ./collect-system-snapshot.sh --output ~/snapshot --include-configs # with /etc/fstab, /etc/crypttab
./collect-system-snapshot.sh --output ~/snapshot --include-logs         # with systemd journal

# inspect snapshot
cat ~/snapshot/memory/memory-summary.txt                                # how much RAM/swap
wc -l ~/snapshot/packages/rpm-installed.tsv                             # how many packages
awk '$NF ~ /enabled/' ~/snapshot/services/systemd-units.tsv | wc -l    # enabled services
head ~/snapshot/ai/ollama-models.txt                                    # what AI models
head ~/snapshot/cron/user-crontabs.txt                                  # cron jobs
cat ~/snapshot/dmi/cpu-flags.txt | grep avx                             # CPU capabilities

# archive for external storage
tar czf "$DISK/system-snapshot-$(date +%Y%m%d).tar.gz" ~/snapshot-*/    # gzip
tar cf "$DISK/system-snapshot-$(date +%Y%m%d).tar.zst" --use-compress-program 'zstd -T0' ~/snapshot-*/  # zstd
```

**Three rules worth remembering**

1. `sudo` for every real restore — without it you lose ownership and SELinux
   contexts.
2. `--quick` an old backup *before* you rely on it.
3. Restore beside the live tree first, look, then move it into place.
