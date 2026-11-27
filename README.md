# backup_restore_toolkit

Metadata-preserving backup of **any directory tree** on Fedora — a user home,
`/etc`, `/srv`, a data volume — onto a portable external SSD that **also has
to work with Windows**, plus restore and verification scripts.

Nothing in the toolkit is home-specific: `--source` takes any path, exclude
behaviour adapts to the kind of tree you point it at, and several different
sources can share one disk, each keeping its own history.

## Why archives and not rsync

The disk stays exFAT/NTFS so Windows can use it. Those filesystems cannot
store UNIX ownership, modes, ACLs or the `security.selinux` extended
attribute, so a plain file-tree copy (`rsync -a`, `cp -a`) **cannot** preserve
them. Here the metadata travels inside pax-format tar archives, which the
exFAT/NTFS filesystem only ever sees as opaque files.

The archives are written with:

```
tar --format=posix --acls --xattrs --xattrs-include='*' --selinux --sparse
```

`--format=posix` (pax) is the only format that can hold extended attributes,
and it also stores nanosecond mtimes. `--xattrs-include='*'` is mandatory:
tar's default is `user.*`, which would silently drop `security.selinux`,
`security.capability` and the `system.posix_acl_*` attributes.

One archive is written **per top-level entry** of the source, so restoring one
project does not mean streaming the whole backup.

## Scripts

| Script | Purpose |
|---|---|
| `backup.sh` | create a dated backup set |
| `restore.sh` | restore the whole set, or selected paths |
| `verify.sh` | three verification tiers; `backup.sh` runs `--quick` automatically |
| `collect-system-snapshot.sh` | capture system metadata snapshot: 18 categories, 63 files (~1 MB per snapshot) |
| `lib/common.sh` | shared helpers, sourced by the three above |
| `excludes-home.conf` | exclude profile for a user home directory |
| `excludes-system.conf` | exclude profile for `/etc`, `/var`, `/srv` and other system trees |
| `excludes-minimal.conf` | near-empty profile for data sets you want copied in full |
| `MANUAL.md` | operating manual: worked backup/restore examples, troubleshooting, quick reference |

Nothing in any of them writes to the source tree.

## System metadata snapshots

**`collect-system-snapshot.sh`** captures a comprehensive snapshot of system configuration
and state without backing up file contents. Run it alongside filesystem backups to answer
"what packages/services/hardware/environment were active?" during recovery.

```bash
./collect-system-snapshot.sh --output /tmp/snapshot    # normal run
sudo ./collect-system-snapshot.sh --output /tmp/snapshot   # for sudo-only system data
./collect-system-snapshot.sh --output /tmp/snapshot --include-logs   # adds systemd journal
./collect-system-snapshot.sh --output /tmp/snapshot --include-configs # adds /etc/fstab, /etc/crypttab
```

Captures 18 categories:
- **Packages:** rpm, flatpak, snap, repositories
- **System:** OS info, kernel, disks, mounts, fstab, crypttab
- **Services:** systemd units, timers with next-run times
- **Running:** processes (ps aux), systemd status
- **Security:** SELinux status, sudo config
- **Network:** hostname, NetworkManager, IP config
- **Users:** passwd, group, uid/gid mappings
- **Containers:** podman and docker status, images
- **Hardware:** CPU, memory, PCI, USB devices
- **Kernel:** cmdline, loaded modules, sysctl parameters
- **AI tools:** Ollama, Claude CLI, LM Studio, ComfyUI models
- **Cron:** system cron.d, hourly/daily/weekly/monthly scripts, user crontabs
- **VPN:** Netbird, OpenVPN, WireGuard, NetworkManager VPN
- **DMI:** dmidecode, firmware, ACPI tables, UEFI variables, PCI drivers, CPU flags
- **Filesystems:** df usage, btrfs info, xfs info, LVM, partition details, RAID status, swap
- **Memory:** RAM summary, CPU topology, NUMA info
- **Environment:** environment variables, shell configs, locale, timezone
- **Logs:** last 50 systemd journal entries (optional)

Output is **~1 MB text files**, no secrets or credentials. Compress with
`tar czf snapshot.tar.gz snapshot/` for archival or offline review (highly compressible).

## Requirements

Everything below is present on a default Fedora Workstation/Server install.
The list matters for a **minimal install, a container, or a rescue/live
environment**, which is exactly where you are most likely to be restoring.

