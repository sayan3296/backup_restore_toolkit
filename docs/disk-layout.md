# Backup Disk Layout

## Directory structure

```
<DEST>/fedora-backup/<host>/<source-slug>/<YYYYmmdd-HHMMSS>/
├── backup.meta      # source, slug, profile, host, user/uid, SELinux mode, versions, counts
├── excludes.used    # the exclude patterns as actually applied, after translation
├── parts.index      # part_id <TAB> archive filename <TAB> top-level entry name
├── parts/
│   ├── 000--ROOTFILES.tar.zst    # loose files/symlinks in the source root
│   ├── 002--.config.tar.zst
│   ├── 003--projects.tar.zst
│   └── ...
├── manifest.tsv     # every object stored: part, type, mode, owner, group, size, mtime, path, link
├── SHA256SUMS       # written by verify.sh --quick from a real read-back
├── logs/
│   ├── 000.stderr   # per-part tar stderr output
│   ├── 001.stderr
│   └── ...
├── backup.log       # overall backup run log
└── verify.log       # verification results (written by verify.sh)
```

## Multiple sources on one disk

The *source slug* keeps different sources apart. Derived from the source path:
- `/home/$USER` → `home-$USER`
- `/etc` → `etc`
- `/srv/data` → `srv-data`

Each source gets its own history directory tree:
```
<DEST>/fedora-backup/myhost/
├── home-alice/
│   ├── 20261127-120000/
│   ├── 20261127-150000/
│   └── 20261128-093000/
├── etc/
│   ├── 20261127-121000/
│   └── 20261128-094000/
└── srv-data/
    └── 20261127-122000/
```

This prevents:
- Collisions when several sources are backed up on the same disk
- `--resume` from latching onto the wrong source's directory
- Ambiguity in `restore.sh --list` output

## Files per archive entry

### backup.meta

Metadata about the backup run:
```
source=/home/alice
source_slug=home-alice
profile=home
hostname=myhost
user=alice
uid=1000
selinux_enforcing=yes
backup_sh_version=1.0.0
verify_sh_version=1.0.0
restore_sh_version=1.0.0
archive_count=4
archive_total_size=1234567
compression_level=3
timestamp=2026-11-27T21:56:20+05:30
```

### excludes.used

The exclude patterns **as actually applied** to this backup, after translation:

```
# patterns applied
.cache
.npm/_cacache
.cargo/registry/cache

# patterns dropped (outside source)
/proc  (outside source)
/sys   (outside source)
```

This shows exactly what was excluded, so you can audit or replicate the exclude behavior.

### parts.index

Tab-separated: part_id, archive filename, top-level entry name

```
000	000--ROOTFILES.tar.zst	ROOTFILES
001	001--.bashrc.tar.zst	.bashrc
002	002--.config.tar.zst	.config
003	003--projects.tar.zst	projects
```

Tells restore.sh which archive corresponds to which top-level entry.

### manifest.tsv

A complete, exact record of **what was stored** in the archives. One line per object.

Tab-separated columns:
1. part_id
2. object_type (file, directory, symlink, etc)
3. mode (octal)
4. owner
5. group
6. size
7. mtime (seconds since epoch)
8. path (relative to source)
9. link_target (for symlinks; empty otherwise)

Example:
```
003	dir	0755	alice	alice	4096	1700000000	projects
003	file	0644	alice	alice	1234	1700000001	projects/myrepo
003	file	0755	alice	alice	567	1700000002	projects/myrepo/script.sh
003	symlink	0777	alice	alice	0	1700000003	projects/link -> myrepo
```

Generated from the **finished archives**, so it is by construction an exact record of what was stored. It cannot drift from the archives through a mistake in exclude handling.

### SHA256SUMS

Checksums of every archive, written by `verify.sh --quick` on the first verification run.

```
a1b2c3d4... 000--ROOTFILES.tar.zst
e5f6g7h8... 001--.bashrc.tar.zst
i9j0k1l2... 002--.config.tar.zst
m3n4o5p6... 003--projects.tar.zst
```

Subsequent verifications re-read the archives and compare against these checksums to detect corruption, bit-rot, or truncation.

### logs/

Per-part stderr output from tar, one file per archive. Contains tar warnings about files changed during the backup, permission issues, etc.

```
logs/000.stderr
logs/001.stderr
logs/002.stderr
logs/003.stderr
```

### backup.log

Overall backup run log with timestamps and summaries:

```
2026-11-27 21:56:20 [INFO ] backup.sh 1.0.0 starting
2026-11-27 21:56:20 [INFO ] source=/home/alice dest=...
2026-11-27 21:56:20 [INFO ] exclude profile 'home' (excludes-home.conf): 15 pattern(s) applied, 0 outside this source
2026-11-27 21:56:20 [INFO ] top-level entries: 25 directories, 2 loose files/symlinks
2026-11-27 21:56:20 [INFO ] part 000 [ROOTFILES]: creating 000--ROOTFILES.tar.zst
...
```

## Dotfiles inclusion

**Dotfiles are included at every level.** The source is enumerated with `find`, not shell globbing, so there is no `.*` blind spot:

- Loose dotfiles in the source root (`.bashrc`, `.gitconfig`) go into the `ROOTFILES` part
- Dot-directories (`.ssh`, `.config`, `.local`) each become their own part
- Dotfiles nested anywhere below are carried by tar's normal recursion

The *only* dotfiles missing from a backup are the ones your exclude profile names explicitly. With the `home` profile that means `.cache` and other regenerable caches listed in `profiles/excludes-home.conf`. Check `excludes.used` inside any backup to see exactly what was skipped.

## Fully excluded entries

A top-level entry that is **entirely excluded** produces no archive at all. The backup log says:

```
[INFO] part 001 [.cache]: fully excluded, no archive written
```

This keeps the backup clean and the parts.index accurate.
