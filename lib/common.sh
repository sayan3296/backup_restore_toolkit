#!/usr/bin/env bash
# shellcheck shell=bash
#
# common.sh - shared helpers for the backup_restore_toolkit scripts.
#
# Sourced by backup.sh, restore.sh, verify.sh and the rsync/ companion scripts.
# Not executable on its own.
# No function here ever writes outside the caller-supplied backup directory or
# a mktemp-created scratch directory.

# shellcheck disable=SC2034  # these are consumed by the scripts that source this file
TOOLKIT_VERSION='1.0.0'

# Exit codes shared by all three entry points.
# shellcheck disable=SC2034
readonly EX_OK=0      # success
# shellcheck disable=SC2034
readonly EX_WARN=1    # completed, but with warnings / informational drift
readonly EX_FAIL=2    # the operation failed or verification did not pass
readonly EX_USAGE=3   # bad invocation or failed preflight

LOG_FILE=''
WARN_COUNT=0
ERR_COUNT=0
ASSUME_YES=0

# ---------------------------------------------------------------- logging --

_emit() {
    local level=$1 fd=$2
    shift 2
    local line
    printf -v line '%s [%-5s] %s' "$(date '+%Y-%m-%d %H:%M:%S')" "$level" "$*"
    printf '%s\n' "$line" >&"$fd"
    if [[ -n $LOG_FILE ]]; then
        printf '%s\n' "$line" >>"$LOG_FILE" 2>/dev/null || true
    fi
    return 0
}

# Point the logger at a file. Refuses a symlink: _emit appends with '>>',
# which writes through a link to whatever it targets, and several callers
# use predictable names - $MIRROR_ROOT/rsync.log in a directory whose 0700
# is best-effort (and does not persist on exFAT/NTFS at all), or a
# timestamped name under /tmp. A planted link would otherwise let a backup
# running as root append to an unrelated file.
#
# Warns and continues without a log rather than aborting: console output
# is unaffected, and a restore during recovery should not be blocked by a
# bad log path.
log_init() {
    local f=$1
    if [[ -L $f ]]; then
        LOG_FILE=''
        warn "not logging to $f: it is a symlink, and appending would write through it to another file"
        return 0
    fi
    LOG_FILE=$f
    return 0
}

log()  { _emit INFO  1 "$@"; }
warn() { WARN_COUNT=$((WARN_COUNT + 1)); _emit WARN  2 "$@"; }
err()  { ERR_COUNT=$((ERR_COUNT + 1));   _emit ERROR 2 "$@"; }

die()       { err "$@"; exit "$EX_FAIL"; }
die_usage() { err "$@"; exit "$EX_USAGE"; }

# ------------------------------------------------------------ environment --

# Reject an option supplied with an empty value.
#
# Every script treats "variable still empty" as "option not given", which is
# what makes defaults like --source falling back to $HOME work. An explicitly
# empty argument is almost always an unset variable in a wrapper script
# (--source "$DIR" with DIR unset), and silently reading it as "omitted"
# turns a narrow operation into a broad one - a --source "" mirror would
# synchronise the whole home. Fail instead, so the default only ever applies
# when the option really was left out.
need_value() {
    local opt=$1 val=$2
    [[ -n $val ]] || die_usage "$opt requires a non-empty value"
    return 0
}

need_cmd() {
    local c
    for c in "$@"; do
        command -v -- "$c" >/dev/null 2>&1 || die_usage "required command not found: $c"
    done
}

# confirm <prompt> - returns 0 when the user agrees, 1 otherwise.
confirm() {
    local prompt=$1 ans
    if ((ASSUME_YES)); then
        log "auto-confirmed (--yes): $prompt"
        return 0
    fi
    if [[ ! -t 0 ]]; then
        err "no terminal available to confirm: $prompt (pass --yes to proceed non-interactively)"
        return 1
    fi
    read -r -p "$prompt [y/N] " ans || return 1
    [[ $ans == [yY] || $ans == [yY][eE][sS] ]]
}

# findmnt rejects a '--' separator alongside -T, so the path is passed bare.
# Callers only ever hand it an already-resolved absolute path.
fstype_of() { findmnt -no FSTYPE -T "$1" 2>/dev/null || printf 'unknown'; }