```bash
sudo dnf install -y tar zstd coreutils findutils util-linux-core gawk \
                    acl attr policycoreutils libselinux-utils
```

| Package | Provides | Needed for |
|---|---|---|
| `tar` | `tar` (GNU ≥ 1.27, tested on 1.35) | everything. Must support `--xattrs-include`, `--acls`, `--selinux`, `--owner-map` |
| `zstd` | `zstd` | compression and decompression of every archive |
| `coreutils` | `sha256sum`, `stat`, `shuf`, `numfmt`, `realpath`, `df`, `du`, `sync`, `uname`, … | checksums, metadata reads, sampling |
| `findutils` | `find`, `xargs` | source enumeration, ownership remap |
| `util-linux-core` | `findmnt` | destination filesystem detection (the exFAT/vfat check) |
| `gawk` | `awk` | manifest parsing |
| `acl` | `getfacl`, `setfacl` | **optional** — only `verify.sh --deep` compares ACLs |
| `attr` | `getfattr` | **optional** — only `verify.sh --deep` compares SELinux xattrs |
| `policycoreutils` | `restorecon` | **optional** — only `restore.sh --restorecon` |
| `libselinux-utils` | `getenforce` | **optional** — reports the SELinux mode in the preflight |

The four optional ones degrade gracefully: the scripts check for them at the
point of use and say what they skipped rather than failing.

**`tar` itself must be linked against libacl and libselinux** — the
`--acls`/`--selinux` options exist but silently carry nothing otherwise.
Fedora's `tar` always is; a stripped-down container image may not be. Verify
before trusting a restore environment:

```bash
ldd "$(command -v tar)" | grep -E 'libacl|libselinux'
# expect a line for each; no output means ACLs and SELinux contexts
# will NOT be restored even though tar accepts the flags
```

No Python, no `rsync`, no `borg`/`restic`, and no network access at any point.

## Quick start

```bash
# 1. plug the disk in and find where it is mounted
lsblk -o NAME,FSTYPE,SIZE,LABEL,MOUNTPOINT

# 2. back up - any source works; several can share the disk
./backup.sh --source /home/$USER --dest /run/media/$USER/MYSSD
sudo ./backup.sh --source /etc     --dest /run/media/$USER/MYSSD
sudo ./backup.sh --source /srv/data --dest /run/media/$USER/MYSSD --profile minimal

# 3. verify properly afterwards (quick already ran as part of the backup)
BK=/run/media/$USER/MYSSD/fedora-backup/<host>/home-$USER/<stamp>
./verify.sh --backup "$BK" --standard

# 4. on the other Fedora machine: inspect, then restore
#    (point --backup at any parent and it lists the sets it can see)
./restore.sh --backup /run/media/$USER/MYSSD/fedora-backup --target /tmp/x
./restore.sh --backup "$BK" --list
sudo ./restore.sh --backup "$BK" --target /home/$USER

# selective restore of one directory
sudo ./restore.sh --backup "$BK" --target /home/$USER --only projects/myrepo
```

Run `<script> --help` for the full option list, and see **`MANUAL.md`** for
worked examples of every common backup and restore situation.

## Working with any source

### Exclude profiles

What is worth skipping depends on the tree. Three profiles ship with the
toolkit, and `backup.sh` picks one automatically — `home` when `--source` is
a user's home directory (matched against `getent passwd`), `system`
otherwise. Override with `--profile home|system|minimal`, or supply your own
file with `--excludes FILE`. The chosen profile is printed in the preflight
and recorded in `backup.meta`.

A profile may write patterns as **absolute paths**. Those are rewritten
relative to the source root before tar sees them, and dropped when they fall
outside it. That is what lets one system profile serve `--source /`,
`--source /var` and `--source /var/lib` alike: backing up `/var` turns
`/var/cache` into `cache`, while `/proc` is simply dropped as irrelevant. The
translated result is saved in every backup as `excludes.used`, so you can
always see exactly what applied to a given run. Relative patterns are passed
through unchanged.

### Sources that need root

`/etc`, `/var` and other users' homes are only fully readable by root.
`backup.sh` probes the source before starting (to depth 4) and, if it finds
entries the current user cannot read, says so with examples and asks you to
confirm before producing a knowingly incomplete backup. Running it under
`sudo` makes the warning go away and captures the whole tree.

### `--source /`

