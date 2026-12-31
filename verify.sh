#!/usr/bin/env bash
#
# verify.sh - verification sub-script for a backup set produced by backup.sh.
#
# Three tiers:
#   --quick     media/integrity: every archive is read back off the disk and
#               checksummed against SHA256SUMS (written on the first run).
#   --standard  quick, plus each archive is re-listed and diffed against the
#               manifest.tsv recorded at backup time.
#   --deep      standard, plus `tar --compare` of every part against the live
#               source, plus an ownership/mode/ACL/SELinux/content check on a
#               random sample of files extracted to a scratch directory.
#
# Only evidence that the BACKUP is bad counts as a failure (exit 2): a missing
# or unreadable archive, a checksum mismatch, a manifest mismatch. Any
# difference against the live source is drift (exit 1) - the source is allowed
# to have changed since the backup was taken.
#
# Read-only: writes nothing except SHA256SUMS, verify.log and cached listings
# inside the backup directory, plus its own mktemp scratch directory.

set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

BACKUP_DIR=''
SOURCE_OVERRIDE=''
TIER='standard'
SAMPLE=200

usage() {
    cat <<'EOF'
Usage: verify.sh --backup <backup-dir> [--quick|--standard|--deep] [options]

Required:
  --backup DIR     a backup directory created by backup.sh
                   (.../fedora-backup/<host>/<timestamp>)

Tier (default --standard):
  --quick          read every archive back off the disk and verify SHA256SUMS
  --standard       + re-list every archive and diff against manifest.tsv
  --deep           + tar --compare against the live source, and a sampled
                     mode/ACL/SELinux/content check

Options:
  --source DIR     source tree for --deep (default: the path in backup.meta)
  --sample N       files to sample in --deep (default: 200, 0 disables)
  --yes            assume yes to confirmations
  -h, --help       this help

Exit: 0 pass, 1 drift/warnings only, 2 verification failed, 3 usage error.
Run --deep as root to verify SELinux contexts and ownership faithfully.
EOF
}

while (($#)); do
    case $1 in
        --backup)    BACKUP_DIR=${2-};      shift 2 ;;
        --source)    SOURCE_OVERRIDE=${2-}; need_value --source "$SOURCE_OVERRIDE"; shift 2 ;;
        --sample)    SAMPLE=${2-};          shift 2 ;;
        --quick)     TIER=quick;            shift ;;
        --standard)  TIER=standard;         shift ;;
        --deep)      TIER=deep;             shift ;;
        --yes|-y)    ASSUME_YES=1;          shift ;;
        -h|--help)   usage; exit "$EX_OK" ;;
        *)           usage >&2; die_usage "unknown argument: $1" ;;
    esac
done

[[ -n $BACKUP_DIR ]] || { usage >&2; die_usage "--backup is required"; }
[[ $SAMPLE =~ ^[0-9]+$ ]] || die_usage "--sample must be a non-negative integer"

need_cmd tar zstd awk sha256sum stat shuf

require_backup_dir "$BACKUP_DIR"
BACKUP_DIR=$(cd -- "$BACKUP_DIR" && pwd -P)
log_init "$BACKUP_DIR/verify.log"

MANIFEST="$BACKUP_DIR/manifest.tsv"
SUMS="$BACKUP_DIR/SHA256SUMS"

read_parts_index "$BACKUP_DIR/parts.index"

FAILURES=0
DRIFT=0
fail()  { FAILURES=$((FAILURES + 1)); err "$@"; }
drift() { DRIFT=$((DRIFT + 1));       warn "$@"; }

log "verify.sh $TOOLKIT_VERSION tier=$TIER backup=$BACKUP_DIR parts=${#PART_IDS[@]}"

# =============================================================== TIER 1 ===
# Read every archive back off the device and checksum it.

log "--- quick: integrity and checksums ---"
sync || true

SUMS_EXISTS=0
[[ -f $SUMS ]] && SUMS_EXISTS=1 || true

TMPSUMS=$(mktemp -- "${TMPDIR:-/tmp}/verify-sums.XXXXXXXX")
SCRATCH=$(mktemp -d -- "${TMPDIR:-/tmp}/verify-sh.XXXXXXXX")
# shellcheck disable=SC2329  # invoked by the EXIT trap below
cleanup() { rm -rf -- "$TMPSUMS" "$SCRATCH"; }
trap cleanup EXIT

for i in "${!PART_IDS[@]}"; do
    id=${PART_IDS[$i]}
    rel="parts/${PART_FILES[$i]}"
    abs="$BACKUP_DIR/$rel"

    if [[ ! -f $abs ]]; then
        fail "part $id: archive missing: $rel"
        continue
    fi

    actual=$(sha256sum -- "$abs" | awk '{print $1}')

    expected=''
    if ((SUMS_EXISTS)); then
        expected=$(awk -v f="$rel" '$2 == f || $2 == "*" f {print $1; exit}' "$SUMS")
    fi

    if [[ -n $expected ]]; then
        if [[ $actual == "$expected" ]]; then
            log "part $id: checksum OK"
        else
            fail "part $id: CHECKSUM MISMATCH - $rel has changed or the media is failing"
        fi
    else
        # No recorded checksum yet: prove the archive is structurally readable
        # end to end before trusting this hash as the reference.
        if tar --list --use-compress-program 'zstd -T0' --file "$abs" >/dev/null 2>"$SCRATCH/tarerr"; then
            log "part $id: readable end to end, recording checksum"
        else
            fail "part $id: archive is not readable: $(tail -n3 -- "$SCRATCH/tarerr" | tr '\n' ' ')"
            continue
        fi
    fi
    printf '%s  %s\n' "$actual" "$rel" >>"$TMPSUMS"
