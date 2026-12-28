#!/usr/bin/env bash
#
# tests/lifecycle.sh - hermetic capture -> restore lifecycle tests.
#
# Every test runs in a throwaway home with fake `brew`, `defaults`, `killall` and
# `code` first on PATH (tests/fixtures/fakebin). That matters: the real `defaults`
# talks to the logged-in user's preferences daemon and ignores $HOME, so a test
# that reached it would change the real Mac's settings. Nothing here may touch the
# real Homebrew, nvm, npm or preferences.
#
# The encrypted-bundle tests need macOS (hdiutil) and are skipped elsewhere.
#
set -u

SOURCE="${BASH_SOURCE[0]}"
REPO="$(cd -P "$(dirname "$SOURCE")/.." && pwd)"
FAKEBIN="$REPO/tests/fixtures/fakebin"
FAKENVM="$REPO/tests/fixtures/fake-nvm.sh"
MAC=0; [ "$(uname)" = "Darwin" ] && MAC=1

pass=0
fail=0
ok() { printf 'PASS  %s\n' "$1"; pass=$((pass + 1)); }
no() { printf 'FAIL  %s\n' "$1"; fail=$((fail + 1)); }
skip() { printf 'SKIP  %s\n' "$1"; }
# check NAME CONDITION-COMMAND...
check() { local n="$1"; shift; if "$@"; then ok "$n"; else no "$n"; fi; }
rc_is() { [ "$RC" = "$1" ]; }
out_has() { printf '%s\n' "$OUT" | grep -qF -- "$1"; }
out_lacks() { ! printf '%s\n' "$OUT" | grep -qF -- "$1"; }
exists() { [ -e "$1" ] || [ -L "$1" ]; }
absent() { ! exists "$1"; }
mode_is() { [ "$(ls -ld "$1" | cut -c1-10)" = "$2" ]; }
file_has() { grep -qF -- "$2" "$1" 2>/dev/null; }

T="$(mktemp -d "${TMPDIR:-/tmp}/mmlife.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
ln -s "$BASH" "$T/bin/bash"   # sub-scripts that say "env bash" get the bash under test

SB="" H="" D="" S="" P="" TM="" FL="" CS=""
XENV=()
sandbox() {
  SB="$T/$1"; H="$SB/home"; D="$SB/data"; S="$SB/state"; P="$SB/prefs"; TM="$SB/tmp"
  FL="$SB/fake.log"; CS="$SB/code-extensions.txt"
  rm -rf "$SB"; mkdir -p "$H" "$D" "$S" "$P" "$TM"; : > "$FL"
  XENV=()
}

# mig ARGS...: run ./migrate in the sandbox with a scrubbed environment.
mig() {
  env -i HOME="$H" TMPDIR="$TM" LC_ALL=C SHELL=/bin/zsh \
    PATH="$FAKEBIN:$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    MIGRATION_DATA="$D" MIGRATE_STATE_DIR="$S" MIGRATE_BREW_PATHS="" MIGRATE_UI=cli \
    FAKE_PREFS="$P" FAKE_LOG="$FL" FAKE_CODE_STATE="$CS" \
    ${XENV[@]+"${XENV[@]}"} "$BASH" "$REPO/migrate" "$@"
}
# run PASSINPUT ARGS...: feed PASSINPUT on stdin, set OUT and RC.
run() {
  local input="$1"; shift
  OUT="$(printf '%b' "$input" | mig "$@" 2>&1)"; RC=$?
}

PASS1='Correct-Horse-Battery-9'
GOODIN="$PASS1\n$PASS1\n"
FAKE_TOKEN='ghp_0123456789abcdefghijABCDEFGHIJ012345'