Refused unless you pass `--force`. With `--one-file-system` it captures the
**root filesystem only** — separate mounts such as `/home` and `/boot` are
not included, and the result is not a bootable system image. Back those up as
their own sources.

## Layout on the disk

```
<DEST>/fedora-backup/<host>/<source-slug>/<YYYYmmdd-HHMMSS>/
├── backup.meta      # source, slug, profile, host, user/uid, SELinux mode, versions, counts
├── excludes.used    # the exclude patterns as actually applied, after translation
├── parts.index      # part_id <TAB> archive filename <TAB> top-level entry name
├── parts/
│   ├── 000--ROOTFILES.tar.zst    # loose files/symlinks in the source root
│   ├── 002--.config.tar.zst
│   └── 003--projects.tar.zst
├── manifest.tsv     # every object stored: part, type, mode, owner, group, size, mtime, path, link
├── SHA256SUMS       # written by verify.sh --quick from a real read-back
├── logs/<id>.stderr # per-part tar output
├── backup.log
└── verify.log
```

`manifest.tsv` is generated by listing the finished archives, so it is by
construction an exact record of what was stored — it cannot drift from the
archives through a mistake in exclude handling.

**Dotfiles are included, at every level.** The source is enumerated with
`find`, not shell globbing, so there is no `.*` blind spot: loose dotfiles in
the source root (`.bashrc`, `.gitconfig`) go into the `ROOTFILES` part,
dot-directories (`.ssh`, `.config`, `.local`) each become their own part, and
dotfiles nested anywhere below are carried by tar's normal recursion. The
*only* dotfiles missing from a backup are the ones your exclude profile names
explicitly — with the `home` profile that means `.cache` and the other
regenerable caches listed in `excludes-home.conf`. Check `excludes.used`
inside any backup to see exactly what was skipped.

The **source slug** (`/home/$USER` → `home-$USER`, `/etc` → `etc`,
`/srv/data` → `srv-data`) is what keeps several sources apart on one disk.
Each gets its own history, `--resume` continues the right one, and
`restore.sh --list` is never ambiguous about what it is showing you.

A top-level entry that is entirely excluded produces no archive at all (you
will see `fully excluded, no archive written` in the log).

One archive is written per top-level entry, so a source like `/etc` with ~200
entries produces ~200 small archives. That is harmless — and it is what makes
`--only ssh` read one 30 KB file instead of the whole backup — but expect a
busy `parts/` directory on such sources.

## Verification tiers

| Tier | Checks | Catches |
|---|---|---|
| `--quick` | `sync`, read every archive back off the disk, compare against `SHA256SUMS` (written on the first run) | failed writes, bit-rot, truncation, a dying disk |
| `--standard` (default) | quick + re-list every archive and diff against `manifest.tsv` | an archive no longer containing what was recorded |
| `--deep` | standard + `tar --compare` against the live source + a sampled content/mode/ACL/SELinux check | drift against the source; proves contexts and ACLs really are inside the archives |

Exit codes: `0` pass, `1` drift or warnings only, `2` verification failed,
`3` usage/preflight error.

Only evidence that the **backup** is bad counts as a failure. Differences
against the live source are drift, because the source is allowed to have
changed since the backup was taken.

Run `sudo ./verify.sh --deep` for a complete SELinux/ownership check —
unprivileged runs cannot always apply contexts in the scratch directory and
will say so instead of reporting a false mismatch.

## Restore semantics

**Ownership — remap to the restoring user.** Archives store owner *names*
alongside numeric ids. Extracting as root resolves `$USER` against the target
machine's `/etc/passwd`, so the files end up owned by whatever uid that user
has there. Nothing else is needed for the normal case.

- Different account name on the target: `--map-owner USER:bob`
  (and `--map-group` if needed). This is an explicit `chown` pass after
  extraction, scoped to the paths this run restored and matched on the old
  owner. GNU tar's `--owner-map` is a create-time option and has no effect on
  extraction, which is why it is done this way.
- `--numeric-owner` keeps the original numeric ids instead.
- Running unprivileged is refused unless you pass `--force`, because ownership
  and SELinux contexts cannot be set without root.

**Source and target users do not have to match.** Three cases, all supported:

| Situation | What to do |
|---|---|
| Same username, **different uid** on the target | Nothing. Name resolution handles it — the files get the local uid for that name |
| **Different username** (`alice` → `bob`) | `--map-owner alice:bob --map-group alice:bob` |
| Source account **does not exist** on the target | `--map-owner 1000:bob` — the old side may be a numeric id |

