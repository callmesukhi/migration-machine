#!/usr/bin/env bash
#
# provision.sh - the migration machine orchestrator.
#
# Reads a JSON manifest (config + steps), runs each step with validation
# skip/confirm, honors required vs optional, and renders progress via the UI
# layer (swiftDialog or CLI). Run this ON THE NEW MAC, as yourself.
#
# Usage:
#   bash provision.sh --manifest homebrew            # run the homebrew manifest
#   bash provision.sh -m macports --dry-run          # preview only
#   bash provision.sh -m homebrew --only dotfiles     # run a single step
#   bash provision.sh -m ~/Downloads/friend.json --trust   # manifest from elsewhere
#   bash provision.sh --list                          # list available manifests
#   bash provision.sh -m homebrew --fingerprint 3fa9c2d1   # require the capture you noted
#   bash provision.sh -m homebrew --skip-verify       # do not check the data folder (not advised)
#   MIGRATE_UI=cli bash provision.sh -m homebrew      # force CLI UI
#
# A manifest can run commands on your Mac (each step's script and each
# validation check). Manifests inside this install or your data folder are
# used as-is; one from anywhere else is refused unless you pass --trust, so
# read it first.
#
# Exit codes: 0 everything worked | 1 a required step failed | 2 bad usage or an
# unsafe manifest was refused | 3 finished, but an optional step failed or a step
# reported warnings. A step script exits 0 (ok), 3 (ok with warnings) or other (failed).
#
set -o pipefail

# ----------------------------------------------------------------------------
# Resolve paths. This script lives in lib/; MIGRATE_ROOT is the repo root (where
# manifests/ and steps/ live). BASE is the migration DATA directory (decoupled
# from the repo), where capture.sh wrote payload/, manifest/, secrets/.
# ----------------------------------------------------------------------------
SOURCE="${BASH_SOURCE[0]}"
while [ -h "$SOURCE" ]; do
  D="$(cd -P "$(dirname "$SOURCE")" && pwd)"; SOURCE="$(readlink "$SOURCE")"
  [ "${SOURCE#/}" = "$SOURCE" ] && SOURCE="$D/$SOURCE"
done
LIB_DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"
MIGRATE_ROOT="$(cd -P "$LIB_DIR/.." && pwd)"
KIT_DIR="$MIGRATE_ROOT"                      # manifests/ and steps/ live at the repo root
: "${MIGRATION_DATA:=$HOME/migration-data}"
BASE="$MIGRATION_DATA"
PAYLOAD="$BASE/payload"
mkdir -p "$BASE"

STAMP="$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BASE/logs"
export MIGRATE_LOG="$BASE/logs/provision-$STAMP.log"

# shellcheck disable=SC1091
. "$LIB_DIR/core.sh"
# shellcheck disable=SC1091
. "$LIB_DIR/ui.sh"
# shellcheck disable=SC1091
. "$LIB_DIR/integrity.sh"

export KIT_DIR BASE PAYLOAD MIGRATE_ROOT MIGRATION_DATA

# ----------------------------------------------------------------------------
# Args
# ----------------------------------------------------------------------------
MANIFEST=""
ONLY=""
DRY_RUN=0
TRUST="${MIGRATE_TRUST:-0}"
SKIP_VERIFY=0
FINGERPRINT=""