seed_home() {
  mkdir -p "$H/.ssh" "$H/.config/starship" "$H/.nvm/versions/node/v20.1.0" "$H/.nvm/alias" \
           "$H/Library/Application Support/Code/User" "$H/.cargo"
  echo 'export EDITOR=vim' > "$H/.zshrc"
  printf '[user]\n\tname = Test User\n' > "$H/.gitconfig"
  printf 'Host *\n  ServerAliveInterval 60\n' > "$H/.ssh/config"
  printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nZmFrZWtleQ==\n-----END OPENSSH PRIVATE KEY-----\n' > "$H/.ssh/id_ed25519"
  echo 'ssh-ed25519 AAAAfakepub test@example' > "$H/.ssh/id_ed25519.pub"
  chmod 700 "$H/.ssh"; chmod 600 "$H/.ssh/id_ed25519"
  echo 'format = "$all"' > "$H/.config/starship.toml"
  echo '{"editor.fontSize": 14}' > "$H/Library/Application Support/Code/User/settings.json"
  printf '[build]\njobs = 4\n' > "$H/.cargo/config.toml"
  echo "20" > "$H/.nvm/alias/default"
  printf '<?xml version="1.0"?><plist version="1.0"><dict><key>autohide</key><true/><key>tilesize</key><integer>48</integer></dict></plist>\n' > "$P/com.apple.dock.plist"
  : > "$CS"; echo 'ms-python.python' >> "$CS"
}
seed_token() { printf 'export GITHUB_TOKEN=%s\n' "$FAKE_TOKEN" > "$H/.zprofile"; }

# Snapshot a tree (paths and checksums) to prove a command changed nothing.
snap() { (cd "$1" && find . -type f -o -type l | LC_ALL=C sort | while IFS= read -r f; do printf '%s %s\n' "$f" "$(cksum < "$f" 2>/dev/null)"; done); }

# The restore tests edit the captured folder on purpose; re-seal it so only the
# integrity tests below see a "tampered" folder.
reseal() { ( . "$REPO/lib/integrity.sh"; integrity_write "$D" ); }

newhome_for_restore() {   # a fresh "new Mac" that shares the captured data folder
  H="$SB/newhome"; P="$SB/newprefs"; S="$SB/newstate"; TM="$SB/newtmp"
  rm -rf "$H" "$P" "$S" "$TM"; mkdir -p "$H" "$P" "$S" "$TM"
  : > "$CS"
}

printf '== capture ==\n'

# --- C1: the brew `--describe` regression -----------------------------------
sandbox c1; seed_home; XENV=(CAPTURE_SECRETS=0)
run "" capture
check "C1 capture finishes" test "$RC" -ne 1
check "C1 Brewfile is captured" file_has "$D/manifest/Brewfile" 'brew "jq"'
check "C1 brew was never called with --describe" bash -c '! grep -q -- --describe "$1"' _ "$FL"
check "C1 no staging folder left behind" bash -c 'ls "$1"/migcap.* >/dev/null 2>&1 && exit 1 || exit 0' _ "$TM"

# --- C2/C3: Brewfile fallback and honest failure ----------------------------
sandbox c2; seed_home; XENV=(CAPTURE_SECRETS=0 FAKE_BREW_DUMP_FAIL=1)
run "" capture
check "C2 fallback Brewfile is built when dump fails" file_has "$D/manifest/Brewfile" 'cask "iterm2"'
check "C2 the fallback is reported as a warning (exit 3)" rc_is 3

sandbox c3; seed_home; XENV=(CAPTURE_SECRETS=0 FAKE_BREW_ALL_FAIL=1)
run "" capture
check "C3 total package-list failure exits 1, not 0" rc_is 1
check "C3 the failure is spelled out" out_has "package list NOT captured"

# --- C4: credentials never land in plaintext --------------------------------
sandbox c4; seed_home; seed_token; XENV=(CAPTURE_SECRETS=0)
run "" capture
check "C4 token file is not stored in plaintext" bash -c '! grep -rqF "$2" "$1"' _ "$D" "$FAKE_TOKEN"
check "C4 the user is told the file was left out" out_has ".zprofile"
check "C4 a withheld file means exit 3, not 0" rc_is 3

# --- C5: scan can be turned off (explicit opt-out) --------------------------
sandbox c5; seed_home; seed_token; XENV=(CAPTURE_SECRETS=0 CAPTURE_SCAN=0)
run "" capture
check "C5 CAPTURE_SCAN=0 stores the file as asked" file_has "$D/payload/dotfiles/.zprofile" "$FAKE_TOKEN"

