#!/usr/bin/env bash
# Sourced after common.sh. Never edit the checksummed Brewfile on the new Mac.
: "${MIGRATE_ROOT:=$(cd "$LIB_DIR/.." && pwd)}"
# shellcheck source=integrity.sh
. "$LIB_DIR/integrity.sh"
# shellcheck source=helper.sh
. "$LIB_DIR/helper.sh"

brew_apps() {
  find_link >&2 || return 1
  "$LINK_BIN" brew-apps --apps "${MIGRATE_APP_DIRS:-/Applications:$HOME/Applications}" "$@"
}

record_brew_apps() {
  local file="$1" room
  [ -f "$file" ] && grep -Eq '^[[:space:]]*(cask|mas)[[:space:]]' "$file" || return 0
  if ! room="$(brew --caskroom 2>/dev/null)"; then
    fail "could not locate Homebrew's Caskroom to identify installed apps"
    return 1
  fi
  if [ ! -d "$room" ] && ! grep -Eq '^[[:space:]]*mas[[:space:]]' "$file"; then return 0; fi
  if ! brew_apps --mode record --file "$file" --caskroom "$room" > "$file.tmp" ||
     ! mv "$file.tmp" "$file"; then
    rm -f "$file.tmp"
    fail "could not record installed app identities; check access to Applications and retry capture"
    return 1
  fi
}

# Sets BREW_FILE, using the caller's private work folder in the receive worker.
prepare_brewfile() {
  local work="${2:-}"
  BREW_FILE="$1"
  local rc=0
  grep -q '^# migration-machine-apps-v1 ' "$1" || rc=$?
  if [ "$rc" = 1 ]; then return 0; fi
  if [ "$rc" != 0 ]; then fail "could not read the Brewfile"; return 1; fi
  if [ -z "$work" ]; then
    make_private_tmp work migbrew || { fail "cannot create a private Brewfile folder"; return 1; }
  fi
  BREW_FILE="$work/Brewfile"
  if ! brew_apps --mode filter --file "$1" > "$BREW_FILE"; then
    fail "could not check installed apps; Homebrew will not run with an unchecked list"
    return 1
  fi
}

brewfile_empty() {
  ! grep -Eq '^[[:space:]]*[^[:space:]#]' "$BREW_FILE"
}
