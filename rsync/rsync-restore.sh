#!/usr/bin/env bash
#
# rsync-restore.sh - restore from a mirror created by rsync-backup.sh.
#
# Unlike restore.sh, this never hard-requires root: ownership/ACL/SELinux
# fidelity is opt-in (see rsync-backup.sh), so running unprivileged is a
# normal, supported way to use this tool, not a degraded fallback.

set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd -P)
# shellcheck source=../lib/common.sh
source "$REPO_ROOT/lib/common.sh"

BACKUP_DIR=''
TARGET=''
ONLY=()
EXCLUDES=''
PROFILE=''
DELETE=0
PRESERVE_ACLX=0
COMPRESS=0
DRY_RUN=0
DO_LIST=0
FORCE=0

usage() {
    cat <<'EOF'
Usage: rsync-restore.sh --backup <mirror-dir> --target <dir> [options]
       rsync-restore.sh --backup <mirror-dir> --list

Required:
  --backup DIR          a mirror directory created by rsync-backup.sh
  --target DIR          where to restore (created if missing).
                        Never defaults to the original source path.

Selection:
  --only RELPATH        restore only this path (repeatable). Relative to the
                        original source, e.g. --only projects/myrepo.
                        Without --only, the whole mirror is restored.

Options:
  --profile NAME         re-apply an exclude profile during restore
                        (home | system | minimal)
  --excludes FILE       re-apply this exclude file during restore
  --delete              make the target an exact mirror of the backup
                        (rsync --delete-after) instead of additive/overwrite
  --preserve-acls-xattrs
                        also restore ACLs and xattrs (incl. SELinux context),
                        if rsync-backup.sh captured them. Needs root to be
                        fully effective.
  --compress            rsync -z (useful for a network/NAS source)
  --dry-run             list what would be restored; write nothing
  --force               allow a whole restore into a non-empty target
  --list                show the mirror's summary, then exit
  --yes                 assume yes to confirmations
  -h, --help            this help
EOF
}

while (($#)); do
    case $1 in
        --backup)               BACKUP_DIR=${2-};     shift 2 ;;
        --target)               TARGET=${2-};         shift 2 ;;
        --only)                 ONLY+=("${2-}");      shift 2 ;;
        --profile)              PROFILE=${2-};        shift 2 ;;
        --excludes)             EXCLUDES=${2-};       shift 2 ;;
        --delete)               DELETE=1;             shift ;;
        --preserve-acls-xattrs) PRESERVE_ACLX=1;      shift ;;
        --compress)             COMPRESS=1;           shift ;;
        --dry-run)              DRY_RUN=1;            shift ;;
        --list)                 DO_LIST=1;            shift ;;
        --force)                FORCE=1;              shift ;;
        --yes|-y)               ASSUME_YES=1;         shift ;;
        -h|--help)              usage; exit "$EX_OK" ;;
        *)                      usage >&2; die_usage "unknown argument: $1" ;;
    esac
done

[[ -n $BACKUP_DIR ]] || { usage >&2; die_usage "--backup is required"; }
need_cmd rsync find awk

require_rsync_mirror_dir "$BACKUP_DIR"
BACKUP_DIR=$(cd -- "$BACKUP_DIR" && pwd -P)
CONTENT="$BACKUP_DIR/content"
META="$BACKUP_DIR/rsync.meta"

ORIG_SOURCE=$(meta_get "$META" source || printf 'unknown')
ORIG_USER=$(meta_get "$META" user     || printf 'unknown')
ORIG_HOST=$(meta_get "$META" host     || printf 'unknown')

# ----------------------------------------------------------------- list ---

if ((DO_LIST)); then
    printf 'Mirror ........... %s\n' "$BACKUP_DIR"
    printf 'From host ........ %s\n' "$ORIG_HOST"
    printf 'Original source .. %s (user %s)\n' "$ORIG_SOURCE" "$ORIG_USER"
    printf 'Last sync ........ %s\n' "$(meta_get "$META" finished || echo '?')"
    printf 'Status ........... %s\n' "$(meta_get "$META" status || echo '?')"
    printf 'Delete mode ...... %s\n' "$(meta_get "$META" delete_mode || echo '?')"
    printf 'ACLs / xattrs .... %s\n\n' "$(meta_get "$META" acl_xattr_mode || echo '?')"
    printf 'Top-level entries:\n'
    find "$CONTENT" -mindepth 1 -maxdepth 1 -printf '  %f\n' 2>/dev/null | sort
    exit "$EX_OK"
fi

[[ -n $TARGET ]] || { usage >&2; die_usage "--target is required (use --list to inspect a mirror)"; }

# ------------------------------------------------------------ selection ---

if [[ -n $EXCLUDES && -n $PROFILE ]]; then
    die_usage "--excludes and --profile are mutually exclusive"
fi
if [[ -n $PROFILE ]]; then
    case $PROFILE in
        home|system|minimal) ;;
        *) die_usage "--profile must be home, system or minimal; got: $PROFILE" ;;
    esac
    EXCLUDES="$REPO_ROOT/profiles/excludes-$PROFILE.conf"
fi
if [[ -n $EXCLUDES ]]; then
    [[ -r $EXCLUDES ]] || die_usage "exclude file not readable: $EXCLUDES"
fi