# --- C6: extras, and path safety --------------------------------------------
sandbox c6; seed_home; XENV=(CAPTURE_SECRETS=0)
# shellcheck disable=SC2088  # the literal "~" is the input under test
printf '%s\n' '~/.cargo/config.toml' '../../etc/hosts' '/etc/hosts' > "$D/capture-extra-paths.txt"
run "" capture
check "C6 build-tool config is captured as an extra" exists "$D/payload/extra/.cargo/config.toml"
check "C6 a path outside the home folder is refused" absent "$D/payload/extra/etc/hosts"

# --- C7: preferences, extension list, toolchains ----------------------------
sandbox c7; seed_home; XENV=(CAPTURE_SECRETS=0)
run "" capture
check "C7 non-empty preference domain is captured" exists "$D/manifest/macos-defaults/com.apple.dock.plist"
check "C7 empty domains are not counted" absent "$D/manifest/macos-defaults/com.apple.finder.plist"
check "C7 nvm versions are read from its folder" file_has "$D/manifest/toolchains/nvm-node.txt" "20.1.0"
check "C7 capture report is written" file_has "$D/manifest/capture-report.txt" "encrypted bundle: none"

# --- C8..: encrypted bundle (macOS only) ------------------------------------
if [ "$MAC" = 1 ]; then
  sandbox c8; seed_home; seed_token
  run "$GOODIN" capture
  check "C8 capture with a passphrase finishes with warnings (exit 3)" rc_is 3
  check "C8 the encrypted bundle exists" exists "$D/secrets/secrets.dmg"
  check "C8 the bundle is encrypted" bash -c 'hdiutil isencrypted "$1" 2>&1 | grep -q "encrypted: YES"' _ "$D/secrets/secrets.dmg"
  check "C8 token appears nowhere in plaintext" bash -c '! grep -rqF "$2" "$1"' _ "$D" "$FAKE_TOKEN"
  check "C8 private key appears nowhere in plaintext" bash -c '! grep -rqF "BEGIN OPENSSH" "$1"' _ "$D"
  check "C8 the passphrase was never written to disk" bash -c '! grep -rqF "$2" "$1"' _ "$D" "$PASS1"
  check "C8 no staging folder or mount is left behind" bash -c 'ls "$1"/migcap.* "$1"/migmnt.* >/dev/null 2>&1 && exit 1; mount | grep -q migmnt && exit 1; exit 0' _ "$TM"
  check "C8 the report says the bundle was verified" file_has "$D/manifest/capture-report.txt" "encrypted bundle: ok"

  sandbox c9; seed_home
  run "$PASS1\nsomething-else-entirely\n$PASS1\nnope\n$PASS1\nstill-no\n" capture
  check "C9 mismatched passphrases exit 1" rc_is 1
  check "C9 no bundle is published after a failure" absent "$D/secrets/secrets.dmg"

  sandbox c10; seed_home
  run "password\npassword\nabc\nabc\n12345678\n12345678\n" capture
  check "C10 weak passphrases are refused (exit 1)" rc_is 1
  check "C10 the reason is shown" out_has "too weak"

  if command -v python3 >/dev/null 2>&1; then
    sandbox c11; seed_home
    ( env -i HOME="$H" TMPDIR="$TM" LC_ALL=C PATH="$FAKEBIN:$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
        MIGRATION_DATA="$D" MIGRATE_STATE_DIR="$S" MIGRATE_BREW_PATHS="" FAKE_PREFS="$P" FAKE_LOG="$FL" \
        python3 - "$BASH" "$REPO/migrate" <<'PY'
import os, select, signal, subprocess, sys, time
p = subprocess.Popen([sys.argv[1], sys.argv[2], "capture"], stdin=subprocess.PIPE,
                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True,
                     # a shell that started us in the background leaves SIGINT ignored
                     preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL))
seen = b""
deadline = time.time() + 90
while time.time() < deadline and b"Passphrase for the encrypted bundle" not in seen:
    ready, _, _ = select.select([p.stdout], [], [], 1)
    if ready:
        chunk = os.read(p.stdout.fileno(), 4096)
        if not chunk:
            break
        seen += chunk