done

if ((SUMS_EXISTS == 0)); then
    if ((FAILURES == 0)); then
        cp -- "$TMPSUMS" "$SUMS"
        chmod 0600 -- "$SUMS" 2>/dev/null || true
        log "wrote SHA256SUMS (${#PART_IDS[@]} part(s))"
    else
        warn "not writing SHA256SUMS because some parts failed"
    fi
else
    # A resumed backup can add parts after SHA256SUMS was first written.
    while read -r h f; do
        if ! grep -qF -- "  $f" "$SUMS"; then
            printf '%s  %s\n' "$h" "$f" >>"$SUMS"
            log "appended checksum for newly present $f"
        fi
    done <"$TMPSUMS"
fi

if [[ $TIER == quick ]]; then
    log "quick verification finished: $FAILURES failure(s), $DRIFT drift item(s)"
    if ((FAILURES > 0)); then exit "$EX_FAIL"; fi
    if ((DRIFT > 0 || WARN_COUNT > 0)); then exit "$EX_WARN"; fi
    exit "$EX_OK"
fi

# =============================================================== TIER 2 ===
# Re-list each archive and diff against the manifest recorded at backup time.

log "--- standard: archive contents vs manifest.tsv ---"
[[ -r $MANIFEST ]] || die "manifest.tsv not readable: $MANIFEST"

mkdir -p -- "$BACKUP_DIR/listings"

for i in "${!PART_IDS[@]}"; do
    id=${PART_IDS[$i]}
    abs="$BACKUP_DIR/parts/${PART_FILES[$i]}"
    [[ -f $abs ]] || continue

    cur="$SCRATCH/cur.$id"
    ref="$SCRATCH/ref.$id"

    part_listing_tsv "$abs" "$id" >"$cur"
    awk -F'\t' -v p="$id" '$1 == p' "$MANIFEST" >"$ref"

    if cmp -s -- "$cur" "$ref"; then
        log "part $id: contents match manifest ($(wc -l <"$cur") object(s))"
    else
        fail "part $id: contents differ from manifest.tsv"
        diff -u -- "$ref" "$cur" | head -n 20 | sed 's/^/    | /' >&2 || true
    fi
    cp -- "$cur" "$BACKUP_DIR/listings/${id}.tsv"
done

if [[ $TIER == standard ]]; then
    log "standard verification finished: $FAILURES failure(s), $DRIFT drift item(s)"
    if ((FAILURES > 0)); then exit "$EX_FAIL"; fi
    if ((DRIFT > 0 || WARN_COUNT > 0)); then exit "$EX_WARN"; fi
    exit "$EX_OK"
fi

# =============================================================== TIER 3 ===

SRC=$SOURCE_OVERRIDE
if [[ -z $SRC ]]; then
    SRC=$(meta_get "$BACKUP_DIR/backup.meta" source) || die "backup.meta has no 'source' key; pass --source"
fi
[[ -d $SRC ]] || die_usage "--deep needs a readable source tree; not a directory: $SRC"
SRC=$(cd -- "$SRC" && pwd -P)

log "--- deep: comparing against live source $SRC ---"
if [[ $(id -u) -ne 0 ]]; then
    warn "not running as root: ownership and SELinux context checks are limited. Re-run 'sudo verify.sh --deep' for a complete check."
fi
log "note: the source is live, so files legitimately changed since the backup appear as drift, not failure"

for i in "${!PART_IDS[@]}"; do
    id=${PART_IDS[$i]}
    abs="$BACKUP_DIR/parts/${PART_FILES[$i]}"
    [[ -f $abs ]] || continue

    out="$SCRATCH/cmp.$id"
    rc=0
    tar --compare \
        --file "$abs" \
        --directory "$SRC" \
        "${TAR_META_OPTS[@]}" \
        --use-compress-program 'zstd -T0' \
        >"$out" 2>&1 || rc=$?

    if ((rc == 0)); then
        log "part $id: identical to the live source"
    elif ((rc == 1)); then
        n=$(grep -c . -- "$out" || true)
        drift "part $id: ${n:-0} difference(s) vs the live source (see verify.log)"
        head -n 10 -- "$out" | sed 's/^/    | /' >&2 || true
    else
        fail "part $id: tar --compare failed with status $rc"
        head -n 10 -- "$out" | sed 's/^/    | /' >&2 || true
    fi
done

# ------------------------------------- sampled metadata / content check --

