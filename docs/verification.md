# Verification

The toolkit provides three tiers of verification, each building on the previous one.

## Verification tiers

### --quick (fastest)

**What it checks:**
- Reads every archive back off the disk
- Verifies it can be decompressed (zstd integrity)
- Computes and stores SHA256SUMS on first run

**What it catches:**
- Failed writes to the disk
- Bit-rot (corrupted sectors)
- Truncated archives
- Dying or flaky disk hardware

**When to use:**
- After every backup (runs automatically unless you pass `--no-verify`)
- Quick sanity check on restore media before trusting a restore
- When you just want to know the disk is readable

**Speed:** Fast. Proportional to total archive size.

---

### --standard (default, recommended)

**What it checks:**
- Everything from `--quick`
- Re-lists every archive (reads tar headers)
- Compares the listing against `manifest.tsv` from backup time

**What it catches:**
- Archive corruption that wasn't caught by quick
- An archive that was replaced or damaged after the initial `--quick` run
- Drift in what tar thinks is in the archive vs what we recorded

**When to use:**
- Routine verification of a backup
- Before initiating a restore
- After moving the disk or suspect corruption

**Speed:** Slower than quick. Must open and read headers of every archive.

---

### --deep (thorough, requires source)

**What it checks:**
- Everything from `--standard`
- `tar --compare` of every archive against the live source
- Sampled content, mode, ACL, and SELinux context check by actually extracting to a scratch directory and comparing
- Verifies the archive actually contains what it claims

**What it catches:**
- Drift between the backup and the live source (the source has changed since backup)
- Proves contexts and ACLs really are inside the archives (not just claimed in manifest.tsv)
- Bit-level corruption in archived content (not just structure)
- Sampling detects missing or corrupted entries within archives

**When to use:**
- After long-term storage before a critical restore
- As a final validation before disaster recovery
- To prove to auditors that ACLs and SELinux contexts really are captured

**Requirements:**
- The original source tree (or a copy of it) must be accessible
- Run as root for complete SELinux/ownership validation
- Unprivileged runs will warn about contexts they cannot verify in scratch directories

**Speed:** Slowest. Extracts a sample of files and compares them byte-for-byte.

---

## Exit codes

| Code | Meaning |
|---|---|
| `0` | Verification passed cleanly |
| `1` | Completed with drift or warnings (source has changed since backup) |
| `2` | Verification failed — the backup is bad |
| `3` | Usage error or preflight failure |

## Important semantics

**Only the backup is judged.**

Evidence that the **backup** is bad counts as a failure (exit 2). These include:
- A missing or unreadable archive
- Checksum mismatch against SHA256SUMS
- Manifest mismatch (what tar says vs what we recorded)
- Archive corruption detected by `tar --compare` or content checks

**Differences against the live source are drift (exit 1).** The source is allowed to have changed since the backup was taken. If `--deep` finds that:
- A file was deleted after backup
- A file was modified after backup
- Ownership or permissions changed after backup

...that is drift, not a failed backup. This is *expected* behavior.

---

## Verification examples

```bash
# Quick check immediately after backup (automatic)
./backup.sh --source /home/$USER --dest /media/disk

# Standard verification before restore
./verify.sh --backup /path/to/backup --standard

# Deep verification after long storage
sudo ./verify.sh --backup /path/to/backup --deep --source /home/$USER

# Deep with explicit sample size
./verify.sh --backup /path/to/backup --deep --source /home/$USER --sample 500

# Disable sampling (checks everything)
./verify.sh --backup /path/to/backup --deep --source /home/$USER --sample 0
```

---

## Running as root

```bash
sudo ./verify.sh --backup /path/to/backup --deep
```

**When running as root:**
- SELinux contexts can be fully verified in scratch directories
- File ownership can be checked exactly
- More reliable deep verification

**When running unprivileged:**
- Must pass `--force` for `--deep` to proceed
- Scratch directories may not support all SELinux contexts
- Warnings will be issued for contexts that could not be verified
- Content and modes are still checked

---

## Interpreting drift

A drift warning might look like:

```
[WARN] sampled 25 of 500 objects; found drift in 3:
  projects/file.txt: size differ (1000 → 2000)
  projects/archive.tar: mtime differ
  .config/app/data: ownership differ
```

This is **expected** if the source has been used since the backup was taken. It does **not** indicate a problem with the backup itself.

If you restore from this backup and then verify the restored copy against the restore target (not the original source), you will see zero drift, confirming the backup is faithful.
