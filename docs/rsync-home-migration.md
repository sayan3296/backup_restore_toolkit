# Rsync commands for moving your home directory

Run these examples as your LDAP user on the old laptop unless stated otherwise. They assume you can SSH into the other laptop as the same user. Replace `new-laptop` with its hostname or IP address.

```bash
dest="$USER@new-laptop:./"
```

The remote `./` refers to your home directory on the new laptop. Exclude patterns match names in the source tree, so the destination path has no effect on them. Every command uses `-n` for a dry run. Review the itemized changes, then remove `n` from `-aHni` to copy. Files that exist only on the destination are kept.

`-a` does not copy POSIX ACLs or extended attributes (SELinux contexts included). If either home directory depends on them, add `-A -X` to every command below.

## 1. Copy the entire home, including hidden files

```bash
rsync -aHni -- "$HOME/" "$dest"
```

The trailing slash on `"$HOME/"` copies the contents of your home into the destination home.

## 2. Estimate the transfer size before copying

```bash
rsync -aHn --stats -- "$HOME/" "$dest" | tail -n 20
```

Dropping `i` skips the per-file itemization so only the summary prints. `--stats` reports the total file count and size, which tells you how much free space the destination needs and roughly how long the real transfer will take.

Add the same `--exclude`/`--exclude-from` options you intend to use for the real copy, or the estimate will be larger than the transfer. Once you have an exclusion list (see [section 5](#5-reuse-an-exclusion-list)):

```bash
rsync -aHn --stats --exclude-from="$HOME/migration-excludes.txt" \
  -- "$HOME/" "$dest" | tail -n 20
```

## 3. Skip top-level directories and generated folders anywhere

```bash
rsync -aHni \
  --exclude='/.cache/' \
  --exclude='/Downloads/' \
  --exclude='/VirtualMachines/' \
  --exclude='node_modules/' \
  --exclude='__pycache__/' \
  -- "$HOME/" "$dest"
```

A leading `/` anchors the pattern at your home directory. `node_modules/` has no leading slash and matches at any depth. A trailing slash limits a pattern to directories.

## 4. Copy selected directories while preserving their paths

```bash
rsync -aHni --relative \
  --exclude='/Projects/archived/' \
  -- "$HOME/./Documents" "$HOME/./Projects" "$HOME/./.config/Code" \
  "$dest"
```

The `/./` marks where the preserved path starts. For example, `.config/Code` lands under `.config/Code` in the destination home.

## 5. Reuse an exclusion list

Put one rsync pattern per line in `~/migration-excludes.txt`.

```text
/.cache/
/Downloads/
/.ssh/
/migration-excludes.txt
node_modules/
```

```bash
rsync -aHni --exclude-from="$HOME/migration-excludes.txt" -- "$HOME/" "$dest"
```

`/.ssh/` is excluded deliberately in this example — many people generate fresh SSH keys per machine rather than carry private keys across. If you want the directory but not the keys, see the next section.

## 6. Include specific files from an otherwise-excluded directory

```bash
rsync -aHni \
  --include='/.ssh/' \
  --include='/.ssh/config' \
  --include='/.ssh/known_hosts' \
  --exclude='/.ssh/*' \
  --exclude-from="$HOME/migration-excludes.txt" \
  -- "$HOME/" "$dest"
```

Rsync's filter rules are first-match-wins, evaluated in the order they appear on the command line, with `--exclude-from`'s rules spliced in at that position. The `--include` rules must come first: one to let rsync descend into `.ssh` at all (an excluded directory is never entered, no matter what's inside it), one each for the files to keep, then `--exclude='/.ssh/*'` to drop everything else in the directory — private keys included — before the exclude list's own `/.ssh/` line would otherwise exclude the directory outright.

## 7. Merge into a home you already use

```bash
# Copy missing files and update older files. Keep newer destination files.
rsync -aHni --update -- "$HOME/" "$dest"

# Copy missing files only. Keep all existing destination files.
rsync -aHni --ignore-existing -- "$HOME/" "$dest"
```

## 8. Copy large files over an unreliable connection

```bash
rsync -aHni -S --partial-dir=.rsync-partial --info=progress2 \
  -- "$HOME/VMs/" "${dest}VMs/"
```

`-S` preserves holes in sparse files. Without it, a sparse VM disk image is written out fully allocated on the destination, which can multiply both the transfer time and the space it consumes — check `df -h` on the destination before dropping `-n`. After removing `n`, rerun the same command if the connection drops; rsync can reuse partial files from the interrupted transfer.

## 9. Split a transfer by file size

```bash
rsync -aHni --max-size=100M \
  --exclude-from="$HOME/migration-excludes.txt" \
  -- "$HOME/" "$dest"

rsync -aHni --min-size=100M -S --partial-dir=.rsync-partial --info=progress2 \
  --exclude-from="$HOME/migration-excludes.txt" \
  -- "$HOME/" "$dest"
```

The first pass moves everything under the threshold quickly. The second picks up only the large files — VM disk images among them — with `-S` and `--partial-dir` so an interrupted run resumes instead of restarting those files from scratch.

## 10. Run a final checksum comparison after migrating

```bash
rsync -aHni --checksum \
  --exclude-from="$HOME/migration-excludes.txt" \
  -- "$HOME/" "$dest"
```

Use the same exclusions as the original copy. This reads file contents on both laptops, so it takes longer than the default size-and-timestamp comparison.

## 11. Pull from the old laptop

Run this on the new laptop if it can SSH into the old one. Replace `old-laptop` with its hostname or IP address.

```bash
rsync -aHni \
  --exclude='/.cache/' \
  -- "$USER@old-laptop:./" "$HOME/"
```

## 12. Copy the entire home without hidden files or directories

Run this on the old laptop. The `.*` pattern skips hidden files and directories at every depth.

```bash
rsync -aHni --exclude='.*' -- "$HOME/" "$dest"
```

To skip hidden entries only at the top level of your home, use `/.*` instead. Dotfiles inside visible subdirectories are still copied.

```bash
rsync -aHni --exclude='/.*' -- "$HOME/" "$dest"
```

Both commands keep any dotfiles already present on the new laptop.

## 13. Pull from the old laptop without hidden files or directories

Run this on the new laptop. The `.*` pattern skips hidden files and directories at every depth.

```bash
rsync -aHni --exclude='.*' -- "$USER@old-laptop:./" "$HOME/"
```

## 14. Copy only files directly inside the home directory

Run this on the old laptop. This skips subdirectories and includes top-level dotfiles. Add `--exclude='.*'` to skip those too.

```bash
rsync -aHni --exclude='*/' -- "$HOME/" "$dest"
```