if b"Passphrase for the encrypted bundle" not in seen:
    os.killpg(p.pid, signal.SIGKILL); sys.exit(98)
os.killpg(p.pid, signal.SIGINT)   # it is now waiting at the passphrase prompt
try:
    p.wait(timeout=20)
except subprocess.TimeoutExpired:
    os.killpg(p.pid, signal.SIGKILL); sys.exit(99)
sys.exit(p.returncode)
PY
    ); RC=$?
    check "C11 Ctrl-C at the passphrase prompt exits 130" rc_is 130
    check "C11 Ctrl-C leaves no staging folder" bash -c 'ls "$1"/migcap.* >/dev/null 2>&1 && exit 1 || exit 0' _ "$TM"
    check "C11 Ctrl-C publishes nothing" absent "$D/payload"
  else
    skip "C11 Ctrl-C test needs python3"
  fi
else
  skip "C8-C11 encrypted bundle tests need macOS (hdiutil)"
fi

printf '\n== restore ==\n'

# A capture shared by the restore tests (no bundle, token left out).
sandbox r; seed_home; XENV=(CAPTURE_SECRETS=0)
run "" capture
newhome_for_restore
echo 'old content' > "$H/.zshrc"
mkdir -p "$H/Library/Application Support/Code/User"
echo '{"old": true}' > "$H/Library/Application Support/Code/User/settings.json"
printf '%s\n' "ms-python.python" "bad.broken-extension" > "$D/manifest/code-extensions.txt"
reseal

before="$(snap "$H")"; prefs_before="$(snap "$P")"
run "" restore --plan
check "R1 plan reports the missing nvm as a finding (exit 3)" rc_is 3
check "R1 plan lists a changed file with its line counts" out_has "CHG"
check "R1 plan lists new files" out_has "NEW"
check "R1 plan changes no files" test "$before" = "$(snap "$H")"
check "R1 plan changes no preferences" test "$prefs_before" = "$(snap "$P")"
check "R1 plan creates no state, backups or journal" bash -c '[ -z "$(ls -A "$1")" ]' _ "$S"
check "R1 plan never ran an install" bash -c '! grep -qE "bundle install|--install-extension|killall" "$1"' _ "$FL"

run "" restore --yes
check "R2 restore with a failing extension exits 3 (warning, not silent)" rc_is 3
check "R2 the failing extension is named" out_has "bad.broken-extension"
check "R2 new dotfile is placed" file_has "$H/.gitconfig" "Test User"
check "R2 changed file is overwritten" file_has "$H/.zshrc" "EDITOR=vim"
run_dir="$(ls -d "$S"/restores/restore-* 2>/dev/null | head -1)"
check "R2 the old file is backed up on this Mac" file_has "$run_dir/backup/.zshrc" "old content"
check "R2 the backup lives outside the data folder" bash -c '! find "$1" -name "old content" | grep -q .' _ "$D"
check "R2 the journal records the change" file_has "$run_dir/journal.tsv" "$H/.zshrc"
check "R2 preferences were imported through the fake defaults" exists "$P/com.apple.dock.plist"
check "R2 the Dock restart used the fake killall" file_has "$FL" "killall Dock"
check "R2 the missing extension install was attempted" file_has "$FL" "--install-extension ms-python.python"

nruns_before="$(ls "$S/restores" | wc -l | tr -d ' ')"
run "" restore --yes --only dotfiles
check "R3 a second run changes nothing and says so" rc_is 0
check "R3 a no-op run creates no new run folder" test "$nruns_before" = "$(ls "$S/restores" | wc -l | tr -d ' ')"

# R4: --diff hides anything that looks like a credential.
sandbox r4; seed_home; seed_token; XENV=(CAPTURE_SECRETS=0 CAPTURE_SCAN=0)
run "" capture
newhome_for_restore
printf 'export GITHUB_TOKEN=%s\nexport OTHER=1\n' 'ghp_zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz' > "$H/.zprofile"
run "" restore --plan --diff
check "R4 --diff does not print credential-bearing lines" out_lacks "$FAKE_TOKEN"
check "R4 --diff says it hid the diff" out_has "diff hidden"
check "R4 --diff does not print the existing credential either" out_lacks "ghp_zzzz"

