#!/usr/bin/env bash
#
# backup.sh - full, metadata-preserving backup of a directory tree into
#             zstd-compressed pax tar archives on a Windows-compatible
#             (exFAT/NTFS) external disk.
#
# One archive per top-level entry of the source, so a later selective restore
# only has to read the one archive it needs. Ownership, modes, ACLs, SELinux
# contexts and capabilities travel inside the archives, which is the only way
# to preserve them on a filesystem that cannot store them itself.
#
# Read-only with respect to the source: nothing here ever writes to it.

set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

SRC=''
DEST=''
EXCLUDES=''
PROFILE=''
LABEL=''
LEVEL=3
RESUME=0
DO_VERIFY=1
DO_ESTIMATE=0
FORCE=0
log_pending_dest_note=0

usage() {
    cat <<'EOF'
Usage: backup.sh --source <dir> --dest <mounted-disk-path> [options]

Backs up ANY directory tree - a home, /etc, /srv, a data volume - preserving
ownership, modes, ACLs and SELinux contexts inside the archives.

Required:
  --source DIR         directory to back up (e.g. /home/$USER, /etc, /srv/data)
  --dest DIR           writable path on the mounted backup disk

Options:
  --profile NAME       exclude profile: home | system | minimal.
                       Default: home when --source is a user's home
                       directory, system otherwise.
  --excludes FILE      use this exclude file instead of a profile
  --name LABEL         label appended to the timestamped backup directory
  --compress-level N   zstd level 1-19 (default: 3)
  --resume             continue the most recent backup for this host instead
                       of starting a new one; parts already present are kept
  --estimate           pre-compute the source's apparent size with du (slow
                       on a large tree; otherwise only free space is shown)
  --no-verify          do not run verify.sh --quick afterwards
  --force              allow --source / (root filesystem only; see below)
  --yes                assume yes to all confirmations
  -h, --help           this help

Produces
  <dest>/fedora-backup/<host>/<source-slug>/<YYYYmmdd-HHMMSS>[_LABEL]/