ONLY_NORM=()
for p in "${ONLY[@]}"; do
    p=${p#./}
    p=${p%/}
    validate_relpath "$p" || die_usage "invalid --only path"
    [[ -e "$CONTENT/$p" ]] || die_usage "path not present in this mirror: $p"
    ONLY_NORM+=("$p")
done

# ------------------------------------------------------------ privileges --

AS_ROOT=0
[[ $(id -u) -eq 0 ]] && AS_ROOT=1 || true
if ((AS_ROOT == 0)); then
    warn "not running as root: restored files will be owned by $(id -un), and ACLs/SELinux contexts (if any) will not be applied"
fi

# -------------------------------------------------------------- target ----

if [[ -e $TARGET && ! -d $TARGET ]]; then
    die_usage "target exists and is not a directory: $TARGET"
fi
if ((DRY_RUN)); then
    TARGET=$(realpath -m -- "$TARGET")
else
    mkdir -p -- "$TARGET"
    TARGET=$(cd -- "$TARGET" && pwd -P)
fi
[[ $TARGET != '/' ]] || die_usage "refusing to restore into / - name a real directory"

case "$BACKUP_DIR/" in
    "$TARGET"/*) die_usage "the mirror directory is inside the restore target" ;;
esac

target_is_empty() { [[ -z $(find "$1" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]]; }

if ((${#ONLY_NORM[@]} == 0)) && ! target_is_empty "$TARGET" && ((FORCE == 0)); then
    die_usage "target is not empty: $TARGET (pass --force to restore the whole mirror into it anyway)"
fi

# ------------------------------------------------------------ rsync opts --

RSYNC_OPTS=(--recursive --links --perms --times -D --hard-links --itemize-changes --human-readable)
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

TMPDIR_RUN=$(mktemp -d -- "${TMPDIR:-/tmp}/rsync-restore-sh.XXXXXXXX")
# shellcheck disable=SC2329  # invoked by the EXIT trap below
cleanup() { rm -rf -- "$TMPDIR_RUN"; }
trap cleanup EXIT

EXCLUDE_ARGS=()
if [[ -n $EXCLUDES ]]; then
    EXCLUDES_USED="$TMPDIR_RUN/excludes.used"
    translate_excludes_rsync "$CONTENT" "$EXCLUDES" "$EXCLUDES_USED"
    EXCLUDE_ARGS=(--exclude-from "$EXCLUDES_USED")
fi

# ------------------------------------------------------------- summary ----

printf '\n'
printf 'Mirror ........... %s\n' "$BACKUP_DIR"
printf 'Original source .. %s (host %s, user %s)\n' "$ORIG_SOURCE" "$ORIG_HOST" "$ORIG_USER"
printf 'Restore target ... %s\n' "$TARGET"
printf 'Paths ............ %s\n' "$( ((${#ONLY_NORM[@]} > 0)) && printf '%s' "${#ONLY_NORM[@]}" || printf 'all' )"
printf 'Ownership ........ %s\n' "$OWNER_DESC"
printf 'ACLs / xattrs .... %s\n' "$ACLX_DESC"
printf 'Delete mode ...... %s\n' "$( ((DELETE)) && printf 'ON - target becomes an exact mirror' || printf 'off - additive/overwrite only' )"
((DRY_RUN)) && printf 'Mode ............. DRY RUN, nothing will be written\n' || true
printf '\n'

if ((DRY_RUN == 0)); then
    confirm "Proceed with restore?" || die_usage "aborted by user"
    if [[ -w $BACKUP_DIR ]]; then
        log_init "$BACKUP_DIR/restore.log"
    else
        log_init "${TMPDIR:-/tmp}/rsync-restore-$(date '+%Y%m%d-%H%M%S').log"
    fi
    printf 'Log .............. %s\n\n' "$LOG_FILE"
fi

log "rsync-restore.sh $TOOLKIT_VERSION: $BACKUP_DIR -> $TARGET"

# ------------------------------------------------------------- restore ----

DRY_OPTS=()
((DRY_RUN)) && DRY_OPTS=(--dry-run) || true

rc_total=0
RSYNC_ERRLOG="$TMPDIR_RUN/rsync.stderr"

if ((${#ONLY_NORM[@]} > 0)); then
    for p in "${ONLY_NORM[@]}"; do
        log "restoring selected path: $p"
        rc=0
        rsync "${RSYNC_OPTS[@]}" "${DRY_OPTS[@]}" "${EXCLUDE_ARGS[@]}" \
            --relative -- "$CONTENT/./$p" "$TARGET/" 2>>"$RSYNC_ERRLOG" || rc=$?
        if ((rc != 0 && rc != 23 && rc != 24)); then
            err "restoring $p: rsync exited with status $rc"
            rc_total=1
        fi
    done
else
    log "restoring the whole mirror"
    rc=0
    rsync "${RSYNC_OPTS[@]}" "${DRY_OPTS[@]}" "${EXCLUDE_ARGS[@]}" \
        -- "$CONTENT/" "$TARGET/" 2>>"$RSYNC_ERRLOG" || rc=$?
    if ((rc != 0 && rc != 23 && rc != 24)); then
        err "rsync exited with status $rc"
        rc_total=1
    fi
fi

if [[ -s $RSYNC_ERRLOG ]]; then
    n=$(grep -c . -- "$RSYNC_ERRLOG" || true)
    warn "rsync reported ${n:-0} message(s) during restore"
    tail -n 10 -- "$RSYNC_ERRLOG" | sed 's/^/    | /' >&2 || true
fi

if ((rc_total != 0)); then
    err "restore finished with errors"
    exit "$EX_FAIL"
fi
if ((DRY_RUN)); then
    log "dry run complete; nothing was written"
else
    log "restore complete: $TARGET"
    log "verify it with: diff -r (content), and if --preserve-acls-xattrs was used: getfacl -R, ls -ZR"
fi
if ((WARN_COUNT > 0)); then exit "$EX_WARN"; fi
exit "$EX_OK"
