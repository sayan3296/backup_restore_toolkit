# Requirements

Everything below is present on a default Fedora Workstation/Server install. The list matters for a **minimal install, a container, or a rescue/live environment**, which is exactly where you are most likely to be restoring.

## Installation

```bash
sudo dnf install -y tar zstd coreutils findutils util-linux-core gawk \
                    acl attr policycoreutils libselinux-utils
```

## Dependencies

| Package | Provides | Needed for | Optional? |
|---|---|---|---|
| `tar` | `tar` (GNU ≥ 1.27, tested on 1.35) | everything. Must support `--xattrs-include`, `--acls`, `--selinux` | ❌ Required |
| `zstd` | `zstd` | compression and decompression of every archive | ❌ Required |
| `coreutils` | `sha256sum`, `stat`, `shuf`, `numfmt`, `realpath`, `df`, `du`, `sync`, `uname`, … | checksums, metadata reads, sampling | ❌ Required |
| `findutils` | `find`, `xargs` | source enumeration, ownership remap | ❌ Required |
| `util-linux-core` | `findmnt` | destination filesystem detection (the exFAT/vfat check) | ❌ Required |
| `gawk` | `awk` | manifest parsing | ❌ Required |
| `acl` | `getfacl`, `setfacl` | `verify.sh --deep` ACL comparison | ✅ Optional |
| `attr` | `getfattr` | `verify.sh --deep` SELinux xattr comparison | ✅ Optional |
| `policycoreutils` | `restorecon` | `restore.sh --restorecon` relabeling | ✅ Optional |
| `libselinux-utils` | `getenforce` | SELinux mode detection in preflight | ✅ Optional |

The optional ones degrade gracefully: the scripts check for them at the point of use and say what they skipped rather than failing.

## Important: tar must be linked against libacl and libselinux

The `--acls` and `--selinux` options exist but silently carry nothing if tar is not linked against the required libraries. Fedora's `tar` always is; a stripped-down container image may not be.

Verify before trusting a restore environment:

```bash
ldd "$(command -v tar)" | grep -E 'libacl|libselinux'
# expect a line for each; no output means ACLs and SELinux contexts
# will NOT be restored even though tar accepts the flags
```

## What's NOT needed

- Python
- borg / restic
- Network access (all operations are local)
- Encryption tools (not provided by this toolkit)

`rsync` is **not** needed for `backup.sh`/`restore.sh`/`verify.sh`. It's only
required for the optional `rsync-backup.sh`/`rsync-restore.sh` companion - see
[rsync-mirror.md](rsync-mirror.md).