# R5: honest failures.
sandbox r5; seed_home; XENV=(CAPTURE_SECRETS=0)
run "" capture
newhome_for_restore
rm -f "$D/manifest/Brewfile"; reseal
run "" restore --yes --only brew
check "R5 a missing Brewfile is an error when Homebrew was captured" rc_is 1

sandbox r6; seed_home; XENV=(CAPTURE_SECRETS=0)
run "" capture
newhome_for_restore
XENV=(FAKE_BREW_INSTALL_FAIL=1)
run "" restore --yes --only brew
check "R6 a failed brew bundle install exits 1" rc_is 1
check "R6 the failure says what to do" out_has "migrate restore --only brew"

# R7: toolchains through a fake nvm, and a missing nvm.
sandbox r7; seed_home; XENV=(CAPTURE_SECRETS=0)
run "" capture
newhome_for_restore
run "" restore --yes --only toolchains
check "R7 node captured but nvm missing is a warning (exit 3)" rc_is 3
check "R7 the next step is named" out_has "Install nvm"
cp "$FAKENVM" "$H/.nvm/nvm.sh" 2>/dev/null || { mkdir -p "$H/.nvm" && cp "$FAKENVM" "$H/.nvm/nvm.sh"; }
run "" restore --yes --only toolchains
check "R7 with nvm present the node version is installed" file_has "$FL" "nvm install 20.1.0"
check "R7 and the default alias is restored" file_has "$FL" "nvm alias default 20"
check "R7 toolchains finish cleanly" rc_is 0

# R8: bad usage.
run "" restore --only nonsense
check "R8 an unknown phase is a usage error (exit 2)" rc_is 2

if [ "$MAC" = 1 ]; then
  printf '\n== secrets round trip (macOS) ==\n'
  sandbox s1; seed_home; seed_token
  run "$GOODIN" capture
  newhome_for_restore
  run "wrong-passphrase-1\nwrong-passphrase-2\nwrong-passphrase-3\n" restore --yes --only secrets
  check "S1 a wrong passphrase exits 1" rc_is 1
  check "S1 no key was written" absent "$H/.ssh/id_ed25519"
  check "S1 no receipt after a failure" absent "$S/receipts/secrets"
  check "S1 no mount or temp folder left behind" bash -c 'ls "$1"/migmnt.* >/dev/null 2>&1 && exit 1; mount | grep -q migmnt && exit 1; exit 0' _ "$TM"

  echo 'pre-existing' > "$H/.zprofile"
  run "$PASS1\n" restore --yes --only secrets
  check "S2 the right passphrase succeeds" rc_is 0
  check "S2 the key is restored" file_has "$H/.ssh/id_ed25519" "BEGIN OPENSSH"
  check "S2 the key is private (600)" mode_is "$H/.ssh/id_ed25519" "-rw-------"
  check "S2 ~/.ssh is private (700)" mode_is "$H/.ssh" "drwx------"
  check "S2 a withheld credential file is restored from the bundle" file_has "$H/.zprofile" "$FAKE_TOKEN"
  check "S2 the file it replaced was backed up" file_has "$(ls -d "$S"/restores/restore-*/backup | head -1)/.zprofile" "pre-existing"
  check "S2 the receipt is written" exists "$S/receipts/secrets"

  # A key that was already on the machine must not make the step look done.
  sandbox s3; mkdir -p "$H/.ssh"; echo "k" > "$H/.ssh/id_rsa"
  check "S3 an unrelated ~/.ssh/id_* does not count as restored" bash -c '! test -f "$1/receipts/secrets"' _ "$S"
else
  skip "S1-S3 secrets round trip needs macOS (hdiutil)"
fi

printf '\n== integrity (verify, tamper, fingerprint) ==\n'

