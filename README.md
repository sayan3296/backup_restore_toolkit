<h1 align="center">Backup Restore Toolkit</h1>

<p align="center"><code>backup_restore_toolkit</code></p>

<p align="center">
  <strong>Back up Linux to a Windows-compatible drive without losing a single permission bit.</strong><br>
  <sub>Plus incremental rsync mirroring, and direct machine-to-machine migration over ssh.</sub>
</p>

<p align="center">
  <img alt="license" src="https://img.shields.io/badge/license-GPL--3.0-blue">
  <img alt="shell" src="https://img.shields.io/badge/written%20in-bash-4EAA25?logo=gnubash&logoColor=white">
  <img alt="platform" src="https://img.shields.io/badge/platform-Linux-informational">
  <img alt="dependencies" src="https://img.shields.io/badge/runtime%20deps-tar%20%2B%20zstd-lightgrey">
  <img alt="shellcheck" src="https://img.shields.io/badge/shellcheck-clean-brightgreen">
</p>

---

## ⚠️ The problem

You want your backup drive readable on Windows, so it's exFAT or NTFS. Those
filesystems cannot store UNIX ownership, modes, ACLs, or SELinux contexts — so
`rsync -a` and `cp -a` silently drop them. You find out at restore time.

## 📦 The approach

Metadata travels **inside** pax-format tar archives, which the destination
filesystem only ever sees as opaque files. Nothing depends on what exFAT can or
cannot represent.

```bash
tar --format=posix --acls --xattrs --xattrs-include='*' --selinux --sparse
```

One archive per top-level entry, so restoring a single project reads one small
file instead of streaming the whole backup. See
[docs/architecture.md](docs/architecture.md) for the full rationale.

---

## ▶️ See it run

```console
$ ./rsync/rsync-backup.sh --source /home/alice --dest /run/media/alice/MYSSD

Source ............ /home/alice (btrfs)
Mirror ............ /run/media/alice/MYSSD/fedora-rsync-mirror/thinkpad/home-alice/content (exfat)
Exclude profile ... home -> excludes-home.conf
Ownership ......... content only (not running as root)
ACLs / xattrs ..... not attempted
Delete mode ....... off - this mirror only ever grows/updates
SELinux ........... Enforcing
  Filesystem      Size  Used Avail Use% Mounted on
  /dev/sdb1       932G  214G  718G  23% /run/media/alice/MYSSD

[INFO ] exclude profile 'home' (excludes-home.conf): 28 pattern(s) applied, 0 outside this source
cd+++++++++ Documents/
>f+++++++++ Documents/notes.md
cd+++++++++ Projects/app/
>f+++++++++ Projects/app/main.go
[INFO ] rsync finished cleanly
[INFO ] verifying: dry-run diff between source and mirror
[INFO ] verify: mirror matches source (modulo excludes)
```

Every run tells you exactly what it will do before it does it, and verifies
itself afterwards. `--dry-run` shows the same preview and writes nothing.

---

## 🧭 Which tool do I want?

| | **tar toolkit** | **rsync companion** |
|---|---|---|
| | `backup.sh` `restore.sh` `verify.sh` | `rsync-backup.sh` `rsync-restore.sh` `rsync-mirror.sh` |
| Output | dated archive sets | one live mirror, updated in place |
| Repeat runs | full copy each time | only what changed |
| History | every run kept | none — latest state only |
| Metadata | always, inside the archive | opt-in, limited by the destination |
| Destination | exFAT / NTFS drive | any drive, **or another machine over ssh** |
| Use it for | archival backups you may restore elsewhere | everyday mirroring, laptop-to-laptop migration |

Both share one set of exclude profiles and the same safety model.

---

## 🚀 Quick start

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

<details>
<summary><strong>Rsync companion</strong> — incremental mirroring and host-to-host migration</summary>

A live mirror instead of dated archives, so re-runs transfer only what changed.
Needs two more packages; the core toolkit deliberately does not depend on them.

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

</details>

Run `<script> --help` for complete options.

---

## 📋 At a glance

**Scripts**

| Script | Does |
|---|---|
| `backup.sh` | create dated backup sets with metadata |
| `restore.sh` | restore whole sets or selective paths |
| `verify.sh` | verify backup integrity at three tiers |
| `collect-system-snapshot.sh` | capture 18 categories of system state |
| `rsync/rsync-backup.sh` | incremental mirror to a disk |
| `rsync/rsync-restore.sh` | restore from such a mirror |
| `rsync/rsync-mirror.sh` | copy straight to another host over ssh |
| `lib/common.sh` | shared helpers (sourced, not run) |

**Exclude profiles** (in `profiles/`, shared by both toolchains)

| Profile | For |
|---|---|
| `excludes-home.conf` | user home directories — skips caches, trash, VM images |
| `excludes-system.conf` | `/etc`, `/var`, `/srv` and other system trees |
| `excludes-minimal.conf` | near-empty, for data you want backed up in full |

**Properties you can rely on**

- **Read-only with respect to the source** — nothing ever writes to what you are backing up.
- **Selective restore is cheap** — one archive per top-level entry.
- **Any directory tree** — home, `/etc`, `/srv`, data volumes, several sources on one disk.
- **No Python, no borg, no restic** — POSIX shell, tar and zstd.
- **Tells you before it acts** — every run previews, confirms, then verifies itself.

**Deliberately not included:** encryption, incremental tar backups, snapshotting
of a live source. These are documented tradeoffs, not oversights — see
[docs/known-limitations.md](docs/known-limitations.md).

---

## 📚 Documentation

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
| [docs/rsync-mirror.md](docs/rsync-mirror.md) | The rsync companion scripts in detail |
| [docs/rsync-home-migration.md](docs/rsync-home-migration.md) | Raw rsync recipes for moving a home directory |
| [MANUAL.md](MANUAL.md) | Operational manual with worked examples and troubleshooting |

---

## ⚖️ License

GNU General Public License v3.0 — see [LICENSE](LICENSE)