containing parts/*.tar.zst, parts.index, manifest.tsv, backup.meta and
backup.log. The source slug is derived from the source path (/home/$USER ->
home-$USER, /etc -> etc), so several different sources can share one disk
without colliding and each keeps its own history.
EOF
}

# ------------------------------------------------------------ arguments ---

while (($#)); do
    case $1 in
        --source)         SRC=${2-};        shift 2 ;;
        --dest)           DEST=${2-};       shift 2 ;;
        --excludes)       EXCLUDES=${2-}; need_value --excludes "$EXCLUDES";             shift 2 ;;
        --profile)        PROFILE=${2-};  need_value --profile "$PROFILE";               shift 2 ;;
        --name)           LABEL=${2-};    need_value --name "$LABEL";                    shift 2 ;;
        --compress-level) LEVEL=${2-};    need_value --compress-level "$LEVEL";          shift 2 ;;
        --resume)         RESUME=1;         shift ;;
        --estimate)       DO_ESTIMATE=1;    shift ;;
        --no-verify)      DO_VERIFY=0;      shift ;;
        --force)          FORCE=1;          shift ;;
        --yes|-y)         ASSUME_YES=1;     shift ;;
        -h|--help)        usage; exit "$EX_OK" ;;
        *)                usage >&2; die_usage "unknown argument: $1" ;;
    esac
done

[[ -n $SRC  ]] || { usage >&2; die_usage "--source is required"; }
[[ -n $DEST ]] || { usage >&2; die_usage "--dest is required"; }

need_cmd tar zstd find awk sort sha256sum findmnt df date uname

if ! [[ $LEVEL =~ ^[0-9]+$ ]] || ((LEVEL < 1 || LEVEL > 19)); then
    die_usage "--compress-level must be an integer 1-19, got: $LEVEL"
fi

# ------------------------------------------------------------- preflight --

[[ -d $SRC ]] || die_usage "source is not a directory: $SRC"
[[ -r $SRC && -x $SRC ]] || die_usage "source is not readable: $SRC"
SRC=$(cd -- "$SRC" && pwd -P)

if [[ $SRC == '/' ]] && ((FORCE == 0)); then
    die_usage "refusing to back up / without --force. With --one-file-system this captures the ROOT FILESYSTEM ONLY - separate mounts such as /home and /boot are not included, and the result is not a bootable system image. Back up those mounts as their own sources, or pass --force if that is what you want."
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
    EXCLUDES="$SCRIPT_DIR/profiles/excludes-$PROFILE.conf"
else
    PROFILE='custom'
    PROFILE_AUTO=''
fi

[[ -r $EXCLUDES ]] || die_usage "exclude file not readable: $EXCLUDES"

[[ -d $DEST ]] || die_usage "destination is not a directory: $DEST"
[[ -w $DEST ]] || die_usage "destination is not writable: $DEST"
DEST=$(cd -- "$DEST" && pwd -P)

# The destination must not be somewhere the backup would read back. Nesting
# is only a problem when both are on the SAME filesystem: --one-file-system
# means tar never descends into a separate mount, which is the normal case
# for an external disk sitting under /run/media.
src_prefix=$SRC
dest_prefix=$DEST
if [[ $src_prefix  == '/' ]]; then src_prefix='';  fi
if [[ $dest_prefix == '/' ]]; then dest_prefix=''; fi

if [[ "$SRC/" == "$dest_prefix"/* ]]; then
    die_usage "the source $SRC is inside the destination $DEST"
fi
if [[ "$DEST/" == "$src_prefix"/* ]]; then
    if [[ $(stat -c %d -- "$SRC") == "$(stat -c %d -- "$DEST")" ]]; then
        die_usage "destination $DEST is inside the source $SRC on the same filesystem - the backup would try to archive itself"
    fi
    log_pending_dest_note=1
fi

DEST_FS=$(fstype_of "$DEST")
SRC_FS=$(fstype_of "$SRC")

if [[ $DEST_FS == 'vfat' || $DEST_FS == 'msdos' ]]; then
    die_usage "destination filesystem is $DEST_FS, whose 4 GiB maximum file size cannot hold these archives. Use exFAT or NTFS."
fi

STAMP=$(date '+%Y%m%d-%H%M%S')
# `uname -n` is coreutils and always present; the `hostname` command lives in
# its own package that minimal installs and containers often omit. Strip any
# domain part so the directory name stays short.
HOST=$(uname -n)
HOST=${HOST%%.*}
DIRNAME=$STAMP
if [[ -n $LABEL ]]; then DIRNAME="${STAMP}_$(sanitize_name "$LABEL")"; fi

SRC_SLUG=$(source_slug "$SRC")
# The source slug keeps backups of different trees apart on one disk, gives
# each source its own history, and makes --resume unambiguous.
BACKUP_ROOT="$DEST/fedora-backup/$(sanitize_name "$HOST")/$SRC_SLUG"
BACKUP_DIR="$BACKUP_ROOT/$DIRNAME"

# --resume continues the most recent existing backup directory for this host
# AND THIS SOURCE rather than opening a new timestamped one - otherwise it
# could only ever match a run restarted within the same second, which is
# useless. Scoping to the source matters once a disk holds several of them:
# resuming an /etc backup must not latch onto yesterday's /home directory.
# With --name, only directories carrying that label are considered.
RESUMED_FROM=''
if ((RESUME)) && [[ -d $BACKUP_ROOT ]]; then
    if [[ -n $LABEL ]]; then
        prev_pat="*_$(sanitize_name "$LABEL")"
    else
        prev_pat='*'
    fi
    prev=$(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name "$prev_pat" -printf '%f\n' \
           | sort | tail -n1)
    if [[ -n $prev ]]; then
        DIRNAME=$prev
        BACKUP_DIR="$BACKUP_ROOT/$DIRNAME"
        RESUMED_FROM=$DIRNAME
    fi
fi

META="$BACKUP_DIR/backup.meta"
INDEX="$BACKUP_DIR/parts.index"
MANIFEST="$BACKUP_DIR/manifest.tsv"

if [[ -e $BACKUP_DIR && $RESUME -eq 0 ]]; then
    die_usage "backup directory already exists: $BACKUP_DIR (pass --resume to continue it)"
fi

printf '\n'
printf 'Source ............ %s (%s)\n' "$SRC" "$SRC_FS"
printf 'Destination ....... %s (%s)\n' "$BACKUP_DIR" "$DEST_FS"
if [[ -n $RESUMED_FROM ]]; then
    printf 'Resuming .......... existing backup %s\n' "$RESUMED_FROM"
elif ((RESUME)); then
    printf 'Resuming .......... no previous backup found, starting a new one\n'
fi
if ((log_pending_dest_note)); then
    printf 'Note .............. the destination sits under the source but on a\n'
    printf '                   different filesystem; --one-file-system keeps the\n'
    printf '                   backup from reading its own output\n'
fi
printf 'Exclude profile ... %s%s -> %s\n' "$PROFILE" "$PROFILE_AUTO" "$(basename -- "$EXCLUDES")"
printf 'Compression ....... zstd -%s -T0\n' "$LEVEL"
printf 'SELinux ........... %s\n' "$(selinux_mode)"
df -h -- "$DEST" | sed 's/^/  /'

# ------------------------------------------------- readability check -----
# A system tree such as /etc or another user's home is only fully readable by
# root. Catch that here rather than halfway through, where it would surface
# as a failed part. Bounded in depth so it stays cheap on a huge source.

UNREADABLE=0
if [[ $(id -u) -ne 0 ]]; then
    mapfile -t unreadable_sample < <(
        find "$SRC" -xdev -maxdepth 4 \( ! -readable -o \( -type d ! -executable \) \) \
             -printf '%p\n' 2>/dev/null | head -n 5
    )
    UNREADABLE=${#unreadable_sample[@]}
    if ((UNREADABLE > 0)); then
        printf '\n'
        printf '!! Not running as root, and some entries under the source cannot be\n'
        printf '!! read by %s. They would be MISSING from the backup. Examples:\n' "$(id -un)"
        printf '!!   %s\n' "${unreadable_sample[@]}"
        printf '!! (checked to depth 4 only; there may be more deeper down)\n'
        printf '!! Re-run with sudo to capture the whole tree.\n'
    fi
fi
if ((DO_ESTIMATE)); then
    printf 'Measuring source size (this walks the whole tree)...\n'
    printf 'Source apparent size (no excludes applied, upper bound): %s\n' \
        "$(human_bytes "$(du -sb --one-file-system -- "$SRC" | awk '{print $1}')")"
fi
printf '\n'
printf '!! The archives are NOT encrypted. Everything in the source, including\n'
printf '!! SSH/GPG keys, API tokens and stored credentials, lands on this disk\n'
printf '!! in readable form. Keep the disk physically secure.\n\n'

if ((UNREADABLE > 0)); then
    confirm "Start backup anyway, knowing it will be incomplete?" \
        || die_usage "aborted by user - re-run with sudo"
else
    confirm "Start backup?" || die_usage "aborted by user"
fi

mkdir -p -- "$BACKUP_DIR/parts" "$BACKUP_DIR/logs"
chmod 0700 -- "$BACKUP_DIR" 2>/dev/null || true
log_init "$BACKUP_DIR/backup.log"

TMPDIR_RUN=$(mktemp -d -- "${TMPDIR:-/tmp}/backup-sh.XXXXXXXX")
# shellcheck disable=SC2329  # invoked by the EXIT trap below
cleanup() { rm -rf -- "$TMPDIR_RUN"; }
trap cleanup EXIT

log "backup.sh $TOOLKIT_VERSION starting"
log "source=$SRC dest=$BACKUP_DIR"

: >"$META"
chmod 0600 -- "$META" 2>/dev/null || true
meta_set "$META" toolkit_version "$TOOLKIT_VERSION"
meta_set "$META" started         "$(date -Is)"
meta_set "$META" host            "$HOST"
meta_set "$META" source          "$SRC"
meta_set "$META" source_fstype   "$SRC_FS"
meta_set "$META" dest_root       "$DEST"
meta_set "$META" dest_fstype     "$DEST_FS"
meta_set "$META" user            "$(id -un)"
meta_set "$META" uid             "$(id -u)"
meta_set "$META" gid             "$(id -g)"
meta_set "$META" selinux_mode    "$(selinux_mode)"
meta_set "$META" tar_version     "$(tar --version | head -n1)"
meta_set "$META" zstd_version    "$(zstd --version 2>&1 | head -n1)"
meta_set "$META" compress_level  "$LEVEL"
meta_set "$META" source_slug     "$SRC_SLUG"
meta_set "$META" exclude_profile "$PROFILE"
meta_set "$META" excludes_file   "$EXCLUDES"

# Rewrite the profile's absolute patterns relative to this source root. The
# result is both what tar is given and the audit record stored in the backup.
EXCLUDES_USED="$BACKUP_DIR/excludes.used"
translate_excludes "$SRC" "$EXCLUDES" "$EXCLUDES_USED"
meta_set "$META" exclude_patterns_applied "$EXC_KEPT"
meta_set "$META" exclude_patterns_dropped "$EXC_DROPPED"
log "exclude profile '$PROFILE' ($(basename -- "$EXCLUDES")): $EXC_KEPT pattern(s) applied, $EXC_DROPPED outside this source"

# -------------------------------------------------- enumerate top levels --

mapfile -d '' -t ENTRIES < <(find "$SRC" -mindepth 1 -maxdepth 1 -printf '%P\0' | sort -z)
((${#ENTRIES[@]} > 0)) || die "source is empty: $SRC"

ROOT_FILES=()
DIR_ENTRIES=()
for e in "${ENTRIES[@]}"; do
    if [[ -d $SRC/$e && ! -L $SRC/$e ]]; then
        DIR_ENTRIES+=("$e")
    else
        ROOT_FILES+=("$e")
    fi
done

log "top-level entries: ${#DIR_ENTRIES[@]} directories, ${#ROOT_FILES[@]} loose files/symlinks"

# Build the ordered part list: part 000 collects the loose root entries,
# then one part per top-level directory.
PART_ID=()
PART_ENTRY=()
PART_ARCHIVE=()
PART_LISTFILE=()

add_part() {
    local id=$1 entry=$2 listfile=$3
    PART_ID+=("$id")
    PART_ENTRY+=("$entry")
    PART_ARCHIVE+=("${id}--$(sanitize_name "$entry").tar.zst")
    PART_LISTFILE+=("$listfile")
}

n=0
if ((${#ROOT_FILES[@]} > 0)); then
    lf="$TMPDIR_RUN/list.000"
    printf '%s\0' "${ROOT_FILES[@]}" >"$lf"
    add_part "$(printf '%03d' "$n")" 'ROOTFILES' "$lf"
    n=$((n + 1))
fi
for e in "${DIR_ENTRIES[@]}"; do
    lf="$TMPDIR_RUN/list.$(printf '%03d' "$n")"
    printf '%s\0' "$e" >"$lf"
    add_part "$(printf '%03d' "$n")" "$e" "$lf"
    n=$((n + 1))
done

# ------------------------------------------------------- create archives --

BENIGN_RE='(file changed as we read it|File removed before we read it|socket ignored|Cannot savedir|file is unchanged|Total bytes written)'

OK_IDX=()
FAILED=0
SKIPPED=0

for i in "${!PART_ID[@]}"; do
    id=${PART_ID[$i]}
    entry=${PART_ENTRY[$i]}
    archive="$BACKUP_DIR/parts/${PART_ARCHIVE[$i]}"
    errlog="$BACKUP_DIR/logs/${PART_ID[$i]}.stderr"

    if ((RESUME)) && [[ -f $archive ]]; then
        listing="$TMPDIR_RUN/listing.$id"
        if ! part_listing_tsv "$archive" "$id" >"$listing" 2>/dev/null; then
            err "part $id [$entry]: cannot re-list archive during resume - is it corrupt?"
            FAILED=$((FAILED + 1))
            continue
        fi
        log "part $id [$entry]: already present, skipped (--resume)"
        OK_IDX+=("$i")
        SKIPPED=$((SKIPPED + 1))
        continue
    fi

    log "part $id [$entry]: creating $(basename -- "$archive")"
    start=$SECONDS
    rc=0
    tar --create \
        --file "$archive.partial" \
        --directory "$SRC" \
        "${TAR_META_OPTS[@]}" \
        --sparse \
        --one-file-system \
        --anchored --wildcards \
        --exclude-from "$EXCLUDES_USED" \
        --null --files-from "${PART_LISTFILE[$i]}" \
        --totals \
        --use-compress-program "zstd -T0 -$LEVEL" \
        2>"$errlog" || rc=$?

    elapsed=$((SECONDS - start))

    if ((rc == 0)); then
        : # clean
    elif ((rc == 1)); then
        # tar exit 1 means "some files differed / changed while being read".
        # Expected when archiving a live tree; the affected paths are in the
        # per-part stderr log.
        changed=$(grep -cE "$BENIGN_RE" -- "$errlog" || true)
        other=$(grep -vE "$BENIGN_RE" -- "$errlog" 2>/dev/null | grep -c . || true)
        warn "part $id [$entry]: tar reported ${changed:-0} file(s) changing during read; see logs/${id}.stderr"
        if ((${other:-0} > 0)); then
            warn "part $id [$entry]: $other additional tar message(s) - review logs/${id}.stderr"
        fi
    else
        err "part $id [$entry]: tar failed with exit status $rc - see logs/${id}.stderr"
        tail -n 10 -- "$errlog" | sed 's/^/    | /' >&2
        FAILED=$((FAILED + 1))
        log "part $id [$entry]: leaving incomplete $(basename -- "$archive").partial in place for inspection"
        continue
    fi

    mv -- "$archive.partial" "$archive"
    chmod 0600 -- "$archive" 2>/dev/null || true

    # List the finished archive now, while it is still in page cache. This
    # doubles as proof that what was just written is readable, and the
    # concatenated listings become manifest.tsv - which is therefore an exact
    # record of what was stored, with no need to reimplement tar's exclude
    # matching.
    listing="$TMPDIR_RUN/listing.$id"
    part_listing_tsv "$archive" "$id" >"$listing"
    objects=$(wc -l <"$listing")

    if ((objects == 0)); then
        # Every member of this top-level entry matched an exclude pattern.
        rm -f -- "$archive"
        log "part $id [$entry]: fully excluded, no archive written"
        continue
    fi

    size=$(stat -c %s -- "$archive")
    log "part $id [$entry]: done in ${elapsed}s, $objects object(s), $(human_bytes "$size")"
    OK_IDX+=("$i")
done

((${#OK_IDX[@]} > 0)) || die "no archive parts were created successfully"

# ---------------------------------------------------------- parts.index --

: >"$INDEX"
printf '# part_id\tarchive\tentry_name\n' >>"$INDEX"
for i in "${OK_IDX[@]}"; do
    printf '%s\t%s\t%s\n' "${PART_ID[$i]}" "${PART_ARCHIVE[$i]}" "$(enc_field "${PART_ENTRY[$i]}")" >>"$INDEX"
done
log "wrote parts.index with ${#OK_IDX[@]} part(s)"

# ----------------------------------------------------------- manifest ----

log "assembling manifest.tsv"
{
    printf '# part_id\ttype\tmode\towner\tgroup\tsize\tmtime\tpath\tlink_target\n'
    for i in "${OK_IDX[@]}"; do
        cat -- "$TMPDIR_RUN/listing.${PART_ID[$i]}"
    done
} >"$MANIFEST"
chmod 0600 -- "$MANIFEST" 2>/dev/null || true

OBJECTS=$(grep -vc '^#' -- "$MANIFEST" || true)
TOTAL_BYTES=$(find "$BACKUP_DIR/parts" -name '*.tar.zst' -printf '%s\n' | awk '{s+=$1} END {print s+0}')
log "manifest.tsv: $OBJECTS object(s); archives total $(human_bytes "$TOTAL_BYTES")"

meta_set "$META" part_count   "${#OK_IDX[@]}"
meta_set "$META" part_failed  "$FAILED"
meta_set "$META" part_skipped "$SKIPPED"
meta_set "$META" object_count "$OBJECTS"
meta_set "$META" total_bytes  "$TOTAL_BYTES"
meta_set "$META" finished     "$(date -Is)"

# ------------------------------------------------------------- verify ----

VERIFY_RC=0
if ((DO_VERIFY)); then
    log "running verify.sh --quick"
    sync
    "$SCRIPT_DIR/verify.sh" --backup "$BACKUP_DIR" --quick --yes || VERIFY_RC=$?
fi

# ------------------------------------------------------------- summary ---

STATUS=ok
if ((WARN_COUNT > 0)); then STATUS=ok_with_warnings; fi
if ((FAILED > 0 || VERIFY_RC >= 2)); then STATUS=failed; fi
meta_set "$META" status "$STATUS"

printf '\n'
log "backup $STATUS: ${#OK_IDX[@]} part(s), $OBJECTS object(s), $(human_bytes "$TOTAL_BYTES"), $WARN_COUNT warning(s), $FAILED failed part(s)"
log "backup directory: $BACKUP_DIR"

if [[ $STATUS == failed ]]; then
    exit "$EX_FAIL"
elif ((WARN_COUNT > 0 || VERIFY_RC == 1)); then
    exit "$EX_WARN"
fi
exit "$EX_OK"
