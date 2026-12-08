# Rsync Mirror (companion scripts)

`rsync-backup.sh` and `rsync-restore.sh` are a **separate, simplified** alternative
to `backup.sh`/`restore.sh`, for when you want a fast, incremental copy instead of
a dated, fully metadata-faithful archive.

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

# Restore everything
./rsync/rsync-restore.sh --backup /run/media/$USER/MYSSD/fedora-rsync-mirror/myhost/home-$USER \
  --target /home/$USER

# Restore just one project
./rsync/rsync-restore.sh --backup /run/media/$USER/MYSSD/fedora-rsync-mirror/myhost/home-$USER \
  --target /home/$USER --only projects/myrepo

# Inspect a mirror without restoring
./rsync/rsync-restore.sh --backup /run/media/$USER/MYSSD/fedora-rsync-mirror/myhost/home-$USER --list
```
