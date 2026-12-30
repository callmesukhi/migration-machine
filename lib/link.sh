#!/usr/bin/env bash
#
# link.sh - move the data folder to the new Mac over the local network.
#
#   migrate receive   (NEW Mac, start it first) wait for the old Mac, receive the
#                     data folder, check it, and show what restore would do
#   migrate send      (OLD Mac) capture, verify, then send the data folder
#
# Usage:
#   migrate receive [--install] [--no-bonjour] [--port N] [--wait 30m]
#   migrate send    [--to HOST:PORT] [--skip-capture] [--wait 2m]
#
#   --install         install apps and tools while the files arrive: the Command
#                     Line Tools and Homebrew first (your password is asked once,
#                     before anything arrives), then everything in the Brewfile,
#                     which is sent first. Nothing asks for a password after
#                     that; what needs one is left for migrate restore. Leave it
#                     out if the old Mac used MacPorts instead of Homebrew.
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

# ----------------------------------------------------------------------------
# receive --install: install apps and tools while the files arrive.
#
# A worker in the background does two things, in order:
#   1. The Command Line Tools and Homebrew, when missing (admin.sh). Your password is
#      asked once, before the old Mac is paired; after that admin.sh writes to its
#      log instead of the terminal (receive needs it for the codes), and it forgets
#      the password when it is done.
#   2. brew bundle, once that is done and a Brewfile can be used: mm-link asks for
#      it before the rest and hands it over as soon as it is proven to be the old
#      Mac's (see docs/TRANSFER.md), or else the one in the data folder is used once
#      that is checked. It runs without a terminal (mm-link detach), so nothing can
#      ask for a password in the middle; what needs one is left for migrate restore.
# Nothing the worker starts outlives receive: stopping receive stops it.
# ----------------------------------------------------------------------------
INSTALL_PID=""
INSTALL_DIR=""
INSTALL_STEPS=""
ADMIN_LOG=""
BREW_LOG=""
WCHILD=""

# install_worker: runs in the background. Writes $INSTALL_DIR/admin.rc when the admin
# steps end, then $INSTALL_DIR/brew.rc: brew bundle's exit code, nobrew or nobrewfile.
install_worker() {
  local w="$INSTALL_DIR" rc=0 bf=""
  trap 'if [ -n "$WCHILD" ]; then kill -TERM "$WCHILD" 2>/dev/null; wait "$WCHILD"; fi; exit 143' TERM
  if [ -n "$INSTALL_STEPS" ]; then
    # shellcheck disable=SC2086  # fixed step names
    /bin/bash "$LIB_DIR/admin.sh" --quiet-after "$ADMIN_LOG" $INSTALL_STEPS &
    WCHILD=$!; wait "$WCHILD"; rc=$?; WCHILD=""
  fi
  echo "$rc" > "$w/admin.rc"
  while [ -z "$bf" ]; do
    if [ -f "$w/early/manifest/Brewfile" ]; then
      bf="$w/early/manifest/Brewfile"
    elif [ "$(cat "$w/transfer" 2>/dev/null)" = checked ]; then
      [ -f "$MIGRATION_DATA/manifest/Brewfile" ] || { echo nobrewfile > "$w/brew.rc"; exit 0; }
      bf="$MIGRATION_DATA/manifest/Brewfile"
    else
      sleep 1
    fi
  done
  brew_env
  has_cmd brew || { echo nobrew > "$w/brew.rc"; exit 0; }
  # Make sure sudo remembers no password while brew bundle runs.
  /bin/bash "$LIB_DIR/admin.sh" --forget >/dev/null 2>&1
  "$LINK_BIN" detach -- "$(command -v brew)" bundle install --file="$bf" > "$BREW_LOG" 2>&1 &
  WCHILD=$!; wait "$WCHILD"; rc=$?; WCHILD=""
  echo "$rc" > "$w/brew.rc"
}

