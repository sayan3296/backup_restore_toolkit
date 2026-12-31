#!/usr/bin/env bash
#
# rsync-mirror.sh - direct laptop-to-laptop copy over ssh.
#
# Unlike rsync-backup.sh, which mirrors into an isolated content/ subfolder
# on a disk, this writes straight into a LIVE directory on another host -
# normally the destination user's own home. It is the scripted form of the
# one-liners in docs/rsync-home-migration.md: push-only, no dated history,
# no boxed mirror root. The target user and its home are assumed to already
# exist on the destination; this script never creates them.
#
# Read-only with respect to the local source: nothing here ever writes to it.

set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd -P)
# shellcheck source=../lib/common.sh
source "$REPO_ROOT/lib/common.sh"

SRC=''
TARGET_SPEC=''
ONLY=()
EXCLUDES=''
PROFILE=''
DELETE=0
PRESERVE_ACLX=0
COMPRESS=0
DRY_RUN=0
DO_VERIFY=1
FORCE=0

usage() {
    cat <<'EOF'
Usage: rsync-mirror.sh --target [user@]host[:path] [options]

Copies a local directory straight into a directory on another host over
ssh - push-only, no dated history, no isolated mirror root. The target
directory is assumed to already exist; this script never creates it.

Required:
  --target SPEC         [user@]host[:path]. user defaults to $USER, path
                        defaults to the remote home ('.') - same
                        user@host:./ shape as docs/rsync-home-migration.md.

Selection:
  --source DIR          local directory to copy (default: $HOME)
  --only RELPATH        copy only this path under --source, preserving its
                        relative position (repeatable). Without --only, the
                        whole source tree is copied.

Options:
  --profile NAME        exclude profile: home | system | minimal. Default:
                        home when --source is a user's home directory,
                        system otherwise. Same profile files as backup.sh
                        (profiles/excludes-*.conf), translated to rsync
                        syntax - see translate_excludes_rsync() in
                        lib/common.sh.
  --excludes FILE       use this exclude file instead of a profile. Must be
                        in the same tar-exclude syntax as profiles/excludes-
                        *.conf (see translate_excludes_rsync() in
                        lib/common.sh) - NOT the rsync-native syntax from
                        docs/rsync-home-migration.md.
  --delete              mirror deletions too (rsync --delete-after). OFF
                        by default - this writes into a LIVE directory, so
                        a deletion at the source would otherwise also
                        remove the file at the destination.
  --preserve-acls-xattrs
                        also carry ACLs and xattrs (incl. the SELinux
                        context, stored as a xattr). Needs root on both
                        ends to be fully effective.
  --compress             rsync -z (useful over a slow link)
  --dry-run              show what would transfer; write nothing
  --no-verify            skip the post-sync dry-run diff check
  --force                allow --source / (root filesystem only)
  --yes                  assume yes to all confirmations
  -h, --help             this help
EOF
}

# ------------------------------------------------------------ arguments ---

while (($#)); do
    case $1 in
        --target)               TARGET_SPEC=${2-}; need_value --target "$TARGET_SPEC";   shift 2 ;;
        --source)               SRC=${2-};         need_value --source "$SRC";           shift 2 ;;
        --only)                 ONLY+=("${2-}");      shift 2 ;;
        --excludes)             EXCLUDES=${2-};    need_value --excludes "$EXCLUDES";    shift 2 ;;
        --profile)              PROFILE=${2-};     need_value --profile "$PROFILE";      shift 2 ;;
        --delete)               DELETE=1;             shift ;;
        --preserve-acls-xattrs) PRESERVE_ACLX=1;      shift ;;
        --compress)             COMPRESS=1;           shift ;;
        --dry-run)              DRY_RUN=1;            shift ;;
        --no-verify)            DO_VERIFY=0;          shift ;;
        --force)                FORCE=1;              shift ;;
        --yes|-y)               ASSUME_YES=1;         shift ;;
        -h|--help)              usage; exit "$EX_OK" ;;
        *)                      usage >&2; die_usage "unknown argument: $1" ;;
    esac
done

[[ -n $TARGET_SPEC ]] || { usage >&2; die_usage "--target is required"; }
[[ -z $SRC ]] && SRC=$HOME

need_cmd rsync ssh awk find sort date

# ------------------------------------------------------------- preflight --

[[ -d $SRC ]] || die_usage "source is not a directory: $SRC"
[[ -r $SRC && -x $SRC ]] || die_usage "source is not readable: $SRC"
SRC=$(cd -- "$SRC" && pwd -P)