if ((SAMPLE == 0)); then
    log "sampling disabled (--sample 0)"
else
    log "--- deep: sampled metadata check (up to $SAMPLE file(s)) ---"
    nparts=${#PART_IDS[@]}
    remaining=$SAMPLE

    checked=0
    mismatch=0
    selinux_skipped=0

    for i in "${!PART_IDS[@]}"; do
        id=${PART_IDS[$i]}
        abs="$BACKUP_DIR/parts/${PART_FILES[$i]}"
        [[ -f $abs ]] || continue

        # Spread the remaining sample budget evenly across the parts not yet
        # visited (ceiling division), so the total sampled across all parts
        # never exceeds --sample N no matter how many parts there are. A
        # shortfall in one part (fewer eligible files than its quota) rolls
        # forward because `remaining` is reduced by the actual pick count,
        # not by the quota.
        parts_left=$(( nparts - i ))
        quota=$(( (remaining + parts_left - 1) / parts_left ))
        ((quota > 0)) || continue

        # Regular files only; hardlink members ('h') carry no data of their own.
        mapfile -t picks < <(awk -F'\t' -v p="$id" '$1 == p && $2 == "-" {print $8}' "$MANIFEST" | shuf -n "$quota")
        ((${#picks[@]} > 0)) || continue
        remaining=$(( remaining - ${#picks[@]} ))

        names=()
        for enc in "${picks[@]}"; do
            names+=("$(dec_field "$enc")")
        done

        ext="$SCRATCH/ext.$id"
        mkdir -p -- "$ext"
        xrc=0
        tar --extract \
            --file "$abs" \
            --directory "$ext" \
            "${TAR_META_OPTS[@]}" \
            --use-compress-program 'zstd -T0' \
            --no-wildcards --anchored \
            --preserve-permissions \
            -- "${names[@]}" >"$SCRATCH/ext.$id.log" 2>&1 || xrc=$?

        if grep -qi "security.selinux" -- "$SCRATCH/ext.$id.log" 2>/dev/null; then
            selinux_skipped=1
        fi
        if ((xrc > 1)); then
            fail "part $id: could not extract sample for metadata check"
            continue
        fi

        for rel in "${names[@]}"; do
            [[ -f $ext/$rel ]] || { drift "sample $rel: not present in extraction"; continue; }
            [[ -e $SRC/$rel ]] || { drift "sample $rel: no longer present in the source"; continue; }
            checked=$((checked + 1))

            a=$(sha256sum <"$ext/$rel" | awk '{print $1}')
            b=$(sha256sum <"$SRC/$rel" 2>/dev/null | awk '{print $1}') || b='unreadable'
            if [[ $a != "$b" ]]; then
                drift "sample $rel: content differs from the live source"
                continue
            fi

            am=$(stat -c '%a' -- "$ext/$rel")
            bm=$(stat -c '%a' -- "$SRC/$rel")
            if [[ $am != "$bm" ]]; then
                mismatch=$((mismatch + 1))
                drift "sample $rel: mode $am in archive vs $bm in source"
            fi

            if command -v getfacl >/dev/null 2>&1; then
                aa=$(getfacl -c -p -- "$ext/$rel" 2>/dev/null | grep -v '^$' | sort || true)
                bb=$(getfacl -c -p -- "$SRC/$rel" 2>/dev/null | grep -v '^$' | sort || true)
                # getfacl -p keeps the full path in a comment-free dump only
                # when there is no header; strip any residual file: line.
                aa=$(printf '%s\n' "$aa" | grep -v '^# file:' || true)
                bb=$(printf '%s\n' "$bb" | grep -v '^# file:' || true)
                if [[ $aa != "$bb" ]]; then
                    mismatch=$((mismatch + 1))
                    drift "sample $rel: ACL differs between archive and source"
                fi
            fi

            if ((selinux_skipped == 0)) && command -v getfattr >/dev/null 2>&1; then
                # SELinux contexts are NUL-terminated; strip it so command
                # substitution does not warn about the null byte.
                ac=$(getfattr -n security.selinux --only-values -- "$ext/$rel" 2>/dev/null | tr -d '\0' || printf 'none')
                bc=$(getfattr -n security.selinux --only-values -- "$SRC/$rel" 2>/dev/null | tr -d '\0' || printf 'none')
                if [[ $ac != "$bc" ]]; then
                    mismatch=$((mismatch + 1))
                    drift "sample $rel: SELinux context '$ac' in archive vs '$bc' in source"
                fi
            fi
        done
    done

    if ((selinux_skipped)); then
        warn "SELinux contexts could not be applied in the scratch directory, so they were NOT verified. Re-run as root: sudo verify.sh --backup '$BACKUP_DIR' --deep"
    fi
    log "sampled $checked file(s): $mismatch metadata mismatch(es)"
fi

log "deep verification finished: $FAILURES failure(s), $DRIFT drift item(s)"
if ((FAILURES > 0)); then exit "$EX_FAIL"; fi
if ((DRIFT > 0 || WARN_COUNT > 0)); then exit "$EX_WARN"; fi
exit "$EX_OK"
