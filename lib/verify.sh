#!/usr/bin/env bash
#
# verify.sh - check that a data folder is complete, untampered and safe to carry.
#
# Run it on either Mac: on the old Mac right after capture, and again on the new
# Mac once the folder has arrived (a half-synced folder is the classic way a
# migration goes wrong). It changes nothing.
#
# Usage:
#   migrate verify                          # check the data folder
#   migrate verify --fingerprint 3fa9c2d1   # also require it to be the capture you noted
#   migrate verify --secrets                # also open the encrypted bundle (asks for the passphrase)
#
# Exit codes: 0 all good | 1 something is wrong | 3 usable, but review the warnings
#
set -o pipefail

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

CHECK_SECRETS=0
FINGERPRINT=""

usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --secrets)     CHECK_SECRETS=1 ;;
    --fingerprint) shift; FINGERPRINT="${1:-}" ;;
    -h|--help)     usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

: "${MIGRATION_DATA:=$HOME/migration-data}"
BASE="$MIGRATION_DATA"
PAYLOAD="$BASE/payload"
MANIFEST="$BASE/manifest"
SECRETS_DIR="$BASE/secrets"
STAMP="$(date +%Y%m%d-%H%M%S)"
# shellcheck disable=SC2034  # LOG is read by the check_* helpers in common.sh
if [ -d "$BASE" ] && mkdir -p "$BASE/logs" 2>/dev/null; then LOG="$BASE/logs/verify-$STAMP.log"; else LOG=/dev/null; fi

# shellcheck source=common.sh
. "$LIB_DIR/common.sh"
# shellcheck source=scan.sh
. "$LIB_DIR/scan.sh"
# shellcheck source=integrity.sh
. "$LIB_DIR/integrity.sh"

install_traps

# report_value KEY -> the value of "KEY=..." from manifest/machine.txt
machine_value() { sed -n "s/^$1=//p" "$MANIFEST/machine.txt" 2>/dev/null | head -1; }

check_exists() {
  if [ ! -d "$BASE" ]; then
    check_fail "the data folder does not exist: $BASE (run: migrate --data PATH verify, or copy it here first)"
    return 1
  fi
  if [ ! -d "$PAYLOAD" ] && [ ! -d "$MANIFEST" ]; then
    check_fail "$BASE has no payload/ or manifest/ folder; this is not a capture"
    return 1
  fi
  check_pass "data folder found: $BASE"
}

check_complete() {
  if integrity_incomplete "$BASE"; then
    check_fail "a capture into this folder never finished (.capture-in-progress is present). Run 'migrate capture' again on the old Mac."
    return
  fi
  local rc=0
  integrity_check "$BASE" || rc=$?
  case "$rc" in
    0) check_pass "all $INT_N files match SHA256SUMS" ;;
    2) check_warn "no SHA256SUMS: this folder was captured by an older version, so it cannot be proven complete. Run 'migrate capture' again." ;;
    *)
      check_fail "the folder does not match SHA256SUMS: $INT_MISSING missing, $INT_CHANGED changed, $INT_EXTRA not in the list"
      printf '%s' "$INT_REPORT" | while IFS= read -r l; do [ -n "$l" ] && check_info "$l"; done
      check_info "A sync that has not finished, a partial copy, or an edit made after capture would cause this."
      ;;
  esac
  if [ -f "$BASE/SHA256SUMS" ]; then
    check_info "fingerprint: $(integrity_fingerprint "$BASE" | cut -c1-16)"
  fi
  if [ -n "$FINGERPRINT" ]; then
    if integrity_fp_match "$BASE" "$FINGERPRINT"; then
      check_pass "fingerprint matches the capture you noted"
    else
      check_fail "fingerprint does NOT match '$FINGERPRINT'. This is not the folder that capture produced (or you mistyped it)."
    fi
  fi
}

check_capture_report() {
  local when mac tool errs warns result
  if [ ! -f "$MANIFEST/machine.txt" ]; then
    check_warn "manifest/machine.txt is missing (captured by an older version?)"
  else
    when="$(machine_value captured_at)"; mac="$(machine_value macos)"; tool="$(machine_value tool_version)"
    check_info "captured ${when:-at an unknown time} on macOS ${mac:-?} ($(machine_value arch)) by migration-machine ${tool:-?}"
  fi
  if [ -f "$MANIFEST/capture-report.txt" ]; then
    errs="$(sed -n 's/^  errors: *//p' "$MANIFEST/capture-report.txt" | head -1)"
    warns="$(sed -n 's/^  warnings: *//p' "$MANIFEST/capture-report.txt" | head -1)"
    result="$(sed -n 's/^  result: *//p' "$MANIFEST/capture-report.txt" | head -1)"
    if [ "${errs:-0}" -gt 0 ] 2>/dev/null; then
      check_fail "the capture itself reported $errs error(s) (result: $result). See manifest/capture-report.txt and re-run capture."
    elif [ "${warns:-0}" -gt 0 ] 2>/dev/null; then
      check_warn "the capture finished with $warns warning(s). See manifest/capture-report.txt."
    else
      check_pass "the capture reported no errors or warnings"
    fi
  else
    check_warn "manifest/capture-report.txt is missing"
  fi
}

