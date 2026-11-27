#!/usr/bin/env bash
#
# restore.sh - restore a whole backup set, or selected paths from it, onto a
#              Fedora system without changing permissions, ownership, ACLs or
#              SELinux contexts.
#
# Run as root for a faithful restore: only root can set file ownership and
# SELinux contexts. Ownership is remapped BY NAME (the archive stores
# "USER/USER"), so the restored files belong to whatever uid that user has
# on this machine. Use --numeric-owner to force the original numeric ids
# instead, or --map-owner to restore under a different account name.

set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

BACKUP_DIR=''
TARGET=''
ONLY=()
DO_LIST=0
DRY_RUN=0
FORCE=0
NUMERIC=0
MAP_OWNER=''
MAP_GROUP=''
WITH_SELINUX=1
DO_RESTORECON=0

usage() {
    cat <<'EOF'
Usage: restore.sh --backup <backup-dir> --target <dir> [options]
       restore.sh --backup <backup-dir> --list

Required:
  --backup DIR          a backup directory created by backup.sh
  --target DIR          where to restore (created if missing).
                        Never defaults to the original source path.

Selection:
  --only RELPATH        restore only this path (repeatable). Relative to the
                        backup source, e.g. --only projects/myrepo
                        Without --only the whole set is restored.

Ownership:
  (default)             map by NAME: "USER" becomes this machine's USER
  --map-owner OLD:NEW   after extracting, chown files owned by OLD to NEW.
                        OLD may be a name or a numeric uid.
  --map-group OLD:NEW   likewise for the group (not implied by --map-owner)
  --numeric-owner       keep the original numeric uid/gid instead

SELinux:
  (default)             replay the contexts stored in the archive
  --no-selinux          do not restore SELinux contexts
  --restorecon          after extracting, run restorecon -R on restored paths
                        (use when restoring to a path other than the original)

Other:
  --list                show the backup's parts and summary, then exit
  --dry-run             list what would be extracted; write nothing
  --force               allow a full restore into a non-empty target, and
                        allow running as a non-root user
  --yes                 assume yes to confirmations
  -h, --help            this help
EOF
}

while (($#)); do
    case $1 in
        --backup)        BACKUP_DIR=${2-};    shift 2 ;;
        --target)        TARGET=${2-};        shift 2 ;;
        --only)          ONLY+=("${2-}");     shift 2 ;;
        --map-owner)     MAP_OWNER=${2-};     shift 2 ;;
        --map-group)     MAP_GROUP=${2-};     shift 2 ;;
        --numeric-owner) NUMERIC=1;           shift ;;
        --no-selinux)    WITH_SELINUX=0;      shift ;;
        --restorecon)    DO_RESTORECON=1;     shift ;;
        --list)          DO_LIST=1;           shift ;;
        --dry-run)       DRY_RUN=1;           shift ;;
        --force)         FORCE=1;             shift ;;
        --yes|-y)        ASSUME_YES=1;        shift ;;
        -h|--help)       usage; exit "$EX_OK" ;;
        *)               usage >&2; die_usage "unknown argument: $1" ;;
    esac
done

[[ -n $BACKUP_DIR ]] || { usage >&2; die_usage "--backup is required"; }
need_cmd tar zstd awk

require_backup_dir "$BACKUP_DIR"
BACKUP_DIR=$(cd -- "$BACKUP_DIR" && pwd -P)
MANIFEST="$BACKUP_DIR/manifest.tsv"
read_parts_index "$BACKUP_DIR/parts.index"

ORIG_SOURCE=$(meta_get "$BACKUP_DIR/backup.meta" source || printf 'unknown')
ORIG_USER=$(meta_get "$BACKUP_DIR/backup.meta" user     || printf 'unknown')
ORIG_HOST=$(meta_get "$BACKUP_DIR/backup.meta" host     || printf 'unknown')

# ----------------------------------------------------------------- list ---