# install_start TMP: start the worker. When admin steps are needed, wait until the
# password is given (or refused) before the terminal is used for anything else.
install_start() {
  local logs a stamp
  logs="$(state_dir)/logs"
  ensure_private_state
  { mkdir -p "$logs" && chmod 700 "$logs"; } || { fail "cannot create $(tilde "$logs")"; return 1; }
  stamp="$(date +%Y%m%d-%H%M%S)"
  ADMIN_LOG="$logs/receive-$stamp-admin.log"
  BREW_LOG="$logs/receive-$stamp-brew.log"
  rm -f "$ADMIN_LOG" "$BREW_LOG"
  INSTALL_DIR="$1/install"
  mkdir -p "$INSTALL_DIR/early" || { fail "cannot create a temporary folder"; return 1; }
  for a in command-line-tools homebrew; do
    /bin/bash "$LIB_DIR/admin.sh" --check "$a" >/dev/null 2>&1 || INSTALL_STEPS="${INSTALL_STEPS:+$INSTALL_STEPS }$a"
  done
  [ -n "$INSTALL_STEPS" ] || log "The Command Line Tools and Homebrew are already installed, so no password is needed."
  install_worker &
  INSTALL_PID=$!
  [ -n "$INSTALL_STEPS" ] || return 0
  while [ ! -e "$ADMIN_LOG" ] && [ ! -e "$INSTALL_DIR/admin.rc" ] && kill -0 "$INSTALL_PID" 2>/dev/null; do
    sleep 0.2
  done
  if [ -e "$ADMIN_LOG" ]; then
    log ""
    log "They install in the background now, while the files arrive (details: $(tilde "$ADMIN_LOG"))."
  else
    warn "the Command Line Tools and Homebrew were not installed (see above). The files are still received; migrate restore installs them later."
  fi
}

# install_finish: show how the installs are getting on until they end, then report.
install_finish() {
  local a_rc b_rc bf total=0 n last="" tick=0 said=0 failed
  while kill -0 "$INSTALL_PID" 2>/dev/null; do
    if [ ! -e "$INSTALL_DIR/admin.rc" ]; then
      [ "$said" -ge 1 ] || log "Waiting for the Command Line Tools and Homebrew to finish installing (details: $(tilde "$ADMIN_LOG"))..."
      said=1
    elif [ -e "$BREW_LOG" ]; then
      if [ "$said" -lt 2 ]; then
        bf="$INSTALL_DIR/early/manifest/Brewfile"
        [ -f "$bf" ] || bf="$MIGRATION_DATA/manifest/Brewfile"
        total="$(grep -cE '^(tap|brew|cask|mas|vscode|whalebrew) ' "$bf" 2>/dev/null)"
        log "Installing what the Brewfile lists, ${total:-0} entries (details: $(tilde "$BREW_LOG"))..."
        said=2
      fi
      tick=$((tick + 1))
      if [ $((tick % 10)) -eq 0 ]; then
        n="$(grep -cE '^(Using|Installing|Tapping|Upgrading) [^ ]+$' "$BREW_LOG")"
        [ "$n" != "$last" ] && log "  $n of ${total:-0} handled so far"
        last="$n"
      fi
    fi
    sleep 0.5
  done
  wait "$INSTALL_PID" 2>/dev/null
  INSTALL_PID=""
  a_rc="$(cat "$INSTALL_DIR/admin.rc" 2>/dev/null)"
  b_rc="$(cat "$INSTALL_DIR/brew.rc" 2>/dev/null)"
  if [ -n "$INSTALL_STEPS" ] && [ -e "$ADMIN_LOG" ]; then
    if [ "$a_rc" = 0 ]; then
      log "The Command Line Tools and Homebrew are installed."
    else
      warn "not every admin step finished (details: $(tilde "$ADMIN_LOG")). migrate restore tries again."
    fi
  fi
  case "$b_rc" in
    0) log "Everything in the Brewfile is installed." ;;
    nobrewfile) log "The data folder has no Brewfile, so there was nothing to install with Homebrew." ;;
    nobrew) warn "Homebrew is not installed, so nothing from the Brewfile was installed. migrate restore installs it." ;;
    "") warn "the installs did not finish. migrate restore installs what is missing." ;;
    *)
      failed="$(sed -n 's/^Installing \(.*\) has failed!$/\1/p' "$BREW_LOG" 2>/dev/null | head -n 6 | LC_ALL=C tr -cd '[:print:]\n' | tr '\n' ',' | sed 's/,$//; s/,/, /g')"
      warn "brew bundle did not install everything${failed:+ (not installed: $failed)}. Anything that needs your password is left out on purpose. migrate restore installs the rest (details: $(tilde "$BREW_LOG"))." ;;
  esac
}