if [[ $SRC == '/' ]] && ((FORCE == 0)); then
    die_usage "refusing to mirror / without --force. This would also pull in /proc, /sys and other pseudo-filesystems unless excluded. Pass --force if that is what you want."
fi

# "/" must become "" so that "$src_prefix"/* is "/*" and not "//*", which
# would match nothing and reject everything when --source / --force is used.
src_prefix=$SRC
[[ $src_prefix == '/' ]] && src_prefix=''

# --------------------------------------------------------- target parse ---

remote_user=$USER
raw=$TARGET_SPEC
# An '@' only marks a user@ prefix when no ':' precedes it - a ':' means
# we're already past the host and into --target's path (which may itself
# contain '@', bracket-like text, or both, e.g. host:/path/with@[sign]).
if [[ $raw == *@* ]]; then
    before_at=${raw%%@*}
    if [[ $before_at != *:* ]]; then
        remote_user=$before_at
        raw=${raw#*@}
    fi
fi
if [[ $raw == \[*\]* ]]; then
    # Bracketed IPv6, e.g. [::1] or [::1]:/path - the host itself may
    # contain ':', so it can't be split on the first colon like the plain
    # host:path case below.
    remote_host=${raw#\[}
    remote_host=${remote_host%%\]*}
    raw=${raw#*\]}
    if [[ -z $raw ]]; then
        remote_path='.'
    elif [[ $raw == :* ]]; then
        remote_path=${raw#:}
    else
        die_usage "malformed --target: expected ':' right after the closing ']': $TARGET_SPEC"
    fi
elif [[ $raw == *:* ]]; then
    remote_host=${raw%%:*}
    remote_path=${raw#*:}
else
    remote_host=$raw
    remote_path='.'
fi
[[ -n $remote_path ]] || remote_path='.'
[[ -n $remote_host ]] || die_usage "--target must include a host: $TARGET_SPEC"

# rsync's own host:path syntax needs the bracketed form back for an IPv6
# host (otherwise its colons are ambiguous with the path separator); ssh's
# plain argv form does not.
RSYNC_HOST=$remote_host
[[ $remote_host == *:* ]] && RSYNC_HOST="[$remote_host]"

# Single-quote a string for safe embedding in a remote shell command line.
shquote() { printf "'%s'" "${1//\'/\'\\\'\'}"; }

if ! ssh -o BatchMode=yes -o ConnectTimeout=10 -- "$remote_user@$remote_host" true 2>/dev/null; then
    die_usage "cannot reach $remote_user@$remote_host over ssh (passwordless/key auth required)"
fi
# Resolve the destination on the far side rather than testing it here. A
# relative --target path ("backups", or the default ".") is resolved by ssh
# against the REMOTE user's home, which is not the local working directory
# this script was started from - so resolving it locally can name a
# different directory entirely and let the overlap guard below pass on a
# pair of trees that really do overlap. Asking the remote shell for
# `pwd -P` both proves the directory exists and returns the only path that
# is meaningful for that comparison.
if ! REMOTE_CANON=$(ssh -o BatchMode=yes -o ConnectTimeout=10 -- "$remote_user@$remote_host" \
        "cd $(shquote "$remote_path") && pwd -P" 2>/dev/null); then
    die_usage "remote path does not exist or is not a directory: $remote_user@$remote_host:$remote_path (this script never creates it)"
fi
[[ -n $REMOTE_CANON ]] || die_usage "could not resolve the remote path $remote_user@$remote_host:$remote_path"

# Loopback guard: catch the case where host and path both resolve locally.
LOCAL_HOST=$(uname -n); LOCAL_HOST=${LOCAL_HOST%%.*}
if [[ $remote_host == "$LOCAL_HOST" || $remote_host == localhost || $remote_host == 127.0.0.1 || $remote_host == ::1 ]]; then
    # Already canonicalised by the remote shell above, so no local guessing
    # about what "." or a relative path means.
    resolved_remote_path=$REMOTE_CANON
    if [[ -d $resolved_remote_path ]]; then
        dest_prefix=$resolved_remote_path
        [[ $dest_prefix == '/' ]] && dest_prefix=''
        if [[ $resolved_remote_path == "$SRC" ]]; then
            die_usage "source and target resolve to the same local directory: $SRC"
        fi
        case "$resolved_remote_path" in
            "$src_prefix"/*) die_usage "target $resolved_remote_path is inside the source $SRC - repeated runs would copy the mirror into itself" ;;
        esac
        case "$SRC" in
            "$dest_prefix"/*) die_usage "source $SRC is inside the target $resolved_remote_path" ;;
        esac
    fi
fi

DEST_SPEC="$remote_user@$RSYNC_HOST:$remote_path"
DEST_TRAILING="${DEST_SPEC%/}/"

# ----------------------------------------------- exclude profile choice ---

if [[ -n $EXCLUDES && -n $PROFILE ]]; then
    die_usage "--excludes and --profile are mutually exclusive"
fi
if [[ -z $EXCLUDES ]]; then
    if [[ -z $PROFILE ]]; then
        if looks_like_home "$SRC"; then PROFILE=home; else PROFILE=system; fi
        PROFILE_AUTO=' (auto-selected)'
    else
        PROFILE_AUTO=''
    fi
    case $PROFILE in
        home|system|minimal) ;;
        *) die_usage "--profile must be home, system or minimal; got: $PROFILE" ;;
    esac
    EXCLUDES="$REPO_ROOT/profiles/excludes-$PROFILE.conf"
else
    PROFILE='custom'
    PROFILE_AUTO=''
fi

[[ -f $EXCLUDES ]] || die_usage "not a regular file: $EXCLUDES"
[[ -r $EXCLUDES ]] || die_usage "exclude file not readable: $EXCLUDES"

# ------------------------------------------------------------- selection --

ONLY_NORM=()
for p in "${ONLY[@]}"; do
    # An empty argument is a caller mistake (an unset variable in a wrapper
    # script), not a request for the whole tree - and norm_relpath turns it
    # into "." which would read as exactly that, silently widening the
    # scope of a --delete run from one subdirectory to the entire home.
    [[ -n $p ]] || die_usage "--only was given an empty path"
    p=$(norm_relpath "$p")
    validate_relpath "$p" || die_usage "invalid --only path"
    # Same rejection as rsync-restore.sh: say "omit --only" rather than
    # silently treating a root selection as the whole-tree default.
    if [[ $p == '.' ]]; then
        die_usage "--only '$p' selects the entire source - omit --only to copy everything"
    fi
    # -L too: a dangling symlink fails -e (it follows to a missing target)
    # but rsync --links can still copy the symlink itself.
    [[ -e "$SRC/$p" || -L "$SRC/$p" ]] || die_usage "path not present under source: $p"
    # Resolve the path's parent through any symlinks and confirm it is
    # still under $SRC. The selected item itself may be a symlink (rsync
    # copies it as one), but an intermediate component should not be able
    # to lead outside the source tree - relevant when --source is a shared
    # directory someone else can write to, not just your own $HOME.
    parent_dir=$(dirname -- "$SRC/$p")
    resolved_parent=$(cd -- "$parent_dir" 2>/dev/null && pwd -P) || die_usage "cannot resolve path: $p"
    case "$resolved_parent" in
        "$src_prefix"|"$src_prefix"/*) ;;
        *) die_usage "path escapes the source tree via a symlink: $p" ;;
    esac
    ONLY_NORM+=("$p")
done

# ------------------------------------------------------------- rsync opts -

AS_ROOT=0
[[ $(id -u) -eq 0 ]] && AS_ROOT=1 || true

# No --keep-dirlinks: rsync's own docs warn that it only belongs where you
# trust every symlink in the copy, since it makes rsync write through a
# destination symlink-to-directory instead of replacing it - which could
# write (and with --delete, remove) files outside the intended destination
# tree if that symlink points somewhere unexpected. The default behavior
# (replace the symlink with a real directory) stays contained to the
# correct destination path, which matters more here than preserving a
# symlink rsync didn't create in the first place.
# -e: use the same non-interactive ssh policy the preflight checks already
# verified works, instead of falling back to rsync's default remote shell
# (which could honor $RSYNC_RSH or prompt interactively).
RSYNC_OPTS=(--recursive --links --perms --times -D --hard-links --itemize-changes --human-readable
            -e "ssh -o BatchMode=yes -o ConnectTimeout=10")
OWNER_DESC='content only (not running as root)'
if ((AS_ROOT)); then
    RSYNC_OPTS+=(--owner --group)
    OWNER_DESC='owner, group and permissions'
fi
ACLX_DESC='not attempted'
if ((PRESERVE_ACLX)); then
    RSYNC_OPTS+=(--acls --xattrs)
    ACLX_DESC='attempted (ACLs + xattrs, incl. SELinux context)'
fi
((COMPRESS)) && RSYNC_OPTS+=(--compress) || true
((DELETE))   && RSYNC_OPTS+=(--delete-after) || true

printf '\n'
printf 'Source ............ %s\n' "$SRC"
printf 'Target ............ %s\n' "$DEST_SPEC"
printf 'Exclude profile ... %s%s -> %s\n' "$PROFILE" "$PROFILE_AUTO" "$(basename -- "$EXCLUDES")"
printf 'Ownership ......... %s\n' "$OWNER_DESC"
printf 'ACLs / xattrs ..... %s\n' "$ACLX_DESC"
printf 'Delete mode ....... %s\n' "$( ((DELETE)) && printf 'ON - deletions at the source are also removed on the target' || printf 'off - the target only ever grows/updates' )"
printf 'Selection ......... %s\n' "$( ((${#ONLY_NORM[@]} > 0)) && printf '%s path(s)' "${#ONLY_NORM[@]}" || printf 'entire source tree' )"
printf '\n'

TMPDIR_RUN=$(mktemp -d -- "${TMPDIR:-/tmp}/rsync-mirror-sh.XXXXXXXX")
# shellcheck disable=SC2329  # invoked by the EXIT trap below
cleanup() { rm -rf -- "$TMPDIR_RUN"; }
trap cleanup EXIT

EXCLUDES_USED="$TMPDIR_RUN/excludes.used"
translate_excludes_rsync "$SRC" "$EXCLUDES" "$EXCLUDES_USED"
EXCLUDE_ARGS=(--exclude-from "$EXCLUDES_USED")

if [[ $PROFILE == custom ]] && ((EXC_DROPPED > 0)); then
    warn "custom --excludes: $EXC_DROPPED of $((EXC_KEPT + EXC_DROPPED)) pattern(s) were dropped as outside the source root - check they use tar-exclude syntax (see --help), not rsync-native syntax:"
    grep '^# dropped' -- "$EXCLUDES_USED" | head -n 5 | sed 's/^/    | /' >&2 || true
fi

# Updates STATUS from an rsync exit code without ever downgrading it:
# 0 is clean. 24 (a source file vanished mid-read) is always a warning -
# expected on a live tree. 23 (partial transfer due to error) is also just
# a warning when --preserve-acls-xattrs is set, since failing to set an
# ACL/xattr without root is that flag's documented, expected outcome when
# not running as root - otherwise 23 is treated as a failure, since it can
# just as easily mean a genuine permission/I/O error. Shared by the dry-run
# preview below and the real sync further down, so neither leaks a raw
# rsync exit code through `set -e` or skips remaining --only paths.
STATUS=ok
note_rc() {
    local rc=$1
    if ((rc == 24)) || ((rc == 23 && PRESERVE_ACLX)); then
        if [[ $STATUS == ok ]]; then STATUS=ok_with_warnings; fi
    elif ((rc != 0)); then
        STATUS=failed
    fi
    return 0
}

if ((DRY_RUN)); then
    printf 'Mode .............. DRY RUN, nothing will be written\n\n'
    if ((${#ONLY_NORM[@]} > 0)); then
        for p in "${ONLY_NORM[@]}"; do
            rc=0
            rsync "${RSYNC_OPTS[@]}" --dry-run "${EXCLUDE_ARGS[@]}" --relative \
                -- "$SRC/./$p" "$DEST_TRAILING" || rc=$?
            note_rc "$rc"
        done
    else
        rc=0
        rsync "${RSYNC_OPTS[@]}" --dry-run "${EXCLUDE_ARGS[@]}" \
            -- "$SRC/" "$DEST_TRAILING" || rc=$?
        note_rc "$rc"
    fi
    if [[ $STATUS == failed ]]; then
        exit "$EX_FAIL"
    elif [[ $STATUS == ok_with_warnings ]] || ((WARN_COUNT > 0)); then
        exit "$EX_WARN"
    fi
    exit "$EX_OK"
fi

confirm "Start mirror sync to $remote_user@$remote_host?" || die_usage "aborted by user"

LOG_FILE_PATH=$(mktemp -- "${TMPDIR:-/tmp}/rsync-mirror-$(sanitize_name "$remote_host")-XXXXXXXX.log")
chmod 0600 -- "$LOG_FILE_PATH" 2>/dev/null || true
printf 'Log .............. %s\n\n' "$LOG_FILE_PATH"
log_init "$LOG_FILE_PATH"
log "rsync-mirror.sh $TOOLKIT_VERSION starting"
log "source=$SRC target=$DEST_SPEC"
log "exclude profile '$PROFILE' ($(basename -- "$EXCLUDES")): $EXC_KEPT pattern(s) applied, $EXC_DROPPED outside this source"

# ------------------------------------------------------------- sync ------

RSYNC_ERRLOG="$TMPDIR_RUN/rsync.stderr"
if ((${#ONLY_NORM[@]} > 0)); then
    for p in "${ONLY_NORM[@]}"; do
        log "syncing selected path: $p"
        rc=0
        rsync "${RSYNC_OPTS[@]}" "${EXCLUDE_ARGS[@]}" --relative \
            -- "$SRC/./$p" "$DEST_TRAILING" 2>>"$RSYNC_ERRLOG" || rc=$?
        note_rc "$rc"
    done
else
    log "syncing the whole source tree"
    rc=0
    rsync "${RSYNC_OPTS[@]}" "${EXCLUDE_ARGS[@]}" \
        -- "$SRC/" "$DEST_TRAILING" 2>>"$RSYNC_ERRLOG" || rc=$?
    note_rc "$rc"
fi

if [[ $STATUS == ok ]]; then
    log "rsync finished cleanly"
elif [[ $STATUS == ok_with_warnings ]]; then
    n=$(grep -c . -- "$RSYNC_ERRLOG" || true)
    warn "rsync reported ${n:-0} message(s) - full output saved to the log, summarized below"
    tail -n 10 -- "$RSYNC_ERRLOG" | sed 's/^/    | /' >&2 || true
else
    err "rsync failed - full output saved to the log"
    tail -n 20 -- "$RSYNC_ERRLOG" | sed 's/^/    | /' >&2 || true
fi

if [[ -s $RSYNC_ERRLOG ]]; then
    { printf -- '--- full rsync stderr ---\n'; cat -- "$RSYNC_ERRLOG"; } >>"$LOG_FILE_PATH" 2>/dev/null || true
fi

# ------------------------------------------------------------- verify ----

if ((DO_VERIFY)) && [[ $STATUS != failed ]]; then
    log "verifying: dry-run diff between source and target"
    DIFF_OUT="$TMPDIR_RUN/verify.diff"
    : >"$DIFF_OUT"
    verify_rc=0
    verify_incomplete=0
    if ((${#ONLY_NORM[@]} > 0)); then
        for p in "${ONLY_NORM[@]}"; do
            vrc=0
            rsync "${RSYNC_OPTS[@]}" --dry-run "${EXCLUDE_ARGS[@]}" --relative \
                -- "$SRC/./$p" "$DEST_TRAILING" >>"$DIFF_OUT" 2>&1 || vrc=$?
            # Unlike the main sync, a dry run never attempts the writes that
            # make exit 23 benign under --preserve-acls-xattrs, so only 24
            # (vanished source file, a live-tree race) is tolerated here -
            # and even then, it only means the comparison is incomplete,
            # not that the vanished file was confirmed to match.
            if ((vrc == 24)); then
                verify_incomplete=1
            elif ((vrc != 0)); then
                verify_rc=$vrc
            fi
        done
    else
        vrc=0
        rsync "${RSYNC_OPTS[@]}" --dry-run "${EXCLUDE_ARGS[@]}" \
            -- "$SRC/" "$DEST_TRAILING" >"$DIFF_OUT" 2>&1 || vrc=$?
        if ((vrc == 24)); then
            verify_incomplete=1
        elif ((vrc != 0)); then
            verify_rc=$vrc
        fi
    fi
    if ((verify_rc != 0)); then
        err "verify: rsync could not complete the comparison (exit $verify_rc) - see details below"
        tail -n 20 -- "$DIFF_OUT" | sed 's/^/    | /' >&2 || true
        STATUS=failed
    else
        # itemize-changes lines start with 11 non-space marker characters; a
        # clean sync produces none (ignoring rsync's own summary lines).
        remaining=$(grep -cE '^[<>ch.*][fdLDS]' -- "$DIFF_OUT" || true)
        if ((${remaining:-0} > 0)); then
            warn "verify: $remaining item(s) still differ after the sync - see details below"
            head -n 10 -- "$DIFF_OUT" | sed 's/^/    | /' >&2 || true
            if [[ $STATUS == ok ]]; then STATUS=ok_with_warnings; fi
        elif ((verify_incomplete)); then
            warn "verify: comparison incomplete - a source file vanished during the check (expected on a live tree); everything else that could be compared matches"
            if [[ $STATUS == ok ]]; then STATUS=ok_with_warnings; fi
        else
            log "verify: target matches source (modulo excludes)"
        fi
    fi

    if [[ -s $DIFF_OUT ]]; then
        { printf -- '--- full verify diff ---\n'; cat -- "$DIFF_OUT"; } >>"$LOG_FILE_PATH" 2>/dev/null || true
    fi
fi

printf '\n'
log "mirror $STATUS: $DEST_SPEC"

if [[ $STATUS == failed ]]; then
    exit "$EX_FAIL"
elif [[ $STATUS == ok_with_warnings || $WARN_COUNT -gt 0 ]]; then
    exit "$EX_WARN"
fi
exit "$EX_OK"