# A capture with no credentials, then helpers to damage it in different ways.
fresh_capture() { sandbox "$1"; seed_home; XENV=(CAPTURE_SECRETS=0); run "" capture; }

fresh_capture v1
check "V1 capture writes SHA256SUMS" exists "$D/SHA256SUMS"
check "V1 SHA256SUMS lists payload and manifest files" bash -c 'grep -q "  payload/dotfiles/.zshrc$" "$1" && grep -q "  manifest/Brewfile$" "$1"' _ "$D/SHA256SUMS"
check "V1 a finished capture leaves no in-progress marker" absent "$D/.capture-in-progress"
check "V1 capture prints the folder fingerprint" out_has "Fingerprint: "
FP="$(cut -c1-16 <<EOF
$(cd "$D" && { shasum -a 256 SHA256SUMS 2>/dev/null || sha256sum SHA256SUMS; })
EOF
)"
check "V1 the printed fingerprint is the hash of SHA256SUMS" out_has "Fingerprint: $FP"
check "V1 the checksum list verifies independently with shasum" bash -c 'cd "$1" && grep -v "^[0-9a-f]*  .*\\.dmg$" SHA256SUMS | { shasum -a 256 -c - 2>/dev/null || sha256sum -c - 2>/dev/null; } >/dev/null' _ "$D"

run "" verify
check "V2 verify of an intact folder has no failures" out_has "0 failure(s)"
check "V2 verify of an intact folder exits 0 or 3, never 1" bash -c '[ "$1" = 0 ] || [ "$1" = 3 ]' _ "$RC"
check "V2 verify changes nothing in the data folder" bash -c '[ -z "$(cd "$1" && find . -newer SHA256SUMS -type f ! -path "./logs/*" | head -1)" ]' _ "$D"

# Tampered file
echo 'export EVIL=1' >> "$D/payload/dotfiles/.zshrc"
run "" verify
check "V3 a changed file fails verify (exit 1)" rc_is 1
check "V3 the changed file is named" out_has "changed: payload/dotfiles/.zshrc"
newhome_for_restore
run "" restore --yes
check "V3 restore refuses a tampered folder (exit 1)" rc_is 1
check "V3 restore says nothing was restored" out_has "Nothing was restored"
check "V3 restore placed no files" test -z "$(find "$H" -type f | head -1)"
run "" restore --plan
check "V3 even --plan refuses a tampered folder" rc_is 1
run "" restore --yes --only dotfiles --skip-verify
check "V3 --skip-verify is honoured but warned about (exit 3)" rc_is 3
check "V3 --skip-verify says it skipped the check" out_has "NOT checked"

# Missing, extra and swapped-for-symlink files
fresh_capture v4
rm -f "$D/payload/dotfiles/.gitconfig"
run "" verify
check "V4 a missing file fails verify" rc_is 1
check "V4 the missing file is named" out_has "missing: payload/dotfiles/.gitconfig"

fresh_capture v5
mkdir -p "$D/payload/extra/.ssh"; echo 'ssh-rsa AAAA attacker' > "$D/payload/extra/.ssh/authorized_keys"
run "" verify
check "V5 a file added after capture fails verify" rc_is 1
check "V5 the added file is named" out_has "extra: payload/extra/.ssh/authorized_keys"
newhome_for_restore
run "" restore --yes --only extras
check "V5 restore does not place the added file" absent "$H/.ssh/authorized_keys"

fresh_capture v6
rm -f "$D/payload/dotfiles/.gitconfig"; ln -s /etc/hosts "$D/payload/dotfiles/.gitconfig"
run "" verify
check "V6 a file swapped for a symlink fails verify" rc_is 1

# Unfinished capture and older captures
fresh_capture v7
date > "$D/.capture-in-progress"
run "" verify
check "V7 an unfinished capture fails verify" rc_is 1
check "V7 the reason is given" out_has "never finished"
newhome_for_restore
run "" restore --yes
check "V7 restore refuses an unfinished capture" rc_is 1
check "V7 nothing was placed" test -z "$(find "$H" -type f | head -1)"