# install_stop: on the way out, stop the worker and what it runs.
install_stop() {
  local i=0
  [ -n "$INSTALL_PID" ] || return 0
  if kill -0 "$INSTALL_PID" 2>/dev/null; then
    kill -TERM "$INSTALL_PID" 2>/dev/null
    while kill -0 "$INSTALL_PID" 2>/dev/null && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
    if kill -0 "$INSTALL_PID" 2>/dev/null; then
      hint "An install that had already started finishes on its own first (an installer is not stopped half-way); your password is forgotten when it ends."
    else
      wait "$INSTALL_PID" 2>/dev/null
    fi
    hint "The background installs were stopped too. What they finished stays installed; migrate restore installs the rest."
  fi
  INSTALL_PID=""
}

receive_main() {
  local port="" nobonjour=0 wait="" install=0 rc=0 tmp fp next n=0 total=3
  local args=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --install)    install=1 ;;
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
  trap 'install_stop; cleanup_all' EXIT
  make_private_tmp tmp miglink || { fail "cannot create a temporary folder"; exit "$EXIT_FAIL"; }

  if [ "$install" = "1" ]; then
    total=5; n=1
    section "Step 1 of $total: start installing the Command Line Tools and Homebrew"
    install_start "$tmp" || exit "$EXIT_FAIL"
  fi
  n=$((n + 1))
  section "Step $n of $total: receive the data folder from the old Mac"
  args=(receive --dir "$MIGRATION_DATA" --name "$(mac_name)" --fingerprint-out "$tmp/fingerprint")
  [ "$install" = "1" ] && args+=(--early "$INSTALL_DIR/early" --first manifest/Brewfile)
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
  n=$((n + 1))
  section "Step $n of $total: check what arrived"
  rc=0
  MIGRATE_NO_NEXT=1 /bin/bash "$LIB_DIR/verify.sh" --fingerprint "$fp" || rc=$?
  if [ "$rc" -eq "$EXIT_FAIL" ] || [ "$rc" -eq "$EXIT_USAGE" ]; then
    fail "what arrived did not pass its check. Do not restore from it; run receive and send again."
    exit "$EXIT_FAIL"
  fi
  next="migrate $(data_flag)restore"
  if [ "$install" = "1" ]; then
    echo checked > "$INSTALL_DIR/transfer"
    n=$((n + 1))
    section "Step $n of $total: finish installing the apps and tools"
    install_finish
    n=$((n + 1))
    section "Step $n of $total: preview the rest of the restore (this step changes nothing)"
  else
    section "Step 3 of 3: preview the restore (nothing is changed yet)"
  fi
  MIGRATE_VERIFIED=1 /bin/bash "$LIB_DIR/restore.sh" --plan || true
  section "Next"
  log "The data folder is here and checked. Read the plan above, then run:"
  log "  $next"
  log "and after it, for the steps only you can do (app permissions, sign-ins):"
  log "  migrate $(data_flag)finish"
  if [ "$rc" -eq "$EXIT_WARN" ] || [ "$N_WARN" -gt 0 ]; then exit "$EXIT_WARN"; fi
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
