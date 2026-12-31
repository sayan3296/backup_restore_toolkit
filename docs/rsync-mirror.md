# Rsync Mirror (companion scripts)

`rsync-backup.sh` and `rsync-restore.sh` are a **separate, simplified** alternative
to `backup.sh`/`restore.sh`, for when you want a fast, incremental copy instead of
a dated, fully metadata-faithful archive. `rsync-mirror.sh` is a third, related
script for copying straight to another host over ssh - see
[below](#rsync-mirrorsh-direct-host-to-host-copy).

## How this differs from the main toolkit

| | `backup.sh` / `restore.sh` | `rsync-backup.sh` / `rsync-restore.sh` |
|---|---|---|
| Mechanism | tar/zstd archives, one per top-level entry | plain rsync mirror (a real directory tree) |
| Repeat runs | full re-copy every time | incremental - only changed data transfers |
| History | one dated directory per run | a single mirror, updated in place (no history) |
| Ownership/ACLs/SELinux | always captured, inside the archive | **not attempted by default** - opt-in via `--preserve-acls-xattrs` |
| Destination | exFAT/NTFS only (vfat refused) | any destination (exFAT/NTFS, Linux-native, NAS) |

Pick the tar toolkit when you need faithful, dated backups of a system you might
restore elsewhere with full fidelity. Pick this one for quick, everyday mirroring
where speed and avoiding permission/SELinux friction matter more than history or
full metadata fidelity.

## Why no SELinux/ACL replay by default

ACLs and the SELinux context (stored as the `security.selinux` extended
attribute) are exactly what throws `Operation not permitted` / `lsetxattr failed`
errors when:
- you're not running as root (setting an xattr or changing ownership needs
  privilege), or
- the destination filesystem can't hold xattrs/ACLs at all (exFAT/NTFS via a
  typical Linux mount, for instance).

By default, these scripts only carry `perms`, `times`, hard/symlinks, and
(when run as root) `owner`/`group` - metadata every common filesystem can hold.
Pass `--preserve-acls-xattrs` when the destination is confirmed Linux-native
*and* you're running as root; otherwise expect it to fail per-file (rsync will
warn and continue rather than abort, but the contexts won't actually be set).

## On-disk layout

```
<DEST>/fedora-rsync-mirror/<host>/<source-slug>/
├── content/        the live mirrored tree
├── rsync.meta      key=value metadata for the most recent run
├── excludes.used   the exclude patterns actually applied, in rsync syntax
└── rsync.log       append-only log
```

`<host>` and `<source-slug>` are derived exactly like `backup.sh`'s own
(`/home/$USER` -> `home-$USER`), so a disk can hold both `fedora-backup/` (tar
sets) and `fedora-rsync-mirror/` (this tool) without colliding.

## Excludes: same profiles, translated syntax

Both scripts accept `--profile home|system|minimal` or `--excludes FILE`, reading
the *same* `profiles/excludes-home.conf` / `profiles/excludes-system.conf` /
`profiles/excludes-minimal.conf` files `backup.sh` uses - there is only one set
of exclude profiles to maintain.

Tar (with `--anchored`, what `backup.sh` uses) and rsync have **opposite**
anchoring defaults for a bare pattern, so the patterns are translated at runtime
(`translate_excludes_rsync()` in `lib/common.sh`), not reused verbatim:

| Pattern form | Tar meaning | Rsync meaning | Translation |
|---|---|---|---|
| Bare name, e.g. `.cache` | root only | any depth | prefix with `/` -> `/.cache` |
| `*/name`, e.g. `*/.cache` | any depth | n/a | strip the `*/` -> `.cache` |
| Multi-segment, e.g. `.config/*/Cache*` | root-anchored, `*` crosses `/` | root-anchored, `*` does *not* cross `/` | passed through; the rsync match is one path segment narrower than tar's, which is the correct rsync equivalent |
| Absolute, e.g. `/proc` | rewritten relative to the source root, dropped if outside | same rewrite, then the rules above | reuses the same rewrite/drop logic as `translate_excludes()` |

The translated result is written to `excludes.used` in the mirror directory, same
spirit as `backup.sh`'s own audit trail.

### On restore, patterns are read against the original source

An absolute pattern is only meaningful relative to some root. `rsync-restore.sh`
uses the **original source recorded in `rsync.meta`**, not the mirror's path on
the backup disk, so an exclude file reads the same at restore time as it did at
backup time: restoring a mirror of `/var` with `--profile system` applies
`/var/cache` as `cache/` inside `content/`.

A mirror whose `rsync.meta` has no usable `source` (hand-copied, or written by
an older version) cannot map absolute patterns onto its content. Restore warns
and drops them rather than refusing; relative patterns are unaffected, which
covers `excludes-home.conf` and `excludes-minimal.conf` entirely since neither
contains an absolute pattern. Every run logs how many patterns applied and how
many fell outside the root, so this is visible rather than silent.

## `--delete` is the one safety-relevant flag

