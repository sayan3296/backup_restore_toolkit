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
        --profile)              PROFILE=${2-};     need_value --profile "$PROFILE";      shift 2 ;;
        --excludes)             EXCLUDES=${2-};    need_value --excludes "$EXCLUDES";    shift 2 ;;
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
# content/ is what rsync actually reads, and it may be a symlink pointing
# somewhere else entirely. Resolve it once, here, so both the overlap
# checks and the --only containment test compare against where the data
# really lives rather than where the mirror directory happens to sit.
CONTENT_REAL=$(cd -- "$CONTENT" && pwd -P) || die_usage "cannot resolve the mirror's content directory: $CONTENT"

ORIG_SOURCE=$(meta_get "$META" source || printf 'unknown')
ORIG_USER=$(meta_get "$META" user     || printf 'unknown')
ORIG_HOST=$(meta_get "$META" host     || printf 'unknown')
ORIG_STATUS=$(meta_get "$META" status || printf 'unknown')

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

# A mirror that is anything short of a confirmed-clean backup does not
# describe everything the source held. Deleting target files merely because
# such a mirror lacks them destroys data that was never backed up in the
# first place, and nothing here can undo it.
#
# 'ok' is the only status that qualifies. 'ok_with_warnings' does not:
# rsync-backup.sh raises it for exit 23 as well as 24, and 23 is a partial
# transfer caused by an error - precisely the case where files are missing
# from the mirror for a reason that has nothing to do with the source. It
# is also set when the post-sync verify still saw differences. Restoring
# what the mirror does contain stays available - just without --delete.
assert_delete_allowed() {
    local st=$1
    ((DELETE)) || return 0
    if [[ $st != ok ]]; then
        die_usage "refusing --delete: this mirror is marked '$st' rather than 'ok', so it may not hold everything the source had, and --delete would remove target files that were never backed up. Re-run the backup until it reports 'ok', or restore without --delete."
    fi
    return 0
}
assert_delete_allowed "$ORIG_STATUS"

# ------------------------------------------------------------ selection ---

if [[ -n $EXCLUDES && -n $PROFILE ]]; then
    die_usage "--excludes and --profile are mutually exclusive"
fi
EXCLUDES_KIND=''
if [[ -n $PROFILE ]]; then
    case $PROFILE in
        home|system|minimal) ;;
        *) die_usage "--profile must be home, system or minimal; got: $PROFILE" ;;
    esac
    EXCLUDES="$REPO_ROOT/profiles/excludes-$PROFILE.conf"
    EXCLUDES_KIND=profile
elif [[ -n $EXCLUDES ]]; then
    EXCLUDES_KIND=custom
fi
if [[ -n $EXCLUDES ]]; then
    [[ -f $EXCLUDES ]] || die_usage "not a regular file: $EXCLUDES"
    [[ -r $EXCLUDES ]] || die_usage "exclude file not readable: $EXCLUDES"
fi

