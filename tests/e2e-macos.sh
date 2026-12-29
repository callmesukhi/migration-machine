#!/bin/bash
#
# tests/e2e-macos.sh - the capture -> verify -> restore -> undo path on a REAL Mac.
#
# Unlike tests/lifecycle.sh this uses the real Homebrew, real `defaults` and real
# hdiutil, so it catches the failures a fake cannot: Homebrew dropping a flag,
# a changed `defaults` or `hdiutil` behaviour, a new macOS release.
#
# !!  It imports preference domains with the real `defaults` (that tool ignores
# !!  $HOME and talks to the logged-in user's preferences daemon), and it can
# !!  restart the Dock and Finder. Run it on a CI runner or a throwaway account,
# !!  not on the Mac you live on. It refuses to start unless it is on CI or you
# !!  set MIGRATE_E2E_REAL=1 to say you understand that.
#
# It never installs packages (the brew phase is only planned, never applied) and
# uses throwaway home folders for every file it writes.
#
set -u

if [ "$(uname)" != "Darwin" ]; then echo "e2e-macos.sh needs macOS"; exit 0; fi
if [ "${CI:-}" != "true" ] && [ "${MIGRATE_E2E_REAL:-}" != "1" ]; then
  echo "Refusing to run: this test changes the real macOS preferences of the current user." >&2
  echo "On a throwaway Mac or account, run it again with MIGRATE_E2E_REAL=1." >&2
  exit 2
fi

REPO="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/mme2e.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT

pass=0; fail=0
ok() { printf 'PASS  %s\n' "$1"; pass=$((pass + 1)); }
no() { printf 'FAIL  %s\n' "$1"; fail=$((fail + 1)); }
check() { local n="$1"; shift; if "$@"; then ok "$n"; else no "$n"; fi; }
rc_in() { local r="$1"; shift; for w in "$@"; do [ "$r" = "$w" ] && return 0; done; return 1; }

OLD="$T/old-home"; NEW="$T/new-home"; DATA="$T/data"; STATE_OLD="$T/state-old"; STATE_NEW="$T/state-new"
mkdir -p "$OLD/.ssh" "$OLD/.config/starship" "$NEW" "$DATA" "$STATE_OLD" "$STATE_NEW"
PASS='Correct-Horse-Battery-9'
TOKEN='ghp_0123456789abcdefghijABCDEFGHIJ012345'

echo 'export EDITOR=vim' > "$OLD/.zshrc"
printf 'export GITHUB_TOKEN=%s\n' "$TOKEN" > "$OLD/.zprofile"
printf '[user]\n\tname = E2E\n' > "$OLD/.gitconfig"
printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nZmFrZQ==\n-----END OPENSSH PRIVATE KEY-----\n' > "$OLD/.ssh/id_ed25519"
chmod 700 "$OLD/.ssh"; chmod 600 "$OLD/.ssh/id_ed25519"
echo 'format = "$all"' > "$OLD/.config/starship.toml"

mig() { # mig HOME STATE args...   (real tools, throwaway home and state)
  local h="$1" s="$2"; shift 2
  HOME="$h" MIGRATION_DATA="$DATA" MIGRATE_STATE_DIR="$s" MIGRATE_UI=cli /bin/bash "$REPO/migrate" "$@"
}

echo "== capture on the 'old' Mac =="
OUT="$(printf '%s\n%s\n' "$PASS" "$PASS" | mig "$OLD" "$STATE_OLD" capture 2>&1)"; RC=$?
printf '%s\n' "$OUT" | tail -15
check "capture finishes (exit 0 or 3)" rc_in "$RC" 0 3
check "real Homebrew produced a Brewfile" test -s "$DATA/manifest/Brewfile"
check "the encrypted bundle is verified" grep -q 'encrypted bundle: ok' "$DATA/manifest/capture-report.txt"
check "the token is nowhere in plaintext" bash -c '! grep -rqF "$2" "$1"' _ "$DATA" "$TOKEN"
check "SHA256SUMS exists" test -f "$DATA/SHA256SUMS"

echo "== verify on the 'new' Mac =="
OUT="$(mig "$NEW" "$STATE_NEW" verify 2>&1)"; RC=$?
printf '%s\n' "$OUT" | tail -12
check "verify has no failures" rc_in "$RC" 0 3

