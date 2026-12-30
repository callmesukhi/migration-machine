#!/usr/bin/env bash
#
# helper.sh - find (or build) bin/mm-link, the Go helper behind send, receive and
# scan. Sourced after common.sh and integrity.sh; sets LINK_BIN.
#
# shellcheck disable=SC2034  # LINK_BIN is read by the script that sources this
LINK_PROTOCOL=1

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
    fail "the helper $bin is missing, and so is its source (link/). Reinstall migration-machine."
    return 1
  fi
  if ! has_cmd go; then
    fail "the helper (bin/mm-link) is not built, and Go is not installed to build it."
    hint "  Install Go (brew install go) and run this again, or use a migration-machine release, which includes it."
    return 1
  fi
  log "Building the helper bin/mm-link (once; this takes a few seconds)..."
  mkdir -p "$MIGRATE_ROOT/bin" || { fail "cannot create $MIGRATE_ROOT/bin"; return 1; }
  if ! out="$(cd "$MIGRATE_ROOT/link" && GOTOOLCHAIN=local CGO_ENABLED=0 GOFLAGS=-mod=readonly \
      go build -trimpath -o "$bin.tmp" . 2>&1)"; then
    rm -f "$bin.tmp"
    fail "could not build the helper:"
    printf '%s\n' "$out" | sed 's/^/  /' >&2
    hint "  It needs Go 1.25 or newer (go version shows yours; brew upgrade go updates it)."
    return 1
  fi
  mv -f "$bin.tmp" "$bin" && printf '%s\n' "$stamp" > "$bin.src" || { fail "cannot install $bin"; return 1; }
  link_ok "$bin" || { fail "the helper that was just built does not work: $bin"; return 1; }
  LINK_BIN="$bin"
}
