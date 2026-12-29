#!/usr/bin/env bash
#
# link.sh - move the data folder to the new Mac over the local network.
#
#   migrate receive   (NEW Mac, start it first) wait for the old Mac, receive the
#                     data folder, check it, and show what restore would do
#   migrate send      (OLD Mac) capture, verify, then send the data folder
#
# Usage:
#   migrate receive [--no-bonjour] [--port N] [--wait 30m]
#   migrate send    [--to HOST:PORT] [--skip-capture] [--wait 2m]
#
#   --to HOST:PORT    connect to this address instead of looking for the new Mac
#                     (the new Mac prints it; use it when the Macs cannot see each
#                     other, for example on a guest or office network)
#   --skip-capture    send the data folder as it is (it is still verified first)
#   --no-bonjour      do not announce the new Mac on the network; use send --to
#   --port N          listen on this port (default: any free port)
#   --wait DURATION   how long to wait for the other Mac (like 90s, 10m, 1h)
#
# Both Macs must be on the same network: the same Wi-Fi, Ethernet, or a
# Thunderbolt or USB-C cable between them. Each Mac shows a six-digit code;
# type each code on the OTHER Mac. Nothing is sent until both codes match.
# The connection is encrypted, every file is checked on arrival, and if the
# connection drops it continues where it stopped.
#
# Exit codes: 0 done | 1 failed | 2 refused, nothing was done | 3 done, but read
#             the warnings (for send: everything was sent but the new Mac did
#             not confirm it)
#
set -o pipefail

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${MIGRATE_ROOT:=$(cd "$LIB_DIR/.." && pwd)}"
: "${MIGRATION_DATA:=$HOME/migration-data}"
LINK_PROTOCOL=1

# shellcheck source=common.sh
. "$LIB_DIR/common.sh"
# shellcheck source=integrity.sh
. "$LIB_DIR/integrity.sh"

usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }

# link_stamp -> a hash of the helper's source, so a build from older source is
# never used. Release archives ship bin/mm-link with a matching bin/mm-link.src.
# The files are read in C order: the stamp is made on the build machine and
# checked on Macs whose language setting may sort file names differently.
link_stamp() {
  local f
  (cd "$MIGRATE_ROOT/link" && printf '%s\n' go.mod *.go) | LC_ALL=C sort | while IFS= read -r f; do
    case "$f" in *_test.go) continue ;; esac
    [ -f "$MIGRATE_ROOT/link/$f" ] && cat "$MIGRATE_ROOT/link/$f"
  done | _int_sha_stdin
}

link_ok() { "$1" version 2>/dev/null | grep -q " protocol $LINK_PROTOCOL\$"; }

# find_link -> sets LINK_BIN to a working helper, building it if needed.
find_link() {
  local bin="$MIGRATE_ROOT/bin/mm-link" stamp="" out
  if [ -n "${MIGRATE_LINK_BIN:-}" ]; then
    if link_ok "$MIGRATE_LINK_BIN"; then LINK_BIN="$MIGRATE_LINK_BIN"; return 0; fi
    fail "MIGRATE_LINK_BIN=$MIGRATE_LINK_BIN is not a working mm-link (protocol $LINK_PROTOCOL)"
    return 1
  fi
  [ -d "$MIGRATE_ROOT/link" ] && stamp="$(link_stamp)"
  if [ -x "$bin" ] && link_ok "$bin"; then
    if [ -z "$stamp" ] || [ "$(cat "$bin.src" 2>/dev/null)" = "$stamp" ]; then
      LINK_BIN="$bin"; return 0
    fi
  fi
  if [ -z "$stamp" ]; then
    fail "the transfer helper $bin is missing, and so is its source (link/). Reinstall migration-machine."
    return 1
  fi
  if ! has_cmd go; then
    fail "the transfer helper (bin/mm-link) is not built, and Go is not installed to build it."
    hint "  Install Go (brew install go) and run this again, or use a migration-machine release, which includes it."
    return 1
  fi
  log "Building the transfer helper bin/mm-link (once; this takes a few seconds)..."
  mkdir -p "$MIGRATE_ROOT/bin" || { fail "cannot create $MIGRATE_ROOT/bin"; return 1; }
  if ! out="$(cd "$MIGRATE_ROOT/link" && GOTOOLCHAIN=local CGO_ENABLED=0 GOFLAGS=-mod=readonly \
      go build -trimpath -o "$bin.tmp" . 2>&1)"; then
    rm -f "$bin.tmp"
    fail "could not build the transfer helper:"
    printf '%s\n' "$out" | sed 's/^/  /' >&2
    hint "  It needs Go 1.25 or newer (go version shows yours; brew upgrade go updates it)."
    return 1
  fi
  mv -f "$bin.tmp" "$bin" && printf '%s\n' "$stamp" > "$bin.src" || { fail "cannot install $bin"; return 1; }
  link_ok "$bin" || { fail "the helper that was just built does not work: $bin"; return 1; }
  LINK_BIN="$bin"
}

