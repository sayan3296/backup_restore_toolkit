# backup_restore_toolkit

Metadata-preserving backup and restore toolkit for Linux with comprehensive system state snapshots.

**What it does:**
- Backs up any directory tree to a Windows-compatible external drive (exFAT/NTFS)
- Preserves ownership, file modes, ACLs, and SELinux contexts inside tar archives
- Restores with optional ownership/group remapping and SELinux relabeling
- Three-tier verification (quick/standard/deep)
- Captures system metadata snapshots: 18 categories (packages, services, hardware, environment)

**Why this design:**
exFAT/NTFS filesystems cannot store UNIX metadata, so we use pax-format tar archives. See [docs/architecture.md](docs/architecture.md) for design rationale.

## Quick start

```bash
# Install dependencies
sudo dnf install -y tar zstd coreutils findutils util-linux-core gawk acl attr policycoreutils libselinux-utils

# Back up a home directory
./backup.sh --source /home/$USER --dest /run/media/$USER/MYSSD

# Back up /etc (requires root)
sudo ./backup.sh --source /etc --dest /run/media/$USER/MYSSD

# Restore to another machine
sudo ./restore.sh --backup /path/to/backup --target /home/$USER

# Verify backup integrity
./verify.sh --backup /path/to/backup --standard

# Capture system state snapshot
./collect-system-snapshot.sh --output /tmp/snapshot
```

Rsync companion — a live mirror instead of dated archives, so re-runs
transfer only what changed. Needs two more packages; the core toolkit
above deliberately does not depend on them:

```bash
# Extra dependencies (openssh-clients only for rsync-mirror.sh)
sudo dnf install -y rsync openssh-clients

# Mirror a home directory to a disk (re-run later to pick up changes)
./rsync/rsync-backup.sh --source /home/$USER --dest /run/media/$USER/MYSSD

# Restore from that mirror into an empty staging directory, then compare
./rsync/rsync-restore.sh \
  --backup /run/media/$USER/MYSSD/fedora-rsync-mirror/myhost/home-$USER \
  --target /var/tmp/restore-staging

# Copy straight to another laptop over ssh - preview it first
./rsync/rsync-mirror.sh --target $USER@new-laptop --dry-run
```

Run `<script> --help` for complete options.

## Documentation

| Document | Contains |
|---|---|
| [docs/architecture.md](docs/architecture.md) | Design decisions, why tar/pax/metadata approach |
| [docs/design.md](docs/design.md) | Contributor guide: invariants, safety model, shared helpers, bash pitfalls |
| [docs/requirements.md](docs/requirements.md) | Dependencies and version requirements |
| [docs/features.md](docs/features.md) | Scripts overview and capabilities |
| [docs/disk-layout.md](docs/disk-layout.md) | Output directory structure and format |
| [docs/verification.md](docs/verification.md) | Verification tiers and what they check |
| [docs/restore-guide.md](docs/restore-guide.md) | Restore semantics, ownership mapping, SELinux |
| [docs/known-limitations.md](docs/known-limitations.md) | Current limitations and workarounds |
| [docs/rsync-mirror.md](docs/rsync-mirror.md) | Rsync mirror companion scripts: fast incremental alternative to tar-based backup |
| [MANUAL.md](MANUAL.md) | Operational manual with worked examples and troubleshooting |

## At a glance

**Scripts:**
- `backup.sh` — create dated backup sets with metadata
- `restore.sh` — restore whole sets or selective paths
- `verify.sh` — verify backup integrity at three tiers
- `collect-system-snapshot.sh` — capture 18 categories of system state
- `lib/common.sh` — shared utilities (sourced by others)

**Exclude profiles** (in `profiles/`):
- `profiles/excludes-home.conf` — for user home directories (skips caches, trash, VM images)
- `profiles/excludes-system.conf` — for `/etc`, `/var`, `/srv` and other system trees
- `profiles/excludes-minimal.conf` — near-empty, for data you want backed up in full

**Key properties:**
- Read-only with respect to the source (never modifies what you're backing up)
- One archive per top-level entry (selective restore reads only what it needs)
- Works with any directory tree (home, /etc, /srv, data volumes, multiple sources on one disk)
- The core toolkit needs no Python, no borg/restic; just POSIX shell, tar and zstd.
  An optional rsync-based companion lives in `rsync/` for fast incremental
  mirroring: `rsync-backup.sh`/`rsync-restore.sh` mirror to a disk, and
  `rsync-mirror.sh` copies straight to another host over ssh - see
  [docs/rsync-mirror.md](docs/rsync-mirror.md)
- No encryption (archives are readable; keep the disk physically secure)

## License

GNU General Public License v3.0 — see [LICENSE](LICENSE)