fresh_capture v8
rm -f "$D/SHA256SUMS"
run "" verify
check "V8 a folder from an older capture warns (exit 3)" rc_is 3
check "V8 the warning says why" out_has "no SHA256SUMS"
newhome_for_restore
run "" restore --yes --only dotfiles
check "V8 restore still works but warns (exit 3)" rc_is 3
check "V8 and places the file" file_has "$H/.gitconfig" "Test User"

# Fingerprint
fresh_capture v9
FP9="$(printf '%s' "$OUT" | sed -n 's/^Fingerprint: \([0-9a-f]*\).*/\1/p')"
run "" verify --fingerprint "$FP9"
check "V9 verify accepts the fingerprint capture printed" out_has "fingerprint matches"
run "" verify --fingerprint deadbeefdeadbeef
check "V9 verify rejects a different fingerprint (exit 1)" rc_is 1
newhome_for_restore
run "" restore --yes --only dotfiles --fingerprint deadbeefdeadbeef
check "V9 restore rejects a different fingerprint (exit 1)" rc_is 1
run "" restore --yes --only dotfiles --fingerprint "$FP9"
check "V9 restore with the right fingerprint exits 0" rc_is 0

# Credentials found in plaintext (scan was off) are reported by verify
sandbox v10; seed_home; seed_token; XENV=(CAPTURE_SECRETS=0 CAPTURE_SCAN=0)
run "" capture
run "" verify
check "V10 verify reports a credential sitting in plaintext (exit 3)" rc_is 3
check "V10 it names the file but never prints the secret" bash -c 'printf "%s\n" "$1" | grep -q "payload/dotfiles/.zprofile" && ! printf "%s\n" "$1" | grep -qF "$2"' _ "$OUT" "$FAKE_TOKEN"

# provision checks the folder once, then tells its steps not to repeat it
fresh_capture v11
printf '%s\n' '{"name":"t","config":{},"steps":[{"id":"rec","title":"Rec","run":"tests/fixtures/steps/record_env.sh","validation":"","required":false}]}' > "$D/prov.json"
mkdir -p "$SB/markers"
XENV=(MARKER_DIR="$SB/markers")
run "" provision -m "$D/prov.json" --ui cli
check "V11 provision on an intact folder runs (exit 0)" rc_is 0
check "V11 steps are told the folder was already verified" file_has "$SB/markers/verified" "1"
echo tamper >> "$D/payload/dotfiles/.zshrc"; rm -f "$SB/markers/verified"
run "" provision -m "$D/prov.json" --ui cli
check "V11 provision refuses a tampered folder (exit 1)" rc_is 1
check "V11 provision ran no step" absent "$SB/markers/verified"
run "" provision -m "$D/prov.json" --ui cli --skip-verify
check "V11 provision --skip-verify goes ahead" rc_is 0
check "V11 and warns that it skipped the check" out_has "NOT checked"

# verify --secrets proves the passphrase still opens the bundle (macOS)
if [ "$MAC" = 1 ]; then
  sandbox v12; seed_home
  run "$GOODIN" capture
  run "$PASS1\n" verify --secrets
  check "V12 verify --secrets opens the bundle with the right passphrase" out_has "passphrase opened the bundle"
  run "wrong-1\nwrong-2\nwrong-3\n" verify --secrets
  check "V12 a wrong passphrase fails verify (exit 1)" rc_is 1
  check "V12 no mount or temp folder left behind" bash -c 'ls "$1"/migmnt.* >/dev/null 2>&1 && exit 1; mount | grep -q migmnt && exit 1; exit 0' _ "$TM"
  rm -f "$D/secrets/secrets.dmg"; reseal
  run "" verify
  check "V12 a missing bundle fails verify when capture made one" rc_is 1
else
  skip "V12 verify --secrets needs macOS (hdiutil)"
fi

printf '\n== manifests ==\n'
for m in example-homebrew example-macports; do
  check "M1 $m validates secrets by receipt, not by ~/.ssh/id_*" \
    grep -qF 'receipts/secrets' "$REPO/manifests/$m.json"
  check "M1 $m lists the toolchains step" grep -qF '"steps/toolchains.sh"' "$REPO/manifests/$m.json"
done

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
