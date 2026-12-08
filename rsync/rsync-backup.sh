#!/usr/bin/env bash
#
# rsync-backup.sh - simplified, incremental companion to backup.sh.
#
# Keeps a single, persistently-updated mirror of a directory tree using
# rsync, instead of backup.sh's dated tar archives. Trades point-in-time
# history for fast delta transfers on repeat runs, and for avoiding the
# SELinux/ACL/xattr replay machinery that produces "Operation not permitted"
# noise when the destination or privilege level can't support it - by
# default this script does not even attempt that metadata; see
# --preserve-acls-xattrs.
#
# Read-only with respect to the source: nothing here ever writes to it.

set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd -P)
# shellcheck source=../lib/common.sh
source "$REPO_ROOT/lib/common.sh"

SRC=''
DEST=''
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
Usage: rsync-backup.sh --source <dir> --dest <disk-path> [options]

Keeps ONE persistently-updated mirror of a directory tree on another disk,
using rsync. Re-running transfers only what changed. Unlike backup.sh, this
has no dated history - it is a live mirror, not a point-in-time snapshot.

Required:
  --source DIR         directory to mirror (e.g. /home/$USER, /etc, /srv/data)
  --dest DIR           writable path on the destination disk

Options:
  --profile NAME        exclude profile: home | system | minimal.
                        Default: home when --source is a user's home
                        directory, system otherwise. Same profile files as
                        backup.sh (profiles/excludes-*.conf), translated to
                        rsync syntax - see translate_excludes_rsync() in
                        lib/common.sh.
  --excludes FILE       use this exclude file instead of a profile
  --delete              also mirror deletions (rsync --delete-after).
                        OFF by default: this mirror has no history, so a
                        deletion at the source would otherwise become
                        unrecoverable on the next run.
  --preserve-acls-xattrs
                        also carry ACLs and xattrs (incl. the SELinux
                        context, stored as a xattr). Only meaningful on a
                        Linux-native destination, and only fully effective
                        running as root - this is exactly the metadata that
                        throws permission/SELinux errors when it can't be
                        set, which is why it is opt-in.
  --compress            rsync -z (useful for a network/NAS destination)
  --dry-run             show what would transfer/delete; write nothing
  --no-verify           skip the post-sync dry-run diff check
  --force               allow --source / (root filesystem only)
  --yes                 assume yes to all confirmations
  -h, --help            this help

Produces
  <dest>/fedora-rsync-mirror/<host>/<source-slug>/content/
plus rsync.meta, excludes.used and rsync.log alongside it. The source slug
is derived the same way as backup.sh's (/home/$USER -> home-$USER), so this
can share a disk with backup.sh's own fedora-backup/ tree without colliding.
EOF
}

# ------------------------------------------------------------ arguments ---

while (($#)); do
    case $1 in
        --source)               SRC=${2-};            shift 2 ;;
        --dest)                 DEST=${2-};           shift 2 ;;
        --excludes)             EXCLUDES=${2-};       shift 2 ;;
        --profile)              PROFILE=${2-};        shift 2 ;;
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

[[ -n $SRC  ]] || { usage >&2; die_usage "--source is required"; }
[[ -n $DEST ]] || { usage >&2; die_usage "--dest is required"; }

need_cmd rsync find awk sort findmnt df date uname

# ------------------------------------------------------------- preflight --

[[ -d $SRC ]] || die_usage "source is not a directory: $SRC"
[[ -r $SRC && -x $SRC ]] || die_usage "source is not readable: $SRC"
SRC=$(cd -- "$SRC" && pwd -P)

if [[ $SRC == '/' ]] && ((FORCE == 0)); then
    die_usage "refusing to mirror / without --force. This would also pull in /proc, /sys and other pseudo-filesystems unless excluded. Mirror real mounts as their own sources, or pass --force if that is what you want."
fi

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

[[ -r $EXCLUDES ]] || die_usage "exclude file not readable: $EXCLUDES"

[[ -d $DEST ]] || die_usage "destination is not a directory: $DEST"
[[ -w $DEST ]] || die_usage "destination is not writable: $DEST"
DEST=$(cd -- "$DEST" && pwd -P)

# Same self-containment checks as backup.sh: the destination must not be
# somewhere this run would read back.
src_prefix=$SRC
dest_prefix=$DEST
if [[ $src_prefix  == '/' ]]; then src_prefix='';  fi
if [[ $dest_prefix == '/' ]]; then dest_prefix=''; fi