human_bytes() {
    if command -v numfmt >/dev/null 2>&1; then
        numfmt --to=iec --suffix=B -- "$1" 2>/dev/null || printf '%sB' "$1"
    else
        printf '%sB' "$1"
    fi
}

selinux_mode() { getenforce 2>/dev/null || printf 'unavailable'; }

# Replace every character that is awkward on exFAT/NTFS with an underscore.
# Uniqueness is guaranteed by the numeric part id, not by this function.
sanitize_name() {
    local s=$1
    s=${s//[^A-Za-z0-9._-]/_}
    if [[ -z $s ]]; then s='_'; fi
    printf '%s' "$s"
}

# ------------------------------------------------- TSV field (de)escaping --
# parts.index and backup.meta are line/tab structured, so backslash, tab and
# newline inside a filename must be escaped. This matches GNU tar's
# --quoting-style=escape for those three characters, which is what
# manifest.tsv paths use.

enc_field() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//$'\t'/\\t}
    s=${s//$'\n'/\\n}
    printf '%s' "$s"
}

# shellcheck disable=SC1003  # '\\' is a literal backslash, not an escaping mistake
dec_field() {
    local s=$1 out='' c n
    while [[ -n $s ]]; do
        c=${s:0:1}
        s=${s:1}
        if [[ $c == '\' && -n $s ]]; then
            n=${s:0:1}
            s=${s:1}
            case $n in
                t)    out+=$'\t' ;;
                n)    out+=$'\n' ;;
                '\')  out+='\'   ;;
                *)    out+="\\$n" ;;
            esac
        else
            out+=$c
        fi
    done
    printf '%s' "$out"
}

# ---------------------------------------------------------- backup.meta  --

meta_set() {
    local file=$1 key=$2 value=$3
    printf '%s=%s\n' "$key" "$(enc_field "$value")" >>"$file"
}

meta_get() {
    local file=$1 key=$2 line
    [[ -r $file ]] || return 1
    # Last occurrence wins, so a value appended later overrides an earlier one.
    line=$(grep -- "^${key}=" "$file" | tail -n1) || return 1
    [[ -n $line ]] || return 1
    dec_field "${line#*=}"
}

# ---------------------------------------------------------- parts.index  --
# Columns: part_id <TAB> archive_filename <TAB> escaped_entry_name
#
# Populates the global arrays PART_IDS, PART_FILES and PART_ENTRIES.

PART_IDS=()
PART_FILES=()
PART_ENTRIES=()

