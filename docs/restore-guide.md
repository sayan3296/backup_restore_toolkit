# Restore Guide

Complete reference for `restore.sh` with worked examples for common scenarios.

## Basic restore

```bash
sudo ./restore.sh --backup /path/to/backup --target /home/$USER
```

This restores the entire backup set as root, mapping ownership **by name** (the archive stores "USERNAME/GROUPNAME"), so the restored files belong to whatever uid/gid that user has on this machine.

---

## Ownership mapping

### Default: map by username

The archives store owner and group **names**, not numeric ids. On restore, these names are looked up in the target machine's `/etc/passwd` and `/etc/group`:

```bash
sudo ./restore.sh --backup backup --target /home/alice
# Files owned by "alice" in the archive become uid of alice on this machine
# (which might be 1000 on this box vs 1001 on the original box)
```

**Advantages:**
- Portable across machines with different uid allocations
- Automatic: no flags needed

**Disadvantages:**
- Assumes the account exists on the target machine

---

### Map to a different username

```bash
sudo ./restore.sh --backup backup --target /home/bob --map-owner alice:bob
```

Restores everything that was owned by `alice` to be owned by `bob` instead. This is an **explicit chown pass** after extraction.

**Common scenarios:**

**Different account name:**
```bash
# Original: alice @ UID 1000
# Target machine: alice doesn't exist; use bob instead
sudo ./restore.sh --backup backup --target /home/bob --map-owner alice:bob
```

**Numeric uid from old system:**
```bash
# Original: UID 1234 (account name lost)
# Target machine: map that uid to local account "alice"
sudo ./restore.sh --backup backup --target /home/alice --map-owner 1234:alice
```

---

### Keep numeric uid (--numeric-owner)

```bash
sudo ./restore.sh --backup backup --target /home/alice --numeric-owner
```

Restores using the **original numeric uid/gid**, not name resolution. The files become owned by the numeric ids in the archive, even if no account with that name exists on the target.

**When to use:**
- Restoring to a fresh system where accounts don't exist yet
- Disaster recovery where you want to preserve exact original ids
- Creating a full snapshot of the original system

---

### Group mapping (independent of owner)

Owner mapping does **not** imply group mapping. You must pass both:

```bash
sudo ./restore.sh --backup backup --target /home/alice \
  --map-owner alice:alice --map-group alice:alice
```

Or for a cross-user restore:

```bash
sudo ./restore.sh --backup backup --target /home/bob \
  --map-owner alice:bob --map-group alice:bob
```

---

## Selective restore

### Restore only specific paths

```bash
sudo ./restore.sh --backup backup --target /home/alice --only projects/myrepo
```

Only restores the `projects/myrepo` path and its contents. Parent directories (`projects/`) are created with their archived metadata applied.

**Repeatable:**
```bash
sudo ./restore.sh --backup backup --target /home/alice \
  --only projects/myrepo \
  --only .config/app \
  --only Documents
```

Restores multiple independent paths in one operation.

**What gets created:**
- Parent directories that don't exist in the target are created with archived permissions, ownership, and contexts
- Parent directories that already exist in the target are **not** touched

---

### List available paths

```bash
./restore.sh --backup backup --list
```

Shows the parts and a summary:
```
Backup: /path/to/backup
Parts:
  000--ROOTFILES.tar.zst          2 objects
  001--.bashrc.tar.zst            1 object
  002--.config.tar.zst           45 objects
  003--projects.tar.zst          234 objects
  ...

Total: 4 parts, 500 objects, 125 MB
```

---

## SELinux contexts

### Default: replay stored contexts

```bash
sudo ./restore.sh --backup backup --target /home/alice
```

SELinux contexts are replayed **exactly as stored**. This is correct when restoring to the original path.

---

### Relabel with --restorecon

```bash
sudo ./restore.sh --backup backup --target /home/bob --restorecon
```

After extraction, runs `restorecon -R` on the restored paths to relabel them according to the target system's policy. Use when:
- Restoring to a different path than the original
- Restoring to a different SELinux policy/setup
- After a cross-user restore where the stored labels might not apply

---

### Skip SELinux entirely

```bash
sudo ./restore.sh --backup backup --target /home/alice --no-selinux
```

Does not restore contexts at all. Files are extracted with the target system's default contexts.

---

## Dry-run (preview)

```bash
./restore.sh --backup backup --target /tmp/preview --dry-run
```

Lists what would be extracted without actually writing anything:
- Does not create the target directory
- Does not extract any files
- Does not set any permissions
- Shows exactly what `restore.sh` would do

Useful before a large or destructive restore to sanity-check the operation.

---

## Unprivileged restore

```bash
./restore.sh --backup backup --target /tmp/extracted --force
```

Restores as the current user. All restored files will be owned by the current user, and SELinux contexts will not be set.

**Warnings:**
- Ownership cannot be restored faithfully
- SELinux contexts are attempted but may fail in scratch directories
- Use for data extraction and inspection, not for system restoration

---

## Cross-machine restore

Scenario: Back up `/etc` on machine A, restore to machine B.

```bash
# Machine A (source):
sudo ./backup.sh --source /etc --dest /media/backup

# Machine B (target):
sudo ./restore.sh --backup /media/backup/fedora-backup/machineA/etc/20261127-120000 \
  --target /etc
```

**Important:**
- Run as root on the target
- Verify the architecture and OS version match (don't restore 32-bit ARM to 64-bit x86)
- `/etc/passwd`, `/etc/group`, `/etc/shadow` are restored — merge with target if needed
- Some hardware-specific configs (boot, network) may need adjustment

---

## Restore to a temporary location, then merge

```bash
# Extract to /tmp first to inspect and test
sudo ./restore.sh --backup backup --target /tmp/restored_home --force

# Inspect
ls -la /tmp/restored_home
diff -r /tmp/restored_home/projects /home/alice/projects

# Selectively copy over
rsync -av /tmp/restored_home/projects /home/alice/

# Clean up
rm -rf /tmp/restored_home
```

---

## Git repositories

Modes, owners and **nanosecond mtimes** are reproduced exactly, so a restored repository's worktree and `.git` are stat-identical:

```bash
sudo ./restore.sh --backup backup --target /home/alice --only projects/myrepo
cd /home/alice/projects/myrepo
git status
# Shows the exact same status as the original
```

This works because:
- The toolkit captures nanosecond mtimes (pax format)
- ACLs and permissions are exact
- File content is byte-for-byte identical

---

## Guardrails

### Explicit --target (never defaults)

```bash
# This is an error:
./restore.sh --backup backup
# ERROR: --target is required

# Must be explicit:
./restore.sh --backup backup --target /home/alice
```

Prevents accidental restoration to the wrong location.

---

### Force flag for risky operations

Restoring a whole set into a non-empty directory:
```bash
sudo ./restore.sh --backup backup --target /home/alice
# ERROR: target is not empty. Pass --force to override
```

```bash
sudo ./restore.sh --backup backup --target /home/alice --force
# OK, proceeds
```

Unprivileged restore:
```bash
./restore.sh --backup backup --target /tmp/extracted
# ERROR: not running as root. Pass --force to accept degraded restore
```

```bash
./restore.sh --backup backup --target /tmp/extracted --force
# OK, restores with current-user ownership
```

---

### --only rejects dangerous paths

```bash
# These are rejected:
./restore.sh --backup backup --target /home --only /etc
# ERROR: absolute paths not allowed in --only

./restore.sh --backup backup --target /home --only ../../../etc
# ERROR: .. not allowed in --only
```

Prevents accidental path traversal or restoring outside the intended location.