`--map-group` is deliberately *not* implied by `--map-owner`; pass both unless
you want the group left alone. SELinux contexts port cleanly between users:
a home's `user_home_t` type carries no Linux username, so no relabelling is
needed when only the account differs. What the toolkit **cannot** fix is
content that hard-codes the old path — a config file containing
`/home/alice` still says `/home/alice` after restoring to `/home/bob`. Grep
for the old path after a cross-user restore.

**SELinux.** Stored contexts are replayed verbatim by default. That is correct
when restoring to the original path. When restoring somewhere else, the stored
labels may not match that location's policy — the preflight summary says so
and suggests `--restorecon`, which relabels the restored paths afterwards.
`--no-selinux` skips context replay entirely.

**Selective restore.** `--only projects/myrepo` opens only the archive holding
`projects`. Parent directories that the restore has to create (`projects/`
here) get their archived mode, owner, mtime, ACL and SELinux context applied
afterwards, so they are not left with default permissions. Parents that
already exist in the target are not touched.

**Git repositories.** Modes, owners and nanosecond mtimes are reproduced
exactly, so a restored repository's worktree and `.git` are stat-identical and
`git status` reports the same thing it reported on the source.

**Guardrails.** `--target` is always explicit and never defaults to the
original path. A whole-set restore into a non-empty directory needs `--force`.
`--only` rejects absolute paths and `..`. `--dry-run` writes nothing at all,
not even the target directory.

## Known limitations

- **Live source.** `backup.sh` reads the live tree (no btrfs snapshot), so a
  file written during the run can be archived half-consistent. tar's "file
  changed as we read it" is logged as a warning with the affected paths in
  `logs/<id>.stderr`, not treated as a failure. Avoid backing up while a VM,
  database or browser is actively writing — or exclude those paths.
- **Hardlinks across top-level directories** become independent copies,
  because each top-level entry is a separate archive. Hardlinks *within* one
  top-level entry are preserved.
- **No incremental and no deduplication.** Every run writes the whole data
  set. Old backups are never deleted by these scripts — prune them yourself.
- **No encryption.** Everything in the source, including SSH/GPG keys and API
  tokens, lands on the disk in readable form. `backup.sh` warns about this at
  every run. The `0600`/`0700` modes it sets have no effect on exFAT/NTFS,
  which have no permission bits. Keep the disk physically secure.
- **Filenames containing a newline** cannot be represented in the line-based
  `manifest.tsv`. Backslash, tab and newline are escape-quoted (`\\`, `\t`,
  `\n`) the way GNU tar's `--quoting-style=escape` does, but a symlink whose
  *name* contains the literal string `" -> "` would be split wrongly in the
  manifest. The archives themselves handle all of these correctly; only the
  manifest's rendering is affected.
- **vfat/FAT32 destinations are refused** — the 4 GiB file-size cap cannot
  hold the archives. exFAT and NTFS are fine.

## Tested

Verified end to end on Fedora 43 (SELinux Enforcing, GNU tar 1.35, zstd 1.5.7).

**Home-shaped source:** a synthetic tree with a git repository, an ACL'd file,
a non-default SELinux context, a setgid directory, a 0400 file, a symlink, a
hardlink pair, a sparse file, a filename with a space, and an excluded
directory — including a full round trip through a real loop-mounted **exFAT**
filesystem. Content, modes, owners, nanosecond mtimes, ACLs, SELinux contexts,
hardlinks and sparseness all came back identical, and the restored git
repository reported the same status as the source.

**System source:** a real `/etc` (16 156 objects, 200 parts) backed up as
root, `verify.sh --standard` clean, then a selective restore of `--only ssh
--only NetworkManager` — which read 2 of the 200 archives. Modes, ownership,
nanosecond mtimes and SELinux contexts matched the live `/etc`, and
root-owned `0600` files came back correctly. Unprivileged, the preflight
probe correctly identified the root-only files that would have been missed.

**Multiple sources on one disk:** home-shaped, `/var`-shaped and a plain data
tree backed up to the same destination, each landing under its own slug with
its own history, and `--resume` correctly continuing the right one when two
were taken in the same second.

**Exclude translation:** checked for `--source /`, `/var`, `/var/lib` and
`/etc` — 23/0, 16/7, 9/14 and 4/19 patterns applied/dropped respectively.