echo "== restore plan, then apply (no package installs) =="
OUT="$(mig "$NEW" "$STATE_NEW" restore --plan 2>&1)"; RC=$?
check "plan finishes (exit 0 or 3)" rc_in "$RC" 0 3
check "plan placed none of the captured files" bash -c '[ ! -e "$1/.zshrc" ] && [ ! -e "$1/.gitconfig" ] && [ ! -e "$1/.ssh/id_ed25519" ] && [ ! -e "$1/.config/starship.toml" ]' _ "$NEW"
# Real Homebrew and npm keep their own cache and logs under $HOME, so those are the only files the plan may leave behind.
STRAY="$(find "$NEW" -type f ! -path "$NEW/Library/Caches/Homebrew/*" ! -path "$NEW/Library/Logs/Homebrew/*" ! -path "$NEW/.npm/*" 2>/dev/null | sed "s#^$NEW/##")"
echo "  files under the new home after the plan: $(find "$NEW" -type f | wc -l | tr -d ' ')"
find "$NEW" -type f 2>/dev/null | sed "s#^$NEW/##" | sed -n '1,8p' | cut -c1-110 | sed 's/^/    /'
[ -z "$STRAY" ] || printf '  written by the plan, outside Homebrew and npm caches:\n%s\n' "$STRAY"
check "plan wrote nothing of its own (Homebrew and npm caches aside)" test -z "$STRAY"
for ph in dotfiles config editors apps macos fonts extras toolchains; do
  OUT="$(mig "$NEW" "$STATE_NEW" restore --yes --only "$ph" 2>&1)"; RC=$?
  check "restore --only $ph (exit 0 or 3)" rc_in "$RC" 0 3
done
check "dotfile restored" grep -q 'EDITOR=vim' "$NEW/.zshrc"
OUT="$(printf '%s\n' "$PASS" | mig "$NEW" "$STATE_NEW" restore --yes --only secrets 2>&1)"; RC=$?
check "secrets restore succeeds" test "$RC" = 0
check "private key restored" grep -q 'BEGIN OPENSSH' "$NEW/.ssh/id_ed25519"
check "private key is mode 600" test "$(ls -l "$NEW/.ssh/id_ed25519" | cut -c1-10)" = "-rw-------"
check "withheld credential file is back" grep -q "$TOKEN" "$NEW/.zprofile"
check "secrets receipt written" test -f "$STATE_NEW/receipts/secrets"

echo "== idempotence =="
OUT="$(mig "$NEW" "$STATE_NEW" restore --plan --only dotfiles 2>&1)"; RC=$?
check "a second plan has nothing left to do" bash -c '! printf "%s\n" "$1" | grep -qE "^  (NEW|CHG) "' _ "$OUT"

echo "== doctor on the 'new' Mac =="
OUT="$(mig "$NEW" "$STATE_NEW" doctor 2>&1)"; RC=$?
printf '%s\n' "$OUT" | tail -25
check "doctor has no failures (exit 0 or 3)" rc_in "$RC" 0 3
check "doctor sees the restored key as private" bash -c 'printf "%s\n" "$1" | grep -q "all mode 600"' _ "$OUT"

echo "== audit on the 'old' Mac (read-only) =="
OUT="$(mig "$OLD" "$STATE_OLD" audit 2>&1)"; RC=$?
check "audit finishes (exit 0 or 3)" rc_in "$RC" 0 3

echo "== undo =="
BEFORE="$(find "$NEW" -type f | LC_ALL=C sort | xargs shasum 2>/dev/null)"
OUT="$(mig "$NEW" "$STATE_NEW" undo --dry-run --all 2>&1)"; RC=$?
check "undo --dry-run finishes (exit 0 or 3)" rc_in "$RC" 0 3
check "undo --dry-run changed nothing" test "$BEFORE" = "$(find "$NEW" -type f | LC_ALL=C sort | xargs shasum 2>/dev/null)"
OUT="$(mig "$NEW" "$STATE_NEW" undo --yes --all 2>&1)"; RC=$?
printf '%s\n' "$OUT" | tail -12
check "undo --all finishes (exit 0 or 3)" rc_in "$RC" 0 3
check "a file the restore added is gone" test ! -e "$NEW/.gitconfig"
check "the restored private key is gone" test ! -e "$NEW/.ssh/id_ed25519"
check "the secrets receipt is cleared" test ! -e "$STATE_NEW/receipts/secrets"
OUT="$(mig "$NEW" "$STATE_NEW" undo --yes 2>&1)"; RC=$?
check "a second undo has nothing left to do (exit 0)" test "$RC" = 0

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