list_manifests() {
  echo "Available manifests in $KIT_DIR/manifests:"
  local f
  for f in "$KIT_DIR"/manifests/*.json; do
    [ -e "$f" ] || continue
    echo "  - $(basename "$f" .json)"
  done
}

resolve_manifest() {
  local m="$1"
  if [ -f "$m" ]; then echo "$m"; return 0; fi
  if [ -f "$KIT_DIR/manifests/$m.json" ]; then echo "$KIT_DIR/manifests/$m.json"; return 0; fi
  if [ -f "$KIT_DIR/manifests/$m" ]; then echo "$KIT_DIR/manifests/$m"; return 0; fi
  return 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    -m|--manifest) shift; MANIFEST="$1" ;;
    --only)        shift; ONLY="$1" ;;
    --dry-run)     DRY_RUN=1 ;;
    --trust)       TRUST=1 ;;
    --skip-verify) SKIP_VERIFY=1 ;;
    --fingerprint) shift; FINGERPRINT="${1:-}" ;;
    --ui)          shift; export MIGRATE_UI="$1" ;;
    --list)        list_manifests; exit 0 ;;
    -h|--help)     grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown argument: $1"; exit 2 ;;
  esac
  shift
done

if [ -z "$MANIFEST" ]; then
  echo "No manifest specified."; echo; list_manifests
  echo; echo "Example: bash provision.sh --manifest homebrew"
  exit 2
fi

MANIFEST_FILE="$( resolve_manifest "$MANIFEST" )" || { echo "Manifest not found: $MANIFEST"; list_manifests; exit 2; }
info "Using manifest: $MANIFEST_FILE"

# ----------------------------------------------------------------------------
# Trust: only manifests inside this install or your data folder run unasked.
# Even --dry-run evaluates each step's validation expression, so this applies
# to previews too.
# ----------------------------------------------------------------------------
if ! path_within "$MANIFEST_FILE" "$KIT_DIR" && ! path_within "$MANIFEST_FILE" "$BASE"; then
  if [ "$TRUST" != "1" ]; then
    {
      echo "Refusing to use a manifest from outside this install or your data folder:"
      echo "  $MANIFEST_FILE"
      echo
      echo "A manifest can run commands on your Mac (each step's script and each"
      echo "validation check, even in --dry-run). Read it first. If you wrote it or"
      echo "trust where it came from, run again with --trust."
    } >&2
    err "refused untrusted manifest (no --trust): $MANIFEST_FILE"
    exit 2
  fi
  warn "using manifest from outside the install/data folders because of --trust: $MANIFEST_FILE"
fi

# ----------------------------------------------------------------------------
# Load config -> environment (CFG_*)
# ----------------------------------------------------------------------------
while IFS= read -r line; do
  [ -z "$line" ] && continue
  key="${line%%=*}"
  value="${line#*=}"
  if ! valid_cfg_name "$key"; then
    echo "Invalid config key in $MANIFEST_FILE: \"${key#CFG_}\" (use letters, digits and underscores only)." >&2
    err "invalid config key: $key"
    exit 2
  fi
  export "$key=$value"
done < <( emit_config "$MANIFEST_FILE" )

# ----------------------------------------------------------------------------
# Load steps -> parallel arrays
# ----------------------------------------------------------------------------
S_ID=(); S_TITLE=(); S_SUB=(); S_RUN=(); S_VAL=(); S_REQ=()
# Fields are \x1f-separated (non-whitespace) so empty fields are preserved.
while IFS=$'\037' read -r f_id f_title f_sub f_run f_val f_req; do
  [ -z "$f_id" ] && continue
  S_ID+=("$f_id"); S_TITLE+=("$f_title"); S_SUB+=("$f_sub")
  S_RUN+=("$f_run"); S_VAL+=("$f_val"); S_REQ+=("$f_req")
done < <( emit_steps "$MANIFEST_FILE" )

n=${#S_ID[@]}
if [ "$n" -eq 0 ]; then
  echo "Manifest has no steps. Nothing to do."; exit 1
fi

# Check every step before running any of them, so a bad manifest is rejected
# up front instead of half-way through a migration.
bad=0
for ((j = 0; j < n; j++)); do
  if reason="$( step_run_error "$KIT_DIR" "${S_RUN[$j]}" )"; then :; else
    echo "Step \"${S_ID[$j]}\": $reason" >&2
    err "step ${S_ID[$j]} rejected: $reason"
    bad=1
  fi
done
if [ "$bad" -ne 0 ]; then
  echo "Nothing was run. Fix the manifest and try again." >&2
  exit 2
fi

# ----------------------------------------------------------------------------
# The data folder must be complete and unchanged before any step uses it. This
# runs once here; steps run `migrate restore`, which would repeat the check, so
# MIGRATE_VERIFIED tells them it has already been done.
# ----------------------------------------------------------------------------
say_warn() { echo "WARNING: $*" >&2; warn "$*"; }
verify_fail() {
  echo "$1" >&2
  err "data folder check failed: $1"
  echo "Nothing was run." >&2
  exit 1
}
# An explicit --fingerprint is a promise about which capture this is. It has to hold
# even when the folder is empty, mistyped or not synced yet, so it is checked before
# (and independently of) the folder-presence test below.
if [ -n "$FINGERPRINT" ] && ! integrity_fp_match "$BASE" "$FINGERPRINT"; then
  if [ ! -f "$BASE/$INTEGRITY_NAME" ]; then
    verify_fail "There is no capture with a $INTEGRITY_NAME in $BASE to match the fingerprint '$FINGERPRINT' (empty, mistyped, or not synced yet)."
  fi
  verify_fail "The data folder's fingerprint does not match '$FINGERPRINT'. It is not the capture you noted."
fi
if [ -d "$PAYLOAD" ] || [ -d "$BASE/manifest" ]; then
  if [ "$SKIP_VERIFY" = "1" ]; then
    say_warn "the data folder was NOT checked against SHA256SUMS (--skip-verify)"
  elif integrity_incomplete "$BASE"; then
    verify_fail "A capture into $BASE never finished (.capture-in-progress is present). Run capture again on the old Mac."
  else
    verify_rc=0
    integrity_check "$BASE" || verify_rc=$?
    case "$verify_rc" in
      0) info "data folder verified: all $INT_N files match SHA256SUMS" ;;
      2) say_warn "no SHA256SUMS in $BASE (captured by an older version): the data folder cannot be proven complete" ;;
      *)
        printf '%s' "$INT_REPORT" >&2
        verify_fail "The data folder does not match SHA256SUMS ($INT_MISSING missing, $INT_CHANGED changed, $INT_EXTRA not in the list). Wait for any sync to finish and copy it again, then run: migrate verify. To go ahead anyway: --skip-verify" ;;
    esac
  fi
  export MIGRATE_VERIFIED=1
fi

# ----------------------------------------------------------------------------
# Run
# ----------------------------------------------------------------------------
ui_init "${S_TITLE[@]}"
[ "$DRY_RUN" = "1" ] && info "DRY RUN: no changes will be made"

fails=0
failed_list=""
warns=0
warned_list=""
ran=0
skipped=0

abort() {
  ui_finish "Stopped at required step: $1. See log: $MIGRATE_LOG"
  print_summary
  exit 1
}

print_summary() {
  info "Summary: ran=$ran skipped=$skipped warned=$warns failed=$fails [$failed_list ]"
}

i=0
while [ "$i" -lt "$n" ]; do
  idx=$((i + 1))
  id="${S_ID[$i]}"; title="${S_TITLE[$i]}"; run="${S_RUN[$i]}"; val="${S_VAL[$i]}"; req="${S_REQ[$i]}"
  i=$((i + 1))

  # --only filter
  if [ -n "$ONLY" ] && [ "$ONLY" != "$id" ]; then
    continue
  fi

  ui_step_begin "$idx" "$title"

  # Already satisfied?
  if validate "$val"; then
    ui_step_end "$idx" skip "Already set"
    info "step $id: already satisfied"
    skipped=$((skipped + 1))
    continue
  fi

  if [ "$DRY_RUN" = "1" ]; then
    ui_step_end "$idx" skip "Would run"
    continue
  fi

  # Execute the step script (inherits CFG_*, KIT_DIR, BASE, PAYLOAD).
  # Stream output to the terminal AND the log so sudo/passphrase prompts are
  # visible; PIPESTATUS[0] gives the step's real exit code, not tee's.
  info "step $id: running $run"
  STEP_ID="$id" /bin/bash "$KIT_DIR/$run" 2>&1 | tee -a "$MIGRATE_LOG"
  step_rc=${PIPESTATUS[0]}
  # A step exits 0 (ok), 3 (ok, with warnings to review) or anything else (failed).
  if [ "$step_rc" -eq 0 ] || [ "$step_rc" -eq 3 ]; then
    ran=$((ran + 1))
    if [ -n "$val" ] && ! validate "$val"; then
      ui_step_end "$idx" warn "Ran, but did not validate"
      warn "step $id ran but validation still fails"
      failed_list="$failed_list $id"; fails=$((fails + 1))
      [ "$req" = "1" ] && abort "$title"
    elif [ "$step_rc" -eq 3 ]; then
      ui_step_end "$idx" warn "Done, with warnings"
      warn "step $id finished with warnings"
      warned_list="$warned_list $id"; warns=$((warns + 1))
    else
      ui_step_end "$idx" success "Done"
    fi
  else
    err "step $id failed (rc=$step_rc)"
    failed_list="$failed_list $id"; fails=$((fails + 1))
    if [ "$req" = "1" ]; then
      ui_step_end "$idx" fail "Failed (required)"
      abort "$title"
    else
      ui_step_end "$idx" warn "Failed (optional), continuing"
    fi
  fi
done

# Exit 0 only when every step really worked; 3 when it finished but something
# needs your attention (an optional step failed, or a step reported warnings).
if [ "$fails" -eq 0 ] && [ "$warns" -eq 0 ]; then
  ui_finish "All done. Open a fresh terminal, then finish the manual checklist in the README."
  print_summary
  exit 0
fi
ui_finish "Finished with $((fails + warns)) item(s) to review:$failed_list$warned_list . See log: $MIGRATE_LOG"
print_summary
exit 3