Because there's no dated history here, `--delete` (mirror deletions too) means a
file removed from the source is gone from the backup on the *next sync*, with no
older snapshot to fall back to. It's off by default for that reason: without it,
the mirror only ever grows or updates existing files. Turn it on only once you're
comfortable this mirror isn't your only copy of anything irreplaceable - or use
`backup.sh` instead for anything where history matters.

## Quick examples

```bash
# First mirror of a home directory
./rsync/rsync-backup.sh --source /home/$USER --dest /run/media/$USER/MYSSD

# Re-run later - only changes transfer
./rsync/rsync-backup.sh --source /home/$USER --dest /run/media/$USER/MYSSD

# See what a run would do first
./rsync/rsync-backup.sh --source /home/$USER --dest /run/media/$USER/MYSSD --dry-run

# Restore everything into an empty staging directory, then compare before
# moving anything into place. Restoring straight into a home you are still
# using hits the non-empty-target guard (--force overrides it, but staging
# first lets you diff before you overwrite).
./rsync/rsync-restore.sh --backup /run/media/$USER/MYSSD/fedora-rsync-mirror/myhost/home-$USER \
  --target /var/tmp/restore-staging

# Restore just one project
./rsync/rsync-restore.sh --backup /run/media/$USER/MYSSD/fedora-rsync-mirror/myhost/home-$USER \
  --target /home/$USER --only projects/myrepo

# Inspect a mirror without restoring
./rsync/rsync-restore.sh --backup /run/media/$USER/MYSSD/fedora-rsync-mirror/myhost/home-$USER --list
```

## `rsync-mirror.sh` (direct host-to-host copy)

A third script, for when the destination isn't a disk but another machine
you can reach over ssh - the scripted form of the one-liners in
[docs/rsync-home-migration.md](rsync-home-migration.md). It assumes the
target user and home already exist on the destination and never creates
them.

How it differs from `rsync-backup.sh`:

| | `rsync-backup.sh` | `rsync-mirror.sh` |
|---|---|---|
| Destination | a disk, written into an isolated `content/` subfolder | another host, written **directly into a live directory** (normally its home) |
| Direction | local source -> local/mounted destination | push-only: run on the machine that has the data |
| Bookkeeping | `rsync.meta`, `excludes.used`, `rsync.log` kept alongside `content/` | a local log file only - nothing is left on the remote side |
| Safety checks | destination filesystem type, 4 GiB vfat warning, SELinux mode | ssh reachability, remote path must already exist, loopback self-sync guard |

It reuses the same `--profile`/`--excludes` machinery (and therefore the same
`profiles/excludes-*.conf` files and `translate_excludes_rsync()`), the same
`--delete` (off by default) and `--preserve-acls-xattrs` opt-ins, and the
same dry-run/confirm/post-sync-verify flow as `rsync-backup.sh`. It also adds
`--only RELPATH` (repeatable) for copying selected paths instead of the
whole source, the same `--relative`/`./` idiom `rsync-restore.sh --only` uses.

A custom `--excludes FILE` here must be in the same tar-exclude syntax as
`profiles/excludes-*.conf` (see the [translation table](#excludes-same-profiles-translated-syntax)
above) - **not** the rsync-native syntax from
[docs/rsync-home-migration.md](rsync-home-migration.md#5-reuse-an-exclusion-list).
Those two use opposite anchoring conventions for a bare pattern; feeding one
file to the wrong tool silently drops patterns instead of erroring.

If a directory this script needs to write into already exists on the
destination as a symlink (e.g. a stowed dotfile layout), rsync's default
behavior applies: the symlink is deleted and replaced with a real directory.
That stays contained to the correct destination path - it never writes
through the symlink to wherever it points - but it does mean the symlink
itself doesn't survive the sync.

```bash
# See what a full home sync to another laptop would do
./rsync/rsync-mirror.sh --target bob@new-laptop --dry-run

# Push your whole home to the same user's home on another laptop
./rsync/rsync-mirror.sh --target bob@new-laptop

# Push just two directories, preserving their paths
./rsync/rsync-mirror.sh --target bob@new-laptop --only Documents --only Projects

# Push into a specific path instead of the remote home, with ACLs/xattrs
./rsync/rsync-mirror.sh --source /srv/data --target bob@new-laptop:/srv/data \
  --preserve-acls-xattrs

# Re-run later - only changes transfer, same command as the first push
./rsync/rsync-mirror.sh --target bob@new-laptop

# Also remove files on the target that no longer exist at the source
./rsync/rsync-mirror.sh --target bob@new-laptop --delete

# Over a slow/metered link
./rsync/rsync-mirror.sh --target bob@new-laptop --compress

# A faithful copy of a data set - minimal profile skips almost nothing
./rsync/rsync-mirror.sh --source ~/Photos --target bob@new-laptop:Photos --profile minimal

# Use your own exclude list instead of a profile - tar-exclude syntax, e.g.
# a copy of profiles/excludes-home.conf with your own patterns added
./rsync/rsync-mirror.sh --target bob@new-laptop --excludes ~/my-rsync-excludes.conf

# Non-interactive (e.g. from another script or a scheduled job)
./rsync/rsync-mirror.sh --target bob@new-laptop --yes --no-verify
```