if ((DO_LIST)); then
    printf 'Backup .......... %s\n' "$BACKUP_DIR"
    printf 'Taken on ........ %s (%s)\n' "$ORIG_HOST" "$(meta_get "$BACKUP_DIR/backup.meta" started || echo '?')"
    printf 'Original source . %s (user %s)\n' "$ORIG_SOURCE" "$ORIG_USER"
    printf 'Status .......... %s\n' "$(meta_get "$BACKUP_DIR/backup.meta" status || echo '?')"
    printf 'Objects ......... %s\n\n' "$(meta_get "$BACKUP_DIR/backup.meta" object_count || echo '?')"
    printf '%-6s %-44s %s\n' 'PART' 'ARCHIVE' 'TOP-LEVEL ENTRY'
    for i in "${!PART_IDS[@]}"; do
        printf '%-6s %-44s %s\n' "${PART_IDS[$i]}" "${PART_FILES[$i]}" "${PART_ENTRIES[$i]}"
    done
    printf '\nFull file list: %s\n' "$MANIFEST"
    exit "$EX_OK"
fi

[[ -n $TARGET ]] || { usage >&2; die_usage "--target is required (use --list to inspect a backup)"; }

# ------------------------------------------------------------ selection ---

declare -A PART_FOR_ENTRY=()
for i in "${!PART_IDS[@]}"; do
    PART_FOR_ENTRY["${PART_ENTRIES[$i]}"]=$i
done

# Index of selected parts -> newline separated member names ('' = whole part).
declare -A SELECTED=()
ONLY_NORM=()

