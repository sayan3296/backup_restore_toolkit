# Known Limitations

## Live source (no snapshots)

**Limitation:** `backup.sh` reads the live tree without taking a filesystem snapshot (like `btrfs snapshot`).

**What can happen:**
A file written to during the backup run can be archived in a half-consistent state. tar reports "file changed as we read it" and logs it as a warning with affected paths in `logs/<id>.stderr`, not treated as a failure.

**Workarounds:**
- Avoid backing up while VMs, databases, or browsers are actively writing
- Exclude directories known to be hot (`.local/share/libvirt/images`, `.mozilla/firefox`, database paths)
- For critical state, take a filesystem snapshot first if possible:
  ```bash
  # For btrfs:
  btrfs subvolume snapshot /home/alice /home/alice-snapshot
  ./backup.sh --source /home/alice-snapshot --dest /media/disk
  btrfs subvolume delete /home/alice-snapshot
  ```

---

## Hardlinks across top-level directories

**Limitation:** Hardlinks that span multiple top-level entries become independent copies.

**Example:**
```
/home/alice/projects/original
/home/alice/data/hardlink -> ../projects/original
```

If `projects` and `data` are separate top-level entries in the backup, the hardlink becomes a separate copy of the file.

**Why:**
Each top-level entry is a separate archive. tar cannot represent a hardlink to an inode in a different archive.

**Workarounds:**
- Hardlinks **within** one top-level entry are preserved
- For important hardlinks, use symlinks instead (which are always preserved)
- Exclude one side of the hardlink from backup if it's redundant

---

## No incremental backup, no deduplication

**Limitation:** Every run writes the **whole data set**. There is no incremental backup mode.

**Consequence:**
Old backups are never deleted by these scripts — you must prune them yourself.

**Why:**
Incremental backup adds significant complexity and state management. Full backups are simpler, deterministic, and play nicely with external disks that may be used intermittently.

**Workaround:**
```bash
# Remove old backups manually (keep the ones you care about)
rm -rf /media/disk/fedora-backup/myhost/home-alice/20261101-*
```

---

## No encryption

**Limitation:** Everything in the source, including SSH/GPG keys and API tokens, lands on the disk in **readable form**.

**Why:**
Encryption adds complexity (key management, password prompts, slow operations). The design assumes the disk is kept physically secure.

**Explicit warning:**
`backup.sh` warns about this at every run:
```
!! The archives are NOT encrypted. Everything in the source, including
!! SSH/GPG keys, API tokens and stored credentials, lands on this disk
!! in readable form. Keep the disk physically secure.
```

**Workarounds:**
- Use exclude profiles to skip sensitive directories:
  ```bash
  ./backup.sh --source /home/alice --dest /media/disk --profile home
  # Skips .cache, .local/share caches, but NOT .ssh or .gnupg
  ```
- Create a custom exclude file if needed:
  ```bash
  cat > my-excludes.conf <<'EOF'
  .ssh
  .gnupg
  .password-store
  EOF
  ./backup.sh --source /home/alice --dest /media/disk --excludes my-excludes.conf
  ```
- Encrypt the disk itself (LUKS, BitLocker)
- Keep the disk in a physically secure location

**Note on `chmod`:** `backup.sh` and `verify.sh` `chmod 0600`/`0700` the files
and directories they create (`backup.meta`, `manifest.tsv`, each archive,
`SHA256SUMS`). On the exFAT/NTFS destination this toolkit is built around, a
normal Linux mount typically can't hold per-file POSIX permission bits at
all, so these calls are usually a silent no-op there — the warning above is
the real protection, not the `chmod` calls. They still help on a destination
that *can* hold permission bits (e.g. an ext4/btrfs USB disk).

---

## Filenames with newlines

**Limitation:** Filenames containing newlines cannot be represented in the line-based `manifest.tsv`.

**What we do:**
Backslash, tab and newline are escape-quoted the way GNU tar's `--quoting-style=escape` does:
- `\\` → `\`
- `\t` → tab
- `\n` → newline

**Edge case:**
A symlink whose **name** contains the literal string `" -> "` would be split wrongly in the manifest rendering. The archives themselves handle all these correctly; only the manifest's text representation is affected.

**Workaround:**
Avoid creating files with newlines in their names. If they exist:
- The archives capture them correctly
- Restore will work correctly
- Manifest rendering will be misleading (read the actual archive with `tar -tzf` to verify)

---

## vfat/FAT32 destinations are refused

**Limitation:** Backups to vfat/FAT32 are explicitly refused because of the 4 GB per-file size limit.

**Why:**
Large archives can easily exceed 4 GB. tar cannot split archives, so they would fail silently or be truncated.

**Workaround:**
Use exFAT or NTFS instead:
```bash
# Check filesystem type:
findmnt -no FSTYPE -T /media/disk
# expect: exfat or ntfs3

# If vfat, reformat (data loss!):
sudo mkfs.exfat -n BACKUP /dev/sdX1
```

---

## Exclude patterns are tar-style, not rsync-style

**Limitation:** Tar exclude patterns have different semantics than rsync:
- In tar, `*` **does** match `/`, so `.config/*/Cache*` matches `.config/a/b/CacheX`
- Relative patterns don't have implicit leading `*` like rsync

**Why:**
We use tar's native exclude mechanism for consistency and performance.

**Workaround:**
See the patterns table in `profiles/excludes-home.conf` or `profiles/excludes-system.conf` for examples. Patterns are well-commented.

---

## Source and target must match architecturally

**Limitation:** Restoring `/etc` from a 32-bit ARM system to a 64-bit x86 machine will restore the binaries, but they won't run.

**Why:**
The toolkit preserves file content exactly. It doesn't know about or convert architecture-specific data.

**Workaround:**
- Keep careful records of original system architecture
- For cross-platform recovery, manually migrate configs instead of restoring binaries
- Restore only text configs (`.conf`, `.service`, scripts) to compatible systems

---

## Hardcoded content in configs

**Limitation:** A config file containing the original path (e.g., `/home/alice`) will still say `/home/alice` after restoring to `/home/bob`.

**Example:**
```
# Original /home/alice/.bashrc:
export PROJECTS_DIR=/home/alice/projects

# After restore to /home/bob:
export PROJECTS_DIR=/home/alice/projects  # still wrong!
```

**Workaround:**
After a cross-user or cross-path restore, search for hardcoded references:
```bash
grep -r "/home/alice" /home/bob
sed -i 's|/home/alice|/home/bob|g' /home/bob/.bashrc /home/bob/.config/app.conf
```

---

## Summary

Most limitations are **by design** (simplicity, determinism) or have practical workarounds. The only showstoppers are:

- **Live source:** Avoid backing up while actively writing
- **Hardlinks across entries:** Use symlinks if critical
- **No encryption:** Keep disk secure, or encrypt it yourself
- **Newlines in filenames:** Don't create them

Everything else is documented and mitigated.
