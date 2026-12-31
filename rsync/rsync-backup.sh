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

[[ -f $EXCLUDES ]] || die_usage "not a regular file: $EXCLUDES"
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
DEST_REL_EXCLUDE=''
if [[ "$DEST/" == "$src_prefix"/* ]]; then
    if [[ $(stat -c %d -- "$SRC") == "$(stat -c %d -- "$DEST")" ]]; then
        die_usage "destination $DEST is inside the source $SRC on the same filesystem - the mirror would try to copy itself"
    fi
    # A separate mount is still a directory rsync descends into, so without
    # this the mirror copies itself and grows on every run. Exclude the
    # destination subtree from the transfer, the preview and the verify.
    DEST_REL_EXCLUDE=${DEST#"$src_prefix"/}
    case $DEST_REL_EXCLUDE in
        *'*'*|*'?'*|*'['*)
            die_usage "destination $DEST is inside the source $SRC and its path contains a glob character (* ? [), which cannot be excluded reliably - use a --dest outside $SRC" ;;
    esac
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

# source_slug() flattens '/' to '-', so distinct sources can collide on one
# mirror name: /srv/a-b and /srv/a/b both yield srv-a-b. Writing the second
# into the first's mirror would interleave two unrelated trees, and with
# --delete the newcomer would strip out everything belonging to the other.
# content/ must be a real directory, never a symlink.
#
# Two separate things break otherwise, and they compound. `[[ -d ]]` follows
# a symlink, so a link to a populated directory looks like a directory;
# `find` without -L does not descend through it, so that same directory
# reports as empty. The identity guard then sees "nothing here to protect"
# and lets an unrelated source adopt the mirror. rsync afterwards writes
# straight through the link, and with --delete strips whatever else lives
# in the real target. Refusing the link is simpler and safer than teaching
# every later check to resolve it.
assert_content_not_symlink() {
    if [[ -L $CONTENT ]]; then
        die_usage "$CONTENT is a symlink, not a real directory. rsync would write through it - and with --delete remove unrelated files - in whatever it points at. Replace it with a real directory, or back up to a different --dest."
    fi
    return 0
}

mirror_has_content() {
    local out
    [[ -d $CONTENT ]] || return 1
    # Discarding find's status here would turn "I could not look" into
    # "there is nothing there", which is the answer that lets an unrelated
    # backup adopt this mirror. An unreadable directory must stop the run,
    # not be assumed empty.
    if ! out=$(find "$CONTENT" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null); then
        die_usage "cannot determine whether $CONTENT already holds data (find failed - permissions?). Refusing to continue rather than assume it is empty."
    fi
    [[ -n $out ]]
}

assert_mirror_source_matches() {
    local prev=''
    [[ -r $META ]] && prev=$(meta_get "$META" source || printf '')
    if [[ -z $prev ]]; then
        # No identity to compare against. Harmless for a mirror that holds
        # nothing yet, but a populated one may belong to another source,
        # and adopting it would merge two trees - or erase one of them on
        # the next --delete run.
        if mirror_has_content; then
            die_usage "$MIRROR_ROOT already holds backed-up data but records no source, so there is no way to tell whether it belongs to $SRC. Move it aside, or back this source up to a different --dest."
        fi
        return 0
    fi
    if [[ $prev != "$SRC" ]]; then
        die_usage "$MIRROR_ROOT already holds a mirror of $prev, not $SRC - both map to the same mirror name '$SRC_SLUG'. Back this source up to a different --dest."
    fi
    return 0
}

# Called here so --dry-run reports the clash too, and again under the
# exclusive lock before the metadata is truncated - two colliding backups
# can both clear this point and only then serialise on the lock.
# The symlink check must come first: mirror_has_content() cannot see
# through a symlinked content/, so the identity guard below would read a
# populated mirror as empty.
assert_content_not_symlink
assert_mirror_source_matches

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
# Must stay in RSYNC_OPTS so every invocation gets it - transfer, dry-run
# preview and verify alike, or the verify reports the excluded tree as drift.
[[ -n $DEST_REL_EXCLUDE ]] && RSYNC_OPTS+=(--exclude="/$DEST_REL_EXCLUDE/") || true

printf '\n'
printf 'Source ............ %s (%s)\n' "$SRC" "$SRC_FS"
printf 'Mirror ............ %s (%s)\n' "$CONTENT" "$DEST_FS"
if ((log_pending_dest_note)); then
    printf 'Note .............. the destination sits under the source on a different\n'
    printf '                   filesystem; it is excluded from this backup so the\n'
    printf '                   mirror cannot copy itself (%s)\n' "/$DEST_REL_EXCLUDE/"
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
    # Capture the status instead of letting set -e abort here: a bare
    # invocation propagates rsync's own exit code, so a preview would leave
    # the script with 23 or 24 rather than one of the EX_* values the rest
    # of the toolkit promises, and automation keying on those would read a
    # transient warning as an unrecognised failure.
    dry_rc=0
    rsync "${RSYNC_OPTS[@]}" --dry-run --exclude-from "$TMPDIR_RUN/excludes.used" \
        -- "$SRC/" "$CONTENT/" || dry_rc=$?
    # Same split as the verify pass below: a dry run never attempts the
    # writes that make exit 23 benign, so only 24 (a source file vanished
    # mid-read, expected on a live tree) is tolerated - and even that means
    # the preview is incomplete rather than clean.
    if ((dry_rc == 24)); then
        warn "preview incomplete: a source file vanished while rsync was listing it (expected on a live tree)"
    elif ((dry_rc != 0)); then
        err "preview failed: rsync exited with status $dry_rc"
        exit "$EX_FAIL"
    fi
    if ((WARN_COUNT > 0)); then
        exit "$EX_WARN"
    fi
    exit "$EX_OK"
fi

confirm "Start mirror sync?" || die_usage "aborted by user"

mkdir -p -- "$CONTENT"
# Best-effort: on the exFAT/NTFS destinations this toolkit targets, chmod
# commonly cannot persist per-file permission bits at all, so this is not a
# real access control - see docs/known-limitations.md.
chmod 0700 -- "$MIRROR_ROOT" 2>/dev/null || true

# Before the status field below is touched, so a second backup cannot
# overwrite this one's progress marker mid-sync.
lock_mirror "$MIRROR_ROOT" exclusive

# Re-check now that nothing else can be writing: a colliding backup may
# have won the lock first and replaced the mirror since preflight, or
# swapped content/ for a symlink. mkdir -p above succeeds silently on an
# existing symlink-to-directory, so it does not rule that out.
assert_content_not_symlink
assert_mirror_source_matches

# Mark the mirror in progress before any data moves, and record the real
# start time. A run that is killed or dies mid-sync then leaves evidence
# instead of a mirror that looks complete to rsync-restore.sh. The block
# at the end of this script truncates and rewrites the file in full.
STARTED=$(date -Is)
# mktemp, not a predictable "$META.tmp": shell redirection follows a
# pre-existing symlink, so a planted link of that known name would have a
# backup - possibly running as root - truncate whatever it points at. The
# mirror directory is chmod 0700 only on a best-effort basis, and on the
# exFAT/NTFS destinations this toolkit targets those bits do not persist
# at all, so the directory cannot be assumed private. mktemp creates with
# O_EXCL and refuses to follow a link.
META_TMP=$(mktemp -- "$MIRROR_ROOT/.rsync.meta.XXXXXX") || die_usage "cannot create a temporary metadata file in $MIRROR_ROOT"
chmod 0600 -- "$META_TMP" 2>/dev/null || true
meta_set "$META_TMP" toolkit_version "$TOOLKIT_VERSION"
meta_set "$META_TMP" started         "$STARTED"
meta_set "$META_TMP" host            "$HOST"
meta_set "$META_TMP" source          "$SRC"
meta_set "$META_TMP" status          in_progress
# Rename, never truncate-in-place: an interruption partway through a
# direct rewrite would leave metadata with no source line, which the
# collision guard above reads as "unidentifiable" and then refuses - a
# torn write would otherwise lock this mirror out of future backups.
mv -f -- "$META_TMP" "$META"

TMPDIR_RUN=$(mktemp -d -- "${TMPDIR:-/tmp}/rsync-backup-sh.XXXXXXXX")
# shellcheck disable=SC2329  # invoked by the EXIT trap below
cleanup() { rm -rf -- "$TMPDIR_RUN"; }
trap cleanup EXIT

log_init "$MIRROR_ROOT/rsync.log"
log "rsync-backup.sh $TOOLKIT_VERSION starting"
log "source=$SRC mirror=$CONTENT"

# Built in a mktemp file and renamed into place, for the same reason as
# the metadata above: translate_excludes_rsync() writes with '>', which
# would follow a planted symlink named excludes.used and truncate its
# target. Callers that pass a path inside their own mktemp -d scratch
# directory are already safe; this is the one site writing a persistent
# file into a directory whose permissions cannot be relied on.
EXCLUDES_USED_TMP=$(mktemp -- "$MIRROR_ROOT/.excludes.used.XXXXXX") || die "cannot create a temporary exclude file in $MIRROR_ROOT"
translate_excludes_rsync "$SRC" "$EXCLUDES" "$EXCLUDES_USED_TMP"
log "exclude profile '$PROFILE' ($(basename -- "$EXCLUDES")): $EXC_KEPT pattern(s) applied, $EXC_DROPPED outside this source"

# The destination exclusion is generated from --dest, not from the profile,
# so translate_excludes_rsync() above knows nothing about it. It still has
# to land here: excludes.used is the record rsync-restore.sh replays to
# decide what a --delete restore must NOT remove, and this subtree is the
# backup disk itself. Leaving it out would let a restore delete the mirror.
# It is applied to this run through RSYNC_OPTS (which also covers the
# dry-run preview and the verify pass); the duplicate is harmless.
if [[ -n $DEST_REL_EXCLUDE ]]; then
    {
        printf '# added from --dest: the destination sits under the source\n'
        printf '/%s/\n' "$DEST_REL_EXCLUDE"
    } >>"$EXCLUDES_USED_TMP"
    log "excludes.used also records the destination subtree /$DEST_REL_EXCLUDE/"
fi

# Complete file, then one atomic swap. rename() replaces a symlink sitting
# at the destination rather than writing through it.
mv -f -- "$EXCLUDES_USED_TMP" "$EXCLUDES_USED"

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
    verify_rc=0
    rsync "${RSYNC_OPTS[@]}" --dry-run --exclude-from "$EXCLUDES_USED" \
        -- "$SRC/" "$CONTENT/" >"$DIFF_OUT" 2>&1 || verify_rc=$?
    # A dry run never attempts the writes that make exit 23 benign when
    # metadata cannot be set, so only 24 (a source file vanished mid-read)
    # is tolerated - and that still means the comparison was incomplete,
    # not that the vanished file was confirmed to match.
    verify_incomplete=0
    if ((verify_rc == 24)); then
        verify_incomplete=1
        verify_rc=0
    fi
    if ((verify_rc != 0)); then
        err "verify: rsync could not complete the comparison (exit $verify_rc) - see details below"
        tail -n 20 -- "$DIFF_OUT" | sed 's/^/    | /' >&2 || true
        STATUS=failed
    else
        # itemize-changes lines start with 11 non-space marker characters; a
        # clean mirror produces none (ignoring rsync's own summary lines).
        remaining=$(grep -cE '^[<>ch.*][fdLDS]' -- "$DIFF_OUT" || true)
        if ((${remaining:-0} > 0)); then
            warn "verify: $remaining item(s) still differ after the sync - see details below"
            head -n 10 -- "$DIFF_OUT" | sed 's/^/    | /' >&2 || true
            [[ $STATUS == ok ]] && STATUS=ok_with_warnings || true
        elif ((verify_incomplete)); then
            warn "verify: comparison incomplete - a source file vanished during the check (expected on a live tree); everything else that could be compared matches"
            [[ $STATUS == ok ]] && STATUS=ok_with_warnings || true
        else
            log "verify: mirror matches source (modulo excludes)"
        fi
    fi
fi

# ---------------------------------------------------------------- meta ---

# A fresh temporary file: the one used for the in-progress marker was
# renamed away, and reusing a name here would reintroduce predictability.
META_TMP=$(mktemp -- "$MIRROR_ROOT/.rsync.meta.XXXXXX") || die "cannot create a temporary metadata file in $MIRROR_ROOT"
chmod 0600 -- "$META_TMP" 2>/dev/null || true
meta_set "$META_TMP" toolkit_version      "$TOOLKIT_VERSION"
meta_set "$META_TMP" started              "$STARTED"
meta_set "$META_TMP" host                 "$HOST"
meta_set "$META_TMP" source               "$SRC"
meta_set "$META_TMP" source_fstype        "$SRC_FS"
meta_set "$META_TMP" dest_root            "$DEST"
meta_set "$META_TMP" dest_fstype          "$DEST_FS"
meta_set "$META_TMP" user                 "$(id -un)"
meta_set "$META_TMP" uid                  "$(id -u)"
meta_set "$META_TMP" gid                  "$(id -g)"
meta_set "$META_TMP" selinux_mode         "$(selinux_mode)"
meta_set "$META_TMP" rsync_version        "$(rsync --version | head -n1)"
meta_set "$META_TMP" source_slug          "$SRC_SLUG"
meta_set "$META_TMP" exclude_profile      "$PROFILE"
meta_set "$META_TMP" excludes_file        "$EXCLUDES"
meta_set "$META_TMP" exclude_patterns_applied "$EXC_KEPT"
meta_set "$META_TMP" exclude_patterns_dropped "$EXC_DROPPED"
meta_set "$META_TMP" delete_mode          "$( ((DELETE)) && printf on || printf off )"
meta_set "$META_TMP" acl_xattr_mode       "$( ((PRESERVE_ACLX)) && printf on || printf off )"
meta_set "$META_TMP" finished             "$(date -Is)"
meta_set "$META_TMP" status               "$STATUS"
# Atomic swap, same reasoning as the in-progress write above.
mv -f -- "$META_TMP" "$META"

printf '\n'
log "mirror $STATUS: $CONTENT"

if [[ $STATUS == failed ]]; then
    exit "$EX_FAIL"
elif [[ $STATUS == ok_with_warnings || $WARN_COUNT -gt 0 ]]; then
    exit "$EX_WARN"
fi
exit "$EX_OK"