mac_name() {
  local n=""
  has_cmd scutil && n="$(scutil --get ComputerName 2>/dev/null)"
  [ -n "$n" ] || n="$(hostname -s 2>/dev/null)"
  printf '%s\n' "${n:-Mac}"
}

# data_flag -> "--data DIR " when the data folder is not the default one, quoted so
# the printed command still works when pasted (the path may contain spaces).
data_flag() {
  [ "$MIGRATION_DATA" = "$HOME/migration-data" ] && return 0
  case "$MIGRATION_DATA" in
    "$HOME"/*) printf -- '--data ~/%q ' "${MIGRATION_DATA#"$HOME"/}" ;;
    *) printf -- '--data %q ' "$MIGRATION_DATA" ;;
  esac
}

valid_duration() { case "$1" in ''|*[!0-9smh]*) return 1 ;; [0-9]*) return 0 ;; *) return 1 ;; esac; }

need_value() {
  if [ -z "${2:-}" ]; then echo "$1 needs a value (see migrate $MODE --help)" >&2; exit "$EXIT_USAGE"; fi
}

# link_exit RC -> the migrate exit code for an mm-link exit code.
link_exit() {
  case "$1" in
    0) return "$EXIT_OK" ;;
    2) return "$EXIT_USAGE" ;;
    3) return "$EXIT_WARN" ;;
    130|143) return "$1" ;;
    *) return "$EXIT_FAIL" ;;
  esac
}

send_main() {
  local to="" skip=0 wait="" rc=0 fp warned=0
  local args=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --to)           need_value "$1" "${2:-}"; to="$2"; shift ;;
      --skip-capture) skip=1 ;;
      --wait)         need_value "$1" "${2:-}"; wait="$2"; shift ;;
      -h|--help)      usage; exit 0 ;;
      *) echo "Unknown argument: $1 (see migrate send --help)" >&2; exit "$EXIT_USAGE" ;;
    esac
    shift
  done
  if [ -n "$wait" ] && ! valid_duration "$wait"; then
    echo "--wait needs a duration like 90s, 10m or 1h" >&2; exit "$EXIT_USAGE"
  fi
  # Check the helper first, so a missing one is found before a long capture.
  find_link || exit "$EXIT_FAIL"

  if [ "$skip" = "1" ]; then
    log "Sending the data folder as it is: $(tilde "$MIGRATION_DATA")"
  else
    section "Step 1 of 3: capture this Mac"
    MIGRATE_NO_NEXT=1 /bin/bash "$LIB_DIR/capture.sh" || rc=$?
    case "$rc" in
      0) ;;
      3) warned=1 ;;
      *) fail "capture did not finish, so nothing was sent. Fix what it reported and run migrate send again."
         exit "$rc" ;;
    esac
  fi

  section "Step 2 of 3: check the data folder"
  rc=0
  MIGRATE_NO_NEXT=1 /bin/bash "$LIB_DIR/verify.sh" || rc=$?
  case "$rc" in
    0) ;;
    3) warned=1 ;;
    *) fail "the data folder did not pass its check, so nothing was sent."
       exit "$EXIT_FAIL" ;;
  esac
  if ! fp="$(integrity_fingerprint "$MIGRATION_DATA")" || [ -z "$fp" ]; then
    fail "the data folder has no SHA256SUMS, so the new Mac could not check it. Run migrate send without --skip-capture."
    exit "$EXIT_FAIL"
  fi

  section "Step 3 of 3: send it to the new Mac"
  log "Start 'migrate receive' on the new Mac if you have not yet."
  args=(send --dir "$MIGRATION_DATA" --fingerprint "$fp" --name "$(mac_name)")
  [ -n "$to" ] && args+=(--to "$to")
  [ -n "$wait" ] && args+=(--wait "$wait")
  rc=0
  "$LINK_BIN" "${args[@]}" || rc=$?
  case "$rc" in
    0) log ""
       log "Sent. Now follow the steps the new Mac shows."
       [ "$warned" = "1" ] && log "(Capture or verify reported warnings above; they travel with the folder.)"
       [ "$warned" = "1" ] && exit "$EXIT_WARN"
       exit "$EXIT_OK" ;;
    *) link_exit "$rc"; exit $? ;;
  esac
}

receive_main() {
  local port="" nobonjour=0 wait="" rc=0 tmp fp next
  local args=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --port)       need_value "$1" "${2:-}"; port="$2"; shift ;;
      --no-bonjour) nobonjour=1 ;;
      --wait)       need_value "$1" "${2:-}"; wait="$2"; shift ;;
      -h|--help)    usage; exit 0 ;;
      *) echo "Unknown argument: $1 (see migrate receive --help)" >&2; exit "$EXIT_USAGE" ;;
    esac
    shift
  done
  case "$port" in ''|[0-9]|[0-9][0-9]|[0-9][0-9][0-9]|[0-9][0-9][0-9][0-9]|[0-9][0-9][0-9][0-9][0-9]) ;;
    *) echo "--port needs a number" >&2; exit "$EXIT_USAGE" ;;
  esac
  if [ -n "$wait" ] && ! valid_duration "$wait"; then
    echo "--wait needs a duration like 90s, 10m or 1h" >&2; exit "$EXIT_USAGE"
  fi
  if [ -e "$MIGRATION_DATA" ] || [ -L "$MIGRATION_DATA" ]; then
    if [ ! -d "$MIGRATION_DATA" ] || [ -L "$MIGRATION_DATA" ] || [ -n "$(ls -A "$MIGRATION_DATA" 2>/dev/null)" ]; then
      fail "$(tilde "$MIGRATION_DATA") already exists, so nothing was received into it."
      hint "  Move it away, or receive into another folder: migrate --data ~/migration-data-2 receive"
      exit "$EXIT_USAGE"
    fi
  fi
  find_link || exit "$EXIT_FAIL"
  install_traps
  make_private_tmp tmp miglink || { fail "cannot create a temporary folder"; exit "$EXIT_FAIL"; }

  section "Step 1 of 3: receive the data folder from the old Mac"
  args=(receive --dir "$MIGRATION_DATA" --name "$(mac_name)" --fingerprint-out "$tmp/fingerprint")
  [ -n "$port" ] && args+=(--port "$port")
  [ "$nobonjour" = "1" ] && args+=(--no-bonjour)
  [ -n "$wait" ] && args+=(--wait "$wait")
  # Listen on one address only (the tests use 127.0.0.1).
  [ -n "${MIGRATE_LINK_BIND:-}" ] && args+=(--bind "$MIGRATE_LINK_BIND")
  "$LINK_BIN" "${args[@]}" || rc=$?
  if [ "$rc" -ne 0 ]; then link_exit "$rc"; exit $?; fi
  fp="$(cat "$tmp/fingerprint" 2>/dev/null)"
  if [ -z "$fp" ]; then fail "the helper did not report what it received"; exit "$EXIT_FAIL"; fi

  # The fingerprint came over the paired, encrypted connection, so this proves the
  # folder here is the one the old Mac checked, file for file.
  section "Step 2 of 3: check what arrived"
  rc=0
  MIGRATE_NO_NEXT=1 /bin/bash "$LIB_DIR/verify.sh" --fingerprint "$fp" || rc=$?
  if [ "$rc" -eq "$EXIT_FAIL" ] || [ "$rc" -eq "$EXIT_USAGE" ]; then
    fail "what arrived did not pass its check. Do not restore from it; run receive and send again."
    exit "$EXIT_FAIL"
  fi
  next="migrate $(data_flag)restore"
  section "Step 3 of 3: preview the restore (nothing is changed yet)"
  MIGRATE_VERIFIED=1 /bin/bash "$LIB_DIR/restore.sh" --plan || true
  section "Next"
  log "The data folder is here and checked. Read the plan above, then run:"
  log "  $next"
  [ "$rc" -eq "$EXIT_WARN" ] && exit "$EXIT_WARN"
  exit "$EXIT_OK"
}

MODE="${1:-}"
[ $# -gt 0 ] && shift
case "$MODE" in
  send)    send_main "$@" ;;
  receive) receive_main "$@" ;;
  stamp)   link_stamp ;;
  *) usage; exit "$EXIT_USAGE" ;;
esac