if [[ "$SRC/" == "$dest_prefix"/* ]]; then
    die_usage "the source $SRC is inside the destination $DEST"
fi
log_pending_dest_note=0
if [[ "$DEST/" == "$src_prefix"/* ]]; then
    if [[ $(stat -c %d -- "$SRC") == "$(stat -c %d -- "$DEST")" ]]; then
        die_usage "destination $DEST is inside the source $SRC on the same filesystem - the mirror would try to copy itself"
    fi
    log_pending_dest_note=1
fi

DEST_FS=$(fstype_of "$DEST")
SRC_FS=$(fstype_of "$SRC")

HOST=$(uname -n)
HOST=${HOST%%.*}
SRC_SLUG=$(source_slug "$SRC")
MIRROR_ROOT="$DEST/fedora-rsync-mirror/$(sanitize_name "$HOST")/$SRC_SLUG"
CONTENT="$MIRROR_ROOT/content"
META="$MIRROR_ROOT/rsync.meta"
EXCLUDES_USED="$MIRROR_ROOT/excludes.used"

# ------------------------------------------------------------- rsync opts -

AS_ROOT=0
[[ $(id -u) -eq 0 ]] && AS_ROOT=1 || true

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

printf '\n'
printf 'Source ............ %s (%s)\n' "$SRC" "$SRC_FS"
printf 'Mirror ............ %s (%s)\n' "$CONTENT" "$DEST_FS"
if ((log_pending_dest_note)); then
    printf 'Note .............. the destination sits under the source but on a\n'
    printf '                   different filesystem; rsync only crosses into it\n'
    printf '                   because it is a separate mount.\n'
fi
printf 'Exclude profile ... %s%s -> %s\n' "$PROFILE" "$PROFILE_AUTO" "$(basename -- "$EXCLUDES")"
printf 'Ownership ......... %s\n' "$OWNER_DESC"
printf 'ACLs / xattrs ..... %s\n' "$ACLX_DESC"
printf 'Delete mode ....... %s\n' "$( ((DELETE)) && printf 'ON - deletions at the source are mirrored' || printf 'off - this mirror only ever grows/updates' )"
printf 'SELinux ........... %s\n' "$(selinux_mode)"
df -h -- "$DEST" | sed 's/^/  /'
if [[ $DEST_FS == 'vfat' || $DEST_FS == 'msdos' ]]; then
    printf '\n!! Destination is %s: any single file over 4 GiB will fail to copy.\n' "$DEST_FS"
fi
printf '\n'

if ((DRY_RUN)); then
    printf 'Mode .............. DRY RUN, nothing will be written\n\n'
    TMPDIR_RUN=$(mktemp -d -- "${TMPDIR:-/tmp}/rsync-backup-sh.XXXXXXXX")
    # shellcheck disable=SC2329  # invoked by the EXIT trap below
    cleanup() { rm -rf -- "$TMPDIR_RUN"; }
    trap cleanup EXIT
    translate_excludes_rsync "$SRC" "$EXCLUDES" "$TMPDIR_RUN/excludes.used"
    rsync "${RSYNC_OPTS[@]}" --dry-run --exclude-from "$TMPDIR_RUN/excludes.used" \
        -- "$SRC/" "$CONTENT/"
    exit "$EX_OK"
fi

confirm "Start mirror sync?" || die_usage "aborted by user"

mkdir -p -- "$CONTENT"
# Best-effort: on the exFAT/NTFS destinations this toolkit targets, chmod
# commonly cannot persist per-file permission bits at all, so this is not a
# real access control - see docs/known-limitations.md.
chmod 0700 -- "$MIRROR_ROOT" 2>/dev/null || true

TMPDIR_RUN=$(mktemp -d -- "${TMPDIR:-/tmp}/rsync-backup-sh.XXXXXXXX")
# shellcheck disable=SC2329  # invoked by the EXIT trap below
cleanup() { rm -rf -- "$TMPDIR_RUN"; }
trap cleanup EXIT

log_init "$MIRROR_ROOT/rsync.log"
log "rsync-backup.sh $TOOLKIT_VERSION starting"
log "source=$SRC mirror=$CONTENT"

translate_excludes_rsync "$SRC" "$EXCLUDES" "$EXCLUDES_USED"
log "exclude profile '$PROFILE' ($(basename -- "$EXCLUDES")): $EXC_KEPT pattern(s) applied, $EXC_DROPPED outside this source"

# ------------------------------------------------------------- sync ------

RSYNC_ERRLOG="$TMPDIR_RUN/rsync.stderr"
rc=0
rsync "${RSYNC_OPTS[@]}" --exclude-from "$EXCLUDES_USED" \
    -- "$SRC/" "$CONTENT/" 2>"$RSYNC_ERRLOG" || rc=$?

STATUS=ok
if ((rc == 0)); then
    log "rsync finished cleanly"
elif ((rc == 23 || rc == 24)); then
    # 23: some files/attrs could not be transferred (e.g. a metadata bit this
    #     destination can't hold). 24: a source file vanished mid-read -
    #     expected on a live tree, tar's "file changed as we read it" case.
    n=$(grep -c . -- "$RSYNC_ERRLOG" || true)
    warn "rsync exit $rc: ${n:-0} message(s) - see $(basename -- "$RSYNC_ERRLOG") in this run's scratch dir, summarized below"
    tail -n 10 -- "$RSYNC_ERRLOG" | sed 's/^/    | /' >&2 || true
    STATUS=ok_with_warnings
else
    err "rsync failed with exit status $rc"
    tail -n 20 -- "$RSYNC_ERRLOG" | sed 's/^/    | /' >&2 || true
    STATUS=failed
fi

# ------------------------------------------------------------- verify ----

if ((DO_VERIFY)) && [[ $STATUS != failed ]]; then
    log "verifying: dry-run diff between source and mirror"
    DIFF_OUT="$TMPDIR_RUN/verify.diff"
    rsync "${RSYNC_OPTS[@]}" --dry-run --exclude-from "$EXCLUDES_USED" \
        -- "$SRC/" "$CONTENT/" >"$DIFF_OUT" 2>&1 || true
    # itemize-changes lines start with 11 non-space marker characters; a
    # clean mirror produces none (ignoring rsync's own summary lines).
    remaining=$(grep -cE '^[<>ch.*][fdLDS]' -- "$DIFF_OUT" || true)
    if ((${remaining:-0} > 0)); then
        warn "verify: $remaining item(s) still differ after the sync - see details below"
        head -n 10 -- "$DIFF_OUT" | sed 's/^/    | /' >&2 || true
        [[ $STATUS == ok ]] && STATUS=ok_with_warnings || true
    else
        log "verify: mirror matches source (modulo excludes)"
    fi
fi

# ---------------------------------------------------------------- meta ---

: >"$META"
chmod 0600 -- "$META" 2>/dev/null || true
meta_set "$META" toolkit_version      "$TOOLKIT_VERSION"
meta_set "$META" started              "$(date -Is)"
meta_set "$META" host                 "$HOST"
meta_set "$META" source               "$SRC"
meta_set "$META" source_fstype        "$SRC_FS"
meta_set "$META" dest_root            "$DEST"
meta_set "$META" dest_fstype          "$DEST_FS"
meta_set "$META" user                 "$(id -un)"
meta_set "$META" uid                  "$(id -u)"
meta_set "$META" gid                  "$(id -g)"
meta_set "$META" selinux_mode         "$(selinux_mode)"
meta_set "$META" rsync_version        "$(rsync --version | head -n1)"
meta_set "$META" source_slug          "$SRC_SLUG"
meta_set "$META" exclude_profile      "$PROFILE"
meta_set "$META" excludes_file        "$EXCLUDES"
meta_set "$META" exclude_patterns_applied "$EXC_KEPT"
meta_set "$META" exclude_patterns_dropped "$EXC_DROPPED"
meta_set "$META" delete_mode          "$( ((DELETE)) && printf on || printf off )"
meta_set "$META" acl_xattr_mode       "$( ((PRESERVE_ACLX)) && printf on || printf off )"
meta_set "$META" finished             "$(date -Is)"
meta_set "$META" status               "$STATUS"

printf '\n'
log "mirror $STATUS: $CONTENT"

if [[ $STATUS == failed ]]; then
    exit "$EX_FAIL"
elif [[ $STATUS == ok_with_warnings || $WARN_COUNT -gt 0 ]]; then
    exit "$EX_WARN"
fi
exit "$EX_OK"