check_content() {
  local n
  if [ -f "$MANIFEST/included-files" ]; then
    if [ -f "$MANIFEST/selected-files" ] || [ "$(bundle_state "$MANIFEST")" != ok ] ||
       ! grep -Eq '^[1-9][0-9]*$' "$MANIFEST/included-files"; then
      check_fail "invalid combined capture: check the selected file count and encrypted bundle"
    else
      check_pass "the encrypted bundle includes files selected with scan"
    fi
  fi
  if [ -f "$MANIFEST/selected-files" ]; then
    if [ "$(bundle_state "$MANIFEST")" != ok ] || ! grep -Eq '^[1-9][0-9]*$' "$MANIFEST/selected-files"; then
      check_fail "the selected capture has no verified file count or encrypted bundle"
    else
      check_pass "selected files travel only in the encrypted bundle"
    fi
    return
  fi
  n="$(find "$PAYLOAD" -type f 2>/dev/null | wc -l | tr -d ' ')"
  if [ "${n:-0}" -eq 0 ]; then
    check_warn "payload/ holds no files: only the secrets bundle and inventories would be restored"
  else
    check_pass "payload holds $n file(s)"
  fi
  if [ -f "$MANIFEST/Brewfile" ]; then
    check_pass "Brewfile present ($(grep -cE '^(tap|brew|cask|mas|vscode|whalebrew) ' "$MANIFEST/Brewfile") entries)"
  elif [ -f "$MANIFEST/brew-version.txt" ]; then
    check_fail "the old Mac had Homebrew but there is no Brewfile: no packages can be reinstalled. Re-run capture."
  else
    check_info "no Homebrew on the old Mac (no Brewfile expected)"
  fi
}

check_bundle() {
  local dmg="$SECRETS_DIR/secrets.dmg" mnt n arc=0 state
  state="$(bundle_state "$MANIFEST")"
  if [ "$state" = "failed" ]; then check_fail "$(bundle_failed_reason "$MANIFEST" "$dmg")"; return; fi
  if [ ! -f "$dmg" ]; then
    if [ "$state" = "ok" ]; then
      check_fail "the capture made an encrypted bundle but secrets/secrets.dmg is missing: copy the whole folder, including secrets/"
    else
      check_info "no encrypted secrets bundle (none was made)"
    fi
    return
  fi
  if [ ! -s "$dmg" ]; then check_fail "secrets/secrets.dmg is empty"; return; fi
  if has_cmd hdiutil; then
    if hdiutil isencrypted "$dmg" 2>/dev/null | grep -q 'encrypted: YES'; then
      check_pass "secrets bundle is present and encrypted ($(human_size "$dmg"))"
    else
      check_fail "secrets/secrets.dmg is NOT encrypted (or is not a disk image)"
      return
    fi
  else
    check_info "secrets bundle present ($(human_size "$dmg")); its encryption can only be checked on a Mac"
  fi
  if [ "$CHECK_SECRETS" = "1" ]; then
    if ! has_cmd hdiutil; then check_warn "--secrets needs macOS (hdiutil)"; return; fi
    attach_bundle "$dmg" mnt || arc=$?
    if [ "$arc" -eq 0 ] && { [ -z "$mnt" ] || [ ! -d "$mnt" ]; }; then
      check_fail "internal error: the opened bundle has no mount point"
    elif [ "$arc" -eq 0 ]; then
      n="$(find "$mnt" -type f ! -name .DS_Store 2>/dev/null | wc -l | tr -d ' ')"
      check_pass "passphrase opened the bundle; it holds $n file(s)"
      detach_bundle "$mnt" || check_warn "could not detach the bundle; it will be retried on exit"
    elif [ "$arc" -eq 1 ]; then
      check_warn "no passphrase was given; the bundle was not opened"
    else
      check_fail "that passphrase did not open the bundle (wrong passphrase, or the file is damaged)"
    fi
  else
    check_info "to prove you still know the passphrase: migrate verify --secrets"
  fi
}

check_plaintext() {
  local f rel n=0 shown=0
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    rel="${f#"$BASE"/}"
    case "$rel" in
      manifest/Brewfile|manifest/*-extensions.txt|manifest/toolchains/*) continue ;;
    esac
    n=$((n + 1))
    if [ "$shown" -lt 5 ]; then check_info "looks like a credential: $rel"; shown=$((shown + 1)); fi
  done < <(list_credential_files "$PAYLOAD" "$MANIFEST" 2>/dev/null)
  if [ "$n" -eq 0 ]; then
    check_pass "no credentials found in the plaintext files"
  else
    check_warn "$n plaintext file(s) look like they hold a credential. Capture normally moves these into the encrypted bundle; was it run with CAPTURE_SCAN=0 or an older version?"
  fi
}

main() {
  section "Verifying the data folder"
  if check_exists; then
    check_complete
    check_capture_report
    check_content
    check_bundle
    check_plaintext
  fi
  # `migrate send` and `migrate receive` run verify and say what comes next themselves.
  local next=" Next: migrate restore --plan"
  [ "${MIGRATE_NO_NEXT:-0}" = "1" ] && next=""
  section "Result"
  log "  $CHK_PASS ok, $CHK_WARN warning(s), $CHK_FAIL failure(s)"
  if [ "$CHK_FAIL" -gt 0 ]; then
    log "Do not restore from this folder yet. Fix the failures above first."
  elif [ "$CHK_WARN" -gt 0 ]; then
    log "Usable, but read the warnings.$next"
  else
    log "The data folder is complete and untampered.$next"
  fi
  checks_code
  exit $?
}

main