read_parts_index() {
    local index=$1 id file entry
    [[ -r $index ]] || die "parts.index not readable: $index"
    PART_IDS=()
    PART_FILES=()
    PART_ENTRIES=()
    while IFS=$'\t' read -r id file entry; do
        [[ -z $id || $id == '#'* ]] && continue
        PART_IDS+=("$id")
        PART_FILES+=("$file")
        PART_ENTRIES+=("$(dec_field "$entry")")
    done <"$index"
    ((${#PART_IDS[@]} > 0)) || die "parts.index contains no entries: $index"
}

# Validate that a directory looks like a backup set produced by backup.sh.
# When pointed at a parent (the disk, a host directory, a source directory),
# list the backup sets found underneath instead of just refusing.
require_backup_dir() {
    local dir=$1 found
    [[ -d $dir ]] || die_usage "not a directory: $dir"

    if [[ ! -r $dir/backup.meta ]]; then
        found=$(find "$dir" -mindepth 1 -maxdepth 4 -type f -name backup.meta \
                     -printf '%h\n' 2>/dev/null | sort | head -n 20)
        if [[ -n $found ]]; then
            err "$dir is not a backup set, but it contains these - pass one of them to --backup:"
            printf '%s\n' "$found" | sed 's/^/    /' >&2
            exit "$EX_USAGE"
        fi
        die_usage "missing backup.meta - not a backup directory: $dir"
    fi

    [[ -r $dir/parts.index ]] || die_usage "missing parts.index - incomplete backup: $dir"
    [[ -d $dir/parts ]]       || die_usage "missing parts/ - incomplete backup: $dir"
    return 0
}

# Validate that a directory looks like a mirror produced by rsync-backup.sh.
# Same shape as require_backup_dir() above: when pointed at a parent, list
# the mirrors found underneath instead of just refusing.
require_rsync_mirror_dir() {
    local dir=$1 found
    [[ -d $dir ]] || die_usage "not a directory: $dir"

    if [[ ! -r $dir/rsync.meta ]]; then
        found=$(find "$dir" -mindepth 1 -maxdepth 4 -type f -name rsync.meta \
                     -printf '%h\n' 2>/dev/null | sort | head -n 20)
        if [[ -n $found ]]; then
            err "$dir is not a mirror, but it contains these - pass one of them to --backup:"
            printf '%s\n' "$found" | sed 's/^/    /' >&2
            exit "$EX_USAGE"
        fi
        die_usage "missing rsync.meta - not a mirror directory: $dir"
    fi

    [[ -d $dir/content ]] || die_usage "missing content/ - incomplete mirror: $dir"
    return 0
}

# Take a per-mirror lock, held until this process exits.
#
#   lock_mirror <mirror-root> exclusive|shared
#
# Backups take an exclusive lock, restores a shared one, so several
# restores can read a mirror at once but none overlaps a backup writing it.
# This protects the status field as much as the data: two concurrent
# backups would otherwise let the first one's final "status=ok" land while
# the second is still syncing, marking a half-written mirror complete and
# re-enabling the destructive restore that status is supposed to prevent.
#
# Best-effort by design. A missing flock, or a mirror on read-only media,
# warns and continues rather than blocking a restore that would succeed.
MIRROR_LOCK_FD=''
lock_mirror() {
    local dir=$1 mode=$2 flag='-x'
    [[ $mode == shared ]] && flag='-s'
    if ! command -v flock >/dev/null 2>&1; then
        warn "flock is not available, so concurrent runs on $dir cannot be detected"
        return 0
    fi
    # Probe writability with an ordinary command first. Doing it as
    # `exec {FD}>file 2>/dev/null` would attach that 2>/dev/null to the
    # shell itself - exec redirections are permanent - silently muting
    # every error message printed for the rest of the run.
    if ! : >>"$dir/.lock" 2>/dev/null; then
        warn "cannot create a lock file in $dir (read-only?), so concurrent runs cannot be detected"
        return 0
    fi
    exec {MIRROR_LOCK_FD}>>"$dir/.lock"
    flock "$flag" -n "$MIRROR_LOCK_FD" || \
        die_usage "another rsync-backup.sh or rsync-restore.sh is already working on $dir"
    return 0
}

# Collapse the redundant forms of a relative selection to one canonical
# spelling, so a guard can compare against it. "." and every way of
# writing it ("./.", "././.", ".//.", "./") all normalise to "." - the
# caller is then free to reject that single value instead of trying to
# enumerate the spellings. Does not resolve "..", which validate_relpath
# rejects outright, nor symlinks, which the caller resolves separately.
norm_relpath() {
    local p=$1
    while [[ $p == *//* ]]; do p=${p//\/\//\/}; done
    while [[ $p == ./* ]]; do p=${p#./}; done
    while [[ $p == *"/./"* ]]; do p=${p//\/.\//\/}; done
    while [[ $p == */. ]]; do p=${p%/.}; done
    p=${p%/}
    [[ -z $p ]] && p='.'
    printf '%s' "$p"
}

# Reject anything that could escape the restore target.
validate_relpath() {
    local p=$1
    [[ -n $p ]]            || { err "empty path"; return 1; }
    [[ $p != /* ]]         || { err "path must be relative, got: $p"; return 1; }
    [[ $p != *'..'* ]]     || { err "path must not contain '..': $p"; return 1; }
    return 0
}

# First path component of a relative path ("projects/a/b" -> "projects").
top_component() { printf '%s' "${1%%/*}"; }

# A filesystem-safe identifier for a source tree, used as a directory name on
# the backup disk so several sources can share one disk without colliding:
#   /home/$USER -> home-$USER      /etc -> etc      /srv/data -> srv-data
source_slug() {
    local p=$1
    p=${p#/}
    p=${p%/}
    if [[ -z $p ]]; then p='rootfs'; fi
    p=${p//\//-}
    sanitize_name "$p"
}

# Does this path look like somebody's home directory?
looks_like_home() {
    local p=$1
    if [[ -n ${HOME:-} && $p == "$HOME" ]]; then return 0; fi
    getent passwd 2>/dev/null | awk -F: -v d="$p" '$6 == d { found = 1 } END { exit found ? 0 : 1 }'
}

# Turn an exclude-profile file into the concrete pattern list tar will use.
#
# tar matches --anchored patterns against the archive member path, which is
# relative to the source root. A pattern written as an absolute path is
# therefore rewritten relative to that root, and dropped if it falls outside
# it. This is what lets one system profile serve --source / and --source /var
# alike. Relative patterns are passed through unchanged.
#
# Sets EXC_KEPT and EXC_DROPPED.
EXC_KEPT=0
EXC_DROPPED=0

# Classify one exclude-profile line against the source root. Shared by
# translate_excludes() (tar syntax) and translate_excludes_rsync() (rsync
# syntax) - the rewrite-relative-to-source-root/drop-if-outside logic is
# identical for both; only how a KEPT pattern is finally emitted differs.
#
# Sets _EXC_STATUS to one of: skip | keep | drop_root | drop_outside
# When _EXC_STATUS=keep, sets _EXC_REL to the pattern relative to the source
# root (the original line for an already-relative pattern, or the absolute
# pattern rewritten relative to $src otherwise).
_exclude_classify() {
    local src=$1 base=$2 line=$3
    _EXC_STATUS=skip
    _EXC_REL=''
    if [[ -z ${line//[[:space:]]/} || $line == '#'* ]]; then return 0; fi
    if [[ $line != /* ]]; then
        _EXC_STATUS=keep
        _EXC_REL=$line
    elif [[ $line == "$base"/* ]]; then
        _EXC_STATUS=keep
        _EXC_REL=${line#"$base"/}
    elif [[ $line == "$src" ]]; then
        _EXC_STATUS=drop_root
    else
        _EXC_STATUS=drop_outside
    fi
}

translate_excludes() {
    local src=$1 infile=$2 outfile=$3
    local line base
    # "/" must become "" so that "$base"/* is "/*" and not "//*", which would
    # match nothing and silently drop every absolute pattern.
    base=$src
    if [[ $base == '/' ]]; then base=''; fi
    EXC_KEPT=0
    EXC_DROPPED=0
    {
        printf '# Generated by backup.sh from %s\n' "$infile"
        printf '# Source root: %s\n' "$src"
        printf '# Absolute patterns were rewritten relative to the source root.\n'
        printf '# Patterns outside the source are listed as "dropped" and not applied.\n'
        printf '#\n'
    } >"$outfile"

    while IFS= read -r line || [[ -n $line ]]; do
        _exclude_classify "$src" "$base" "$line"
        case $_EXC_STATUS in
            skip) continue ;;
            keep)
                printf '%s\n' "$_EXC_REL" >>"$outfile"
                EXC_KEPT=$((EXC_KEPT + 1))
                ;;
            drop_root)
                printf '# dropped (would exclude the source root itself): %s\n' "$line" >>"$outfile"
                EXC_DROPPED=$((EXC_DROPPED + 1))
                ;;
            drop_outside)
                printf '# dropped (outside the source): %s\n' "$line" >>"$outfile"
                EXC_DROPPED=$((EXC_DROPPED + 1))
                ;;
        esac
    done <"$infile"
    return 0
}

# Like translate_excludes(), but emits patterns in rsync's syntax instead of
# tar's. Tar (used with --anchored) and rsync have OPPOSITE anchoring
# defaults for a bare, single-component pattern:
#   - tar:   .cache        matches ONLY at the source root
#            */.cache      matches at any depth
#   - rsync: .cache         matches at ANY depth (rsync implicitly treats a
#                           pattern with no '/' as if '**/' were prepended)
#            /.cache        matches ONLY at the source root
# A pattern that already contains an embedded '/' (other than a trailing
# one) is anchored to the root in both tools, so it passes through mostly
# unchanged; rsync's '*' does not cross '/' the way tar's does, which makes
# such a pattern match one path segment instead of "any number of
# segments" - accepted as the correct rsync equivalent.
#
# Sets EXC_KEPT and EXC_DROPPED, same contract as translate_excludes().
translate_excludes_rsync() {
    local src=$1 infile=$2 outfile=$3
    local line base rel
    base=$src
    if [[ $base == '/' ]]; then base=''; fi
    EXC_KEPT=0
    EXC_DROPPED=0
    {
        printf '# Generated by rsync-backup.sh from %s\n' "$infile"
        printf '# Source root: %s\n' "$src"
        printf '# Absolute patterns were rewritten relative to the source root.\n'
        printf '# Patterns outside the source are listed as "dropped" and not applied.\n'
        printf '# Translated from tar-exclude syntax to rsync-exclude syntax - see\n'
        printf '# translate_excludes_rsync() in lib/common.sh for the mapping rules.\n'
        printf '#\n'
    } >"$outfile"

    while IFS= read -r line || [[ -n $line ]]; do
        _exclude_classify "$src" "$base" "$line"
        case $_EXC_STATUS in
            skip) continue ;;
            keep)
                rel=$_EXC_REL
                if [[ $rel == '*/'* ]]; then
                    rel=${rel#'*/'}
                    # tar's '*' crosses '/', so if a '/' remains after
                    # stripping the prefix, keep "any depth" for the whole
                    # remainder rather than anchoring it to the root.
                    if [[ $rel == */* ]]; then rel="**/$rel"; fi
                elif [[ $rel != */* ]]; then
                    rel="/$rel"
                fi
                printf '%s\n' "$rel" >>"$outfile"
                EXC_KEPT=$((EXC_KEPT + 1))
                ;;
            drop_root)
                printf '# dropped (would exclude the source root itself): %s\n' "$line" >>"$outfile"
                EXC_DROPPED=$((EXC_DROPPED + 1))
                ;;
            drop_outside)
                printf '# dropped (outside the source): %s\n' "$line" >>"$outfile"
                EXC_DROPPED=$((EXC_DROPPED + 1))
                ;;
        esac
    done <"$infile"
    return 0
}

# Escape tar's glob metacharacters so a literal path can be used inside an
# --exclude pattern.
glob_escape() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\*/\\*}
    s=${s//\?/\\?}
    s=${s//\[/\\[}
    printf '%s' "$s"
}

# ----------------------------------------------------------- tar helpers --

# Options shared by every create/extract/compare invocation. These are what
# actually carry ownership, modes, ACLs, SELinux contexts and capabilities.
#
# --format=posix (pax) is required: it is the only format that can hold
#   extended attributes, and it also stores nanosecond mtimes.
# --xattrs-include='*' is required: tar's default is 'user.*', which would
#   silently drop security.selinux, security.capability and the
#   system.posix_acl_* attributes.
# shellcheck disable=SC2034
TAR_META_OPTS=(
    --format=posix
    --acls
    --xattrs
    --xattrs-include='*'
    --selinux
)

# Emit a TSV listing of one archive part on stdout.
# Columns: part_id type mode owner group size mtime path link_target
#
# Paths use GNU tar's 'escape' quoting style, so a literal backslash, tab or
# newline in a filename appears as \\, \t or \n - the same encoding
# enc_field/dec_field use.
part_listing_tsv() {
    local part=$1 part_id=$2
    tar --list --verbose --verbose --full-time --quoting-style=escape \
        --use-compress-program 'zstd -T0' --file "$part" \
        | awk -v part="$part_id" '
            BEGIN { OFS = "\t" }
            NF < 6 { next }
            {
                mode = $1; og = $2; size = $3; mtime = $4 " " $5
                p = index($0, $5)
                path = substr($0, p + length($5) + 1)
                sub(/^ +/, "", path)
                owner = og; group = ""
                s = index(og, "/")
                if (s > 0) { owner = substr(og, 1, s - 1); group = substr(og, s + 1) }
                type = substr(mode, 1, 1)
                link = ""
                if (type == "l") {
                    i = index(path, " -> ")
                    if (i > 0) { link = substr(path, i + 4); path = substr(path, 1, i - 1) }
                } else if (type == "h") {
                    i = index(path, " link to ")
                    if (i > 0) { link = substr(path, i + 9); path = substr(path, 1, i - 1) }
                }
                print part, type, mode, owner, group, size, mtime, path, link
            }'
}
