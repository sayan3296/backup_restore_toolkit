# Features

## Backup script

**`backup.sh`** — create a dated backup set

```bash
./backup.sh --source /home/$USER --dest /run/media/$USER/MYSSD
./backup.sh --source /etc --dest /run/media/$USER/MYSSD --profile system
./backup.sh --source /srv/data --dest /run/media/$USER/MYSSD --profile minimal
```

**Key capabilities:**
- Backs up any directory tree (home, /etc, /srv, data volumes)
- Automatic profile selection (home / system / minimal) or custom exclude file
- Compression level control (zstd 1-19, default 3)
- Resume mode: continue the most recent backup for this host
- Pre-backup size estimation (slow on large trees)
- Automatic quick verification after backup completes
- Explicit plaintext warning (archives are readable)

**Output:**
One archive per top-level entry, plus manifest, metadata, and logs in:
```
<dest>/fedora-backup/<host>/<source-slug>/<YYYYmmdd-HHMMSS>/
```

See [disk-layout.md](disk-layout.md) for structure.

---

## Restore script

**`restore.sh`** — restore whole sets or selected paths

```bash
./restore.sh --backup /path/to/backup --target /home/$USER
./restore.sh --backup /path/to/backup --target /home/$USER --only projects/myrepo
./restore.sh --backup /path/to/backup --list
```

**Key capabilities:**
- Restore entire backup set or selective paths with `--only` (repeatable)
- Ownership remapping: by name (default) or explicit old:new mapping
- Group remapping (not implied by owner remapping)
- SELinux context replay (default) or skip with `--no-selinux`
- Relabel restored paths with `--restorecon` (use when target differs from original)
- Dry-run mode (list what would be extracted; write nothing)
- Requires root for faithful ownership and SELinux restoration
- Cross-user restore: map alice to bob, or numeric uid to a local user

**Safety guardrails:**
- `--target` is always explicit, never defaults to the original path
- Whole-set restore into non-empty directory requires `--force`
- `--only` rejects absolute paths and `..`
- Unprivileged runs require `--force` and restore with degraded fidelity

See [restore-guide.md](restore-guide.md) for detailed examples.

---

## Verify script

**`verify.sh`** — three verification tiers

```bash
./verify.sh --backup /path/to/backup --quick
./verify.sh --backup /path/to/backup --standard    # default
./verify.sh --backup /path/to/backup --deep --source /original/source
```

**Verification tiers:**

| Tier | Checks | Catches |
|---|---|---|
| `--quick` | sync, read every archive off disk, compare against SHA256SUMS | failed writes, bit-rot, truncation, dying disk |
| `--standard` (default) | quick + re-list every archive and diff against manifest.tsv | archive corruption after verification writes |
| `--deep` | standard + tar --compare against live source + sampled content/mode/ACL/SELinux check | drift against source; proves contexts and ACLs really are inside archives |

**Exit codes:**
- `0` — pass
- `1` — drift or warnings only
- `2` — verification failed
- `3` — usage/preflight error

**Important:**
Only evidence that the **backup** is bad counts as a failure. Differences against the live source are drift, because the source is allowed to have changed since the backup was taken.

Run `sudo ./verify.sh --deep` for complete SELinux/ownership check — unprivileged runs cannot always apply contexts in scratch directories and will say so rather than reporting false mismatches.

---

## System snapshot script

**`collect-system-snapshot.sh`** — capture system metadata without backing up file contents

```bash
./collect-system-snapshot.sh --output /tmp/snapshot
sudo ./collect-system-snapshot.sh --output /tmp/snapshot --include-logs
./collect-system-snapshot.sh --output /tmp/snapshot --include-configs
```

**Captures 18 categories:**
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
- **Logs:** last 50 systemd journal entries (optional with `--include-logs`)

**Output:**
~1 MB of text files. This includes raw process listings (`ps aux`, which can
expose secrets passed as command-line arguments), the first 50 sorted
environment variables, and an unredacted copy of `~/.claude/settings.json` —
review the snapshot before sharing it with anyone. Compress with
`tar czf snapshot.tar.gz snapshot/` for archival or offline review (highly
compressible).

---

## Rsync mirror (companion scripts)

**`rsync-backup.sh`** / **`rsync-restore.sh`** — a separate, simplified alternative
to the tar toolkit: a single incrementally-updated mirror instead of dated
archives, with ACLs/xattrs/SELinux context off by default (opt-in via
`--preserve-acls-xattrs`) so it avoids the permission/SELinux friction those can
cause. Reuses the same exclude profiles as `backup.sh`, translated to rsync
syntax. Works with any destination, not just exFAT/NTFS. No dated history - see
[rsync-mirror.md](rsync-mirror.md) for the full comparison and usage.

```bash
./rsync/rsync-backup.sh --source /home/$USER --dest /run/media/$USER/MYSSD
./rsync/rsync-restore.sh --backup /run/media/$USER/MYSSD/fedora-rsync-mirror/myhost/home-$USER --target /home/$USER
```

---

## Shared library

**`lib/common.sh`** — shared utilities sourced by backup.sh, restore.sh, verify.sh, and rsync/rsync-backup.sh, rsync/rsync-restore.sh

Provides:
- Logging functions (info, warn, error)
- Exit code definitions
- Pre-flight environment checks
- Error handling and cleanup
- Path slug generation
- Validation helpers

Not executable on its own. Never writes outside caller-supplied backup directories or mktemp-created scratch directories.