if ((${#ONLY[@]} > 0)); then
    [[ -r $MANIFEST ]] || die "manifest.tsv is required for --only but is not readable"
    for p in "${ONLY[@]}"; do
        p=${p#./}
        p=${p%/}
        validate_relpath "$p" || die_usage "invalid --only path"

        top=$(top_component "$p")
        idx=''
        if [[ -n ${PART_FOR_ENTRY[$top]+set} ]]; then
            idx=${PART_FOR_ENTRY[$top]}
        elif [[ -n ${PART_FOR_ENTRY[ROOTFILES]+set} ]] && [[ $top == "$p" ]]; then
            # A loose file sitting directly in the source root.
            idx=${PART_FOR_ENTRY[ROOTFILES]}
        else
            die_usage "no archive in this backup contains '$top' (see --list)"
        fi

        enc=$(enc_field "$p")
        if ! awk -F'\t' -v want="$enc" '
                $8 == want || $8 == want "/" || index($8, want "/") == 1 { found = 1; exit }
                END { exit found ? 0 : 1 }' "$MANIFEST"; then
            die_usage "path not present in this backup: $p"
        fi

        SELECTED[$idx]="${SELECTED[$idx]-}$p"$'\n'
        ONLY_NORM+=("$p")
    done
else
    for i in "${!PART_IDS[@]}"; do
        SELECTED[$i]=''
    done
fi

# ----------------------------------------------------------- privileges ---
# Checked before the target is touched, so a rejected run creates nothing.

AS_ROOT=0
[[ $(id -u) -eq 0 ]] && AS_ROOT=1 || true

if ((AS_ROOT == 0 && DRY_RUN == 0)); then
    if ((FORCE == 0)); then
        die_usage "not running as root: ownership and SELinux contexts cannot be restored. Re-run with sudo, or pass --force to accept a degraded restore."
    fi
    warn "running unprivileged: all restored files will belong to $(id -un) and SELinux contexts will not be set"
fi

# -------------------------------------------------------------- target ----

if [[ -e $TARGET && ! -d $TARGET ]]; then
    die_usage "target exists and is not a directory: $TARGET"
fi
if ((DRY_RUN)); then
    # A dry run must not create anything, not even the target directory.
    TARGET=$(realpath -m -- "$TARGET")
else
    mkdir -p -- "$TARGET"
    TARGET=$(cd -- "$TARGET" && pwd -P)
fi
[[ $TARGET != '/' ]] || die_usage "refusing to restore into / - name a real directory"

case "$BACKUP_DIR/" in
    "$TARGET"/*) die_usage "the backup directory is inside the restore target" ;;
esac

target_is_empty() { [[ -z $(find "$1" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]]; }

if ((${#ONLY[@]} == 0)) && ! target_is_empty "$TARGET" && ((FORCE == 0)); then
    die_usage "target is not empty: $TARGET (pass --force to restore the whole set into it anyway)"
fi

# ------------------------------------------------------------ tar flags ---

TMPDIR_RUN=$(mktemp -d -- "${TMPDIR:-/tmp}/restore-sh.XXXXXXXX")
# shellcheck disable=SC2329  # invoked by the EXIT trap below
cleanup() { rm -rf -- "$TMPDIR_RUN"; }
trap cleanup EXIT

META_OPTS=(--format=posix --acls --xattrs)
if ((WITH_SELINUX)); then
    META_OPTS+=(--xattrs-include='*' --selinux)
else
    META_OPTS+=(--xattrs-include='user.*' --xattrs-include='system.posix_acl_*')
fi

[[ -z $MAP_OWNER || $MAP_OWNER == *:* ]] || die_usage "--map-owner expects OLD:NEW, got: $MAP_OWNER"
[[ -z $MAP_GROUP || $MAP_GROUP == *:* ]] || die_usage "--map-group expects OLD:NEW, got: $MAP_GROUP"
if [[ -n $MAP_OWNER || -n $MAP_GROUP ]]; then
    ((NUMERIC == 0)) || die_usage "--numeric-owner cannot be combined with --map-owner/--map-group"
    need_cmd chown chgrp find xargs
fi

OWNER_OPTS=()
OWNER_DESC=''
if ((AS_ROOT)); then
    OWNER_OPTS+=(--same-owner)
    if ((NUMERIC)); then
        OWNER_OPTS+=(--numeric-owner)
        OWNER_DESC='original numeric uid/gid'
    else
        # tar resolves the names stored in the archive ("USER/USER")
        # against this machine's passwd/group databases, which is the
        # remap-to-the-local-user behaviour. GNU tar's --owner-map is a
        # create-time option and has no effect here, so restoring under a
        # DIFFERENT account name is done by an explicit chown pass after
        # extraction (see below).
        OWNER_DESC="by name, resolved on this host (e.g. $ORIG_USER -> local $ORIG_USER)"
        if [[ -n $MAP_OWNER ]]; then
            OWNER_DESC+=", then chown ${MAP_OWNER%%:*} -> ${MAP_OWNER#*:}"
        fi
        if [[ -n $MAP_GROUP ]]; then
            OWNER_DESC+=", then chgrp ${MAP_GROUP%%:*} -> ${MAP_GROUP#*:}"
        fi
    fi
else
    OWNER_OPTS+=(--no-same-owner)
    OWNER_DESC="forced to $(id -un) - not running as root"
    if [[ -n $MAP_OWNER || -n $MAP_GROUP ]]; then
        warn "--map-owner/--map-group need root and will be skipped"
    fi
fi

# ------------------------------------------------------------- summary ----

selected_count=${#SELECTED[@]}
member_total='all'
if ((${#ONLY[@]} > 0)); then
    member_total=${#ONLY[@]}
fi

printf '\n'
printf 'Backup .......... %s\n' "$BACKUP_DIR"
printf 'Original source . %s  (host %s, user %s)\n' "$ORIG_SOURCE" "$ORIG_HOST" "$ORIG_USER"
printf 'Restore target .. %s\n' "$TARGET"
printf 'Parts to read ... %s of %s\n' "$selected_count" "${#PART_IDS[@]}"
printf 'Paths ........... %s\n' "$member_total"
printf 'Ownership ....... %s\n' "$OWNER_DESC"
if ((WITH_SELINUX)); then
    printf 'SELinux ......... replay stored contexts%s\n' "$( ((DO_RESTORECON)) && printf ', then restorecon -R' || true)"
    if [[ $TARGET != "$ORIG_SOURCE" && DO_RESTORECON -eq 0 ]]; then
        printf '                  NOTE: target differs from the original path, so the\n'
        printf '                  stored contexts may not match this location'\''s policy.\n'
        printf '                  Consider --restorecon.\n'
    fi
else
    printf 'SELinux ......... not restored%s\n' "$( ((DO_RESTORECON)) && printf ' (restorecon -R will relabel)' || true)"
fi
((DRY_RUN)) && printf 'Mode ............ DRY RUN, nothing will be written\n' || true
printf '\n'

if ((DRY_RUN == 0)); then
    confirm "Proceed with restore?" || die_usage "aborted by user"
    # The log never goes inside the restored tree - that would add a file the
    # backup did not contain. Prefer the backup directory, fall back to /tmp.
    if [[ -w $BACKUP_DIR ]]; then
        log_init "$BACKUP_DIR/restore.log"
    else
        log_init "${TMPDIR:-/tmp}/restore-$(date '+%Y%m%d-%H%M%S').log"
    fi
    printf 'Log ............. %s\n\n' "$LOG_FILE"
fi

log "restore.sh $TOOLKIT_VERSION: $BACKUP_DIR -> $TARGET"

# ------------------------------------------------------------- extract ----

ACTION=(--extract)
((DRY_RUN)) && ACTION=(--list --verbose) || true

RESTORED_TOPS=()
rc_total=0

# Which parent directories of the --only paths do NOT yet exist? Recorded
# here, before extraction creates them implicitly; their archived metadata is
# applied after extraction (see "parent directory entries" below).
ANCESTORS=()
if ((${#ONLY_NORM[@]} > 0 && DRY_RUN == 0)); then
    declare -A ANC_SEEN=()
    for p in "${ONLY_NORM[@]}"; do
        acc=''
        IFS='/' read -r -a comps <<<"$p"
        for ((c = 0; c < ${#comps[@]} - 1; c++)); do
            acc="${acc:+$acc/}${comps[$c]}"
            if [[ -n ${ANC_SEEN[$acc]+x} ]]; then continue; fi
            ANC_SEEN[$acc]=1
            if [[ -e $TARGET/$acc ]]; then continue; fi
            ANCESTORS+=("$acc")
        done
    done
fi

mapfile -t SEL_IDX < <(printf '%s\n' "${!SELECTED[@]}" | sort -n)

for idx in "${SEL_IDX[@]}"; do
    id=${PART_IDS[$idx]}
    entry=${PART_ENTRIES[$idx]}
    abs="$BACKUP_DIR/parts/${PART_FILES[$idx]}"

    [[ -f $abs ]] || { err "archive missing: $abs"; rc_total=1; continue; }

    members=()
    if [[ -n ${SELECTED[$idx]} ]]; then
        while IFS= read -r m; do
            [[ -n $m ]] && members+=("$m") || true
        done <<<"${SELECTED[$idx]}"
    fi

    if ((${#members[@]} > 0)); then
        log "part $id [$entry]: extracting ${#members[@]} selected path(s)"
    else
        log "part $id [$entry]: extracting the whole part"
    fi

    tar_args=("${ACTION[@]}" --file "$abs")
    # --list needs no destination, and in a dry run the target may not exist.
    if ((DRY_RUN == 0)); then
        tar_args+=(--directory "$TARGET")
    fi
    tar_args+=(
        "${META_OPTS[@]}"
        "${OWNER_OPTS[@]}"
        --preserve-permissions
        --delay-directory-restore
        --overwrite
        --no-wildcards --anchored
        --use-compress-program 'zstd -T0'
    )
    if ((${#members[@]} > 0)); then
        tar_args+=(-- "${members[@]}")
    fi

    rc=0
    tar "${tar_args[@]}" || rc=$?

    if ((rc != 0)); then
        err "part $id [$entry]: tar exited with status $rc"
        rc_total=1
    else
        log "part $id [$entry]: done"
    fi

    if ((${#members[@]} > 0)); then
        RESTORED_TOPS+=("${members[@]}")
    else
        RESTORED_TOPS+=("$entry")
    fi
done

# --------------------------------------------- parent directory entries --
# When restoring only "projects/myrepo", tar creates "projects/" implicitly
# with default ownership and mode. Re-extract the real directory entry - and
# only that entry, by excluding everything beneath it - so the parent ends up
# with its archived mode, owner, mtime, ACL and SELinux context. This runs
# AFTER the main extraction, because writing children into a directory bumps
# its mtime. Parents that already existed in the target are left untouched.

if ((${#ANCESTORS[@]} > 0)); then
    # Deepest first, so restoring a parent's mtime is not undone by a
    # sibling-level write that happens afterwards.
    mapfile -t ANCESTORS < <(printf '%s\n' "${ANCESTORS[@]}" | awk '{print gsub(/\//,"/"), $0}' | sort -rn | cut -d' ' -f2-)
    for anc in "${ANCESTORS[@]}"; do
        top=$(top_component "$anc")
        idx=${PART_FOR_ENTRY[$top]-}
        if [[ -z $idx ]]; then continue; fi
        abs="$BACKUP_DIR/parts/${PART_FILES[$idx]}"
        if [[ ! -f $abs ]]; then continue; fi
        rc=0
        tar --extract \
            --file "$abs" \
            --directory "$TARGET" \
            "${META_OPTS[@]}" \
            "${OWNER_OPTS[@]}" \
            --preserve-permissions \
            --overwrite \
            --anchored --wildcards --exclude="$(glob_escape "$anc")/*" \
            --no-wildcards \
            --use-compress-program 'zstd -T0' \
            -- "$anc/" || rc=$?
        if ((rc == 0)); then
            log "parent directory $anc: metadata restored from the archive"
        else
            warn "parent directory $anc: could not restore its metadata (tar exit $rc)"
        fi
    done
fi

# ------------------------------------------------------ ownership remap ---
# Only reached when the user asked to restore under a different account name.
# Scoped to the paths this run actually restored, and matched on the OLD
# owner so nothing else in the target is touched. OLD may be a name or a
# numeric id, which covers the case where the old account does not exist here.

remap_paths() {
    local kind=$1 old=$2 new=$3 predicate=$4 tool=$5 t p n
    local -a roots=()

    # The ROOTFILES part lives at the target root, so walking it already
    # covers every other restored top-level entry. Collapse to a single walk
    # in that case - otherwise a whole-home restore would traverse the tree
    # once per top-level directory.
    for t in "${RESTORED_TOPS[@]}"; do
        if [[ $t == 'ROOTFILES' ]]; then
            roots=("$TARGET")
            break
        fi
    done
    if ((${#roots[@]} == 0)); then
        local -A seen=()
        for t in "${RESTORED_TOPS[@]}"; do
            p="$TARGET/$t"
            if [[ -n ${seen[$p]+x} ]]; then continue; fi
            seen[$p]=1
            roots+=("$p")
        done
    fi

    for p in "${roots[@]}"; do
        [[ -e $p ]] || continue
        n=$(find "$p" "$predicate" "$old" -print0 2>/dev/null | tr -dc '\0' | wc -c)
        find "$p" "$predicate" "$old" -print0 2>/dev/null \
            | xargs -0 -r "$tool" -h -- "$new"
        log "$kind remap under $p: $n path(s) $old -> $new"
    done
}

if ((AS_ROOT && DRY_RUN == 0 && rc_total == 0)); then
    if [[ -n $MAP_OWNER ]]; then
        remap_paths owner "${MAP_OWNER%%:*}" "${MAP_OWNER#*:}" -user chown
    fi
    if [[ -n $MAP_GROUP ]]; then
        remap_paths group "${MAP_GROUP%%:*}" "${MAP_GROUP#*:}" -group chgrp
    fi
fi

# ---------------------------------------------------------- restorecon ----

if ((DO_RESTORECON && DRY_RUN == 0)); then
    if ((AS_ROOT == 0)); then
        warn "--restorecon needs root; skipping"
    elif ! command -v restorecon >/dev/null 2>&1; then
        warn "restorecon not found; skipping"
    else
        for t in "${RESTORED_TOPS[@]}"; do
            [[ $t == 'ROOTFILES' ]] && t='' || true
            p="$TARGET${t:+/$t}"
            [[ -e $p ]] || continue
            log "restorecon -R $p"
            restorecon -R -- "$p" || warn "restorecon reported problems on $p"
        done
    fi
fi

if ((rc_total != 0)); then
    err "restore finished with errors"
    exit "$EX_FAIL"
fi
if ((DRY_RUN)); then
    log "dry run complete; nothing was written"
else
    log "restore complete: $TARGET"
    log "verify it with: diff -r, getfacl -R, ls -ZR, and 'git -C <repo> status' in restored repositories"
fi
if ((WARN_COUNT > 0)); then exit "$EX_WARN"; fi
exit "$EX_OK"