ONLY_NORM=()
# CONTENT_REAL is resolved once near the top, alongside BACKUP_DIR.
for p in "${ONLY[@]}"; do
    # Before normalising: an empty argument is a caller mistake (an unset
    # variable in a wrapper script), not a request for the whole tree, and
    # norm_relpath turns it into "." which would read as exactly that.
    [[ -n $p ]] || die_usage "--only was given an empty path"
    # Normalise: "." has many spellings ("./.", "././.", ".//.") and the
    # guard below has to catch all of them, not just the literal dot.
    p=$(norm_relpath "$p")
    validate_relpath "$p" || die_usage "invalid --only path"
    # "." selects the whole content tree, but having any selection at all
    # is what skips the non-empty-target and --force guards below, so it
    # would restore everything past the very checks meant to govern that.
    if [[ $p == '.' ]]; then
        die_usage "--only '$p' selects the entire mirror - omit --only to restore everything, so the non-empty target guard applies"
    fi
    # -L too: a dangling symlink fails -e (it follows to a missing target)
    # but rsync --links can still restore the symlink itself.
    [[ -e "$CONTENT/$p" || -L "$CONTENT/$p" ]] || die_usage "path not present in this mirror: $p"
    # The selected item may itself be a symlink, but an intermediate
    # component must not lead outside the mirror's content tree.
    parent_dir=$(dirname -- "$CONTENT/$p")
    resolved_parent=$(cd -- "$parent_dir" 2>/dev/null && pwd -P) || die_usage "cannot resolve path: $p"
    case "$resolved_parent" in
        "$CONTENT_REAL"|"$CONTENT_REAL"/*) ;;
        *) die_usage "path escapes the mirror content tree via a symlink: $p" ;;
    esac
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
TARGET=$(realpath -m -- "$TARGET")
[[ $TARGET != '/' ]] || die_usage "refusing to restore into / - name a real directory"

# Reject equality and overlap in BOTH directions, before anything is
# created: restoring a mirror into itself, or into a directory beneath it,
# would have rsync reading back what it is still writing.
backup_prefix=$BACKUP_DIR
target_prefix=$TARGET
[[ $backup_prefix == '/' ]] && backup_prefix=''
[[ $target_prefix == '/' ]] && target_prefix=''
if [[ $TARGET == "$BACKUP_DIR" ]]; then
    die_usage "the restore target is the mirror directory itself: $TARGET"
fi
case "$BACKUP_DIR" in
    "$target_prefix"/*) die_usage "the mirror directory $BACKUP_DIR is inside the restore target $TARGET" ;;
esac
case "$TARGET" in
    "$backup_prefix"/*) die_usage "the restore target $TARGET is inside the mirror directory $BACKUP_DIR" ;;
esac

# The same pair of checks against the RESOLVED content directory. When
# content/ is a symlink the two can differ: the mirror directory may sit
# well outside the target while the data it serves lives inside it, which
# would have rsync reading from the tree it is writing to.
content_prefix=$CONTENT_REAL
[[ $content_prefix == '/' ]] && content_prefix=''
if [[ $TARGET == "$CONTENT_REAL" ]]; then
    die_usage "the restore target is the mirror's content directory itself: $TARGET"
fi
case "$CONTENT_REAL" in
    "$target_prefix"/*) die_usage "the mirror's content directory resolves to $CONTENT_REAL, which is inside the restore target $TARGET" ;;
esac
case "$TARGET" in
    "$content_prefix"/*) die_usage "the restore target $TARGET is inside the mirror's content directory $CONTENT_REAL" ;;
esac

if ((DRY_RUN == 0)); then
    mkdir -p -- "$TARGET" || die_usage "cannot create the restore target: $TARGET"
    TARGET=$(cd -- "$TARGET" && pwd -P) || die_usage "cannot enter the restore target: $TARGET"
fi

# A target that does not exist yet is empty. One that cannot be read is
# NOT assumed empty: swallowing find's status would clear the non-empty
# guard and allow a whole-mirror restore over files we could not see.
target_is_empty() {
    local out
    [[ -d $1 ]] || return 0
    if ! out=$(find "$1" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null); then
        die_usage "cannot determine whether $1 is empty (find failed - permissions?). Refusing to continue rather than assume it is."
    fi
    [[ -z $out ]]
}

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

# Whatever the backup skipped is, by definition, absent from content/ - so
# a --delete restore would see those paths on the target, find no
# counterpart, and remove them. The home profile skips things that are
# large but NOT cheaply replaceable: .local/share/libvirt/images,
# .local/share/containers, Steam, vagrant boxes. Restoring a home after a
# disk swap would wipe the VMs.
#
# rsync already protects excluded paths on the receiver from --delete (that
# is what --delete-excluded exists to override, and it is deliberately not
# used here), so replaying the backup's own saved pattern list is enough.
if ((DELETE)); then
    MIRROR_EXCLUDES="$BACKUP_DIR/excludes.used"
    if [[ ! -f $MIRROR_EXCLUDES || ! -r $MIRROR_EXCLUDES ]]; then
        die_usage "refusing --delete: this mirror has no readable excludes.used, so the paths its backup deliberately skipped cannot be identified - and --delete would remove exactly those from the target. Restore without --delete."
    fi
    # Zero bytes is never a legitimate excludes.used: translate_excludes_rsync()
    # always writes a header, so even a profile that contributes no patterns
    # at all produces several comment lines. An empty file therefore means
    # truncation, and rsync would silently read it as "nothing is protected"
    # - the one interpretation that deletes the data the backup skipped.
    if [[ ! -s $MIRROR_EXCLUDES ]]; then
        die_usage "refusing --delete: $MIRROR_EXCLUDES is empty, which no backup produces - it has been truncated, so the paths the backup skipped can no longer be identified and --delete would remove them. Re-run the backup to regenerate it, or restore without --delete."
    fi
    EXCLUDE_ARGS+=(--exclude-from "$MIRROR_EXCLUDES")
    log "--delete: replaying the backup's own exclusions from excludes.used so paths it skipped are not deleted from the target"
fi

if [[ -n $EXCLUDES ]]; then
    EXCLUDES_USED="$TMPDIR_RUN/excludes.used"
    # Patterns are written in terms of the ORIGINAL filesystem layout
    # (/var/cache, /home/u/.cache), not the mirror's path on the backup
    # disk. content/ reproduces that layout, so translating against the
    # recorded source yields exactly the relative patterns rsync needs
    # when the transfer root is content/. Translating against $CONTENT
    # instead would classify every absolute pattern as "outside" and drop
    # it silently.
    exc_root=$ORIG_SOURCE
    if [[ $exc_root != /* ]]; then
        warn "this mirror does not record the source it was taken from, so absolute exclude patterns cannot be mapped onto its content and will be dropped"
        exc_root=$CONTENT
    fi
    translate_excludes_rsync "$exc_root" "$EXCLUDES" "$EXCLUDES_USED"
    log "exclude ${EXCLUDES_KIND} ($(basename -- "$EXCLUDES")): $EXC_KEPT pattern(s) applied, $EXC_DROPPED outside $exc_root"
    # A profile legitimately carries patterns for trees this mirror never
    # held (the system profile against a /home mirror), so only flag drops
    # for a hand-written list, where they usually mean the wrong syntax or
    # the wrong root.
    if [[ $EXCLUDES_KIND == custom ]] && ((EXC_DROPPED > 0)); then
        warn "custom --excludes: $EXC_DROPPED of $((EXC_KEPT + EXC_DROPPED)) pattern(s) were dropped as outside $exc_root - check they use tar-exclude syntax and match the mirror's original source:"
        grep '^# dropped' -- "$EXCLUDES_USED" | head -n 5 | sed 's/^/    | /' >&2 || true
    fi
    # += not =, so a --delete run keeps the mirror's own exclusions above.
    EXCLUDE_ARGS+=(--exclude-from "$EXCLUDES_USED")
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

# The mirror records its own outcome. Anything other than a clean finish
# means the content tree may be partial, so say so before restoring from it.
case $ORIG_STATUS in
    ok) ;;
    in_progress) warn "this mirror is marked '$ORIG_STATUS': the backup that wrote it never finished, so the content may be incomplete" ;;
    failed)      warn "this mirror is marked '$ORIG_STATUS': the backup that wrote it reported errors, so the content may be incomplete" ;;
    *)           warn "this mirror is marked '$ORIG_STATUS' rather than 'ok' - the content may be incomplete" ;;
esac

if ((DRY_RUN == 0)); then
    confirm "Proceed with restore?" || die_usage "aborted by user"
    # Shared: concurrent restores from one mirror are fine, a backup
    # writing it at the same time is not. Skipped for --dry-run, which
    # promises to write nothing - including a lock file.
    lock_mirror "$BACKUP_DIR" shared
    # The status read at startup is stale by now: confirm can wait on the
    # user indefinitely, and a backup could have run and failed in that
    # window. Re-read it under the lock before anything is written.
    FRESH_STATUS=$(meta_get "$META" status || printf 'unknown')
    if [[ $FRESH_STATUS != "$ORIG_STATUS" ]]; then
        warn "this mirror's status changed from '$ORIG_STATUS' to '$FRESH_STATUS' while waiting - another backup ran in the meantime"
        ORIG_STATUS=$FRESH_STATUS
    fi
    assert_delete_allowed "$FRESH_STATUS"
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
