#!/usr/bin/env bash
#
# tests/lifecycle.sh - hermetic capture -> restore -> audit -> doctor -> undo lifecycle tests.
#
# Every test runs in a throwaway home with fake `brew`, `defaults`, `killall`,
# `code`, `crontab` and `pyenv` first on PATH (tests/fixtures/fakebin). That
# matters: the real `defaults`
# talks to the logged-in user's preferences daemon and ignores $HOME, so a test
# that reached it would change the real Mac's settings. Nothing here may touch the
# real Homebrew, nvm, npm or preferences.
#
# The admin steps (lib/admin.sh) see a fake system folder, $SB/sys, instead of "/",
# and a fake sudo that never runs anything as root: it refuses any path outside the
# sandbox, and it logs every call, so the tests can count password prompts.
#
# The encrypted-bundle tests need macOS (hdiutil) and are skipped elsewhere.
#
# shellcheck disable=SC2088  # a literal "~" in expected output is the point of those checks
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
sha_of() { if command -v shasum >/dev/null 2>&1; then shasum -a 256 < "$1"; else sha256sum < "$1"; fi | awk '{print $1}'; }

T="$(mktemp -d "${TMPDIR:-/tmp}/mmlife.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
ln -s "$BASH" "$T/bin/bash"   # sub-scripts that say "env bash" get the bash under test
TEST_LINK_BIN=""
if command -v go >/dev/null; then
  (cd "$REPO/link" && go build -o "$T/mm-link" .) || exit 1
  TEST_LINK_BIN="$T/mm-link"
fi

SB="" H="" D="" S="" P="" TM="" FL="" CS="" SYS=""
XENV=()
HOSTS_DEFAULT='##\n# Host Database\n##\n127.0.0.1\tlocalhost\n255.255.255.255\tbroadcasthost\n::1             localhost\n'
PAM_SUDO='# sudo: auth account password session\nauth       include        sudo_local\nauth       sufficient     pam_smartcard.so\nauth       required       pam_opendirectory.so\naccount    required       pam_permit.so\n'
sandbox() {
  SB="$T/$1"; H="$SB/home"; D="$SB/data"; S="$SB/state"; P="$SB/prefs"; TM="$SB/tmp"
  FL="$SB/fake.log"; CS="$SB/code-extensions.txt"; SYS="$SB/sys"
  rm -rf "$SB"; mkdir -p "$H" "$D" "$S" "$P" "$TM" "$SYS/etc/pam.d"; : > "$FL"
  printf '%b' "$HOSTS_DEFAULT" > "$SYS/etc/hosts"
  printf '%b' "$PAM_SUDO" > "$SYS/etc/pam.d/sudo"
  XENV=()
}

# mig ARGS...: run ./migrate in the sandbox with a scrubbed environment.
mig() {
  env -i HOME="$H" TMPDIR="$TM" LC_ALL=C SHELL=/bin/zsh \
    PATH="$FAKEBIN:$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    MIGRATION_DATA="$D" MIGRATE_STATE_DIR="$S" MIGRATE_BREW_PATHS="" MIGRATE_UI=cli \
    FAKE_PREFS="$P" FAKE_LOG="$FL" FAKE_CODE_STATE="$CS" \
    MIGRATE_APP_DIRS="$SYS/Applications:$H/Applications" MIGRATE_LINK_BIN="${TEST_LINK_BIN:-}" \
    MIGRATE_TEST_SYSTEM_ROOT="$SYS" MIGRATE_TEST_SUDO="$FAKEBIN/sudo" FAKE_SUDO_STATE="$SB/sudo" FAKE_SUDO_JAIL="$SB" \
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

if [ -n "$TEST_LINK_BIN" ]; then
  sandbox cloudreview; seed_home; XENV=(CAPTURE_SECRETS=0)
  mkdir -p "$H/Library/CloudStorage/OneDrive"
  echo local > "$H/Library/CloudStorage/OneDrive/unfinished"
  run "" capture
  check "Cloud review warns without losing the local backup" rc_is 3
  check "Cloud review asks for a provider check" out_has "Check each sync app"
  check "Cloud review still publishes the local capture" exists "$D/SHA256SUMS"
  check "Cloud review records a warning for verify" file_has "$D/manifest/capture-report.txt" "COMPLETE WITH WARNINGS"
  check "Cloud review tells the recipient what to check" file_has "$D/manifest/capture-report.txt" "Check each sync app"
  run "" verify
  check "Cloud review remains visible after transfer" rc_is 3
fi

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

  # An image that is attached but never mounted (what a failed attach can leave
  # behind) is invisible to a detach by mount point; it must still be ejected.
  sandbox c12; LEAK="$TM/leak.dmg"
  hdiutil create -size 2m -fs HFS+ -volname leak "$LEAK" >/dev/null 2>&1
  LEAKDEV="$(hdiutil attach -nomount "$LEAK" 2>/dev/null | awk 'NR==1 {print $1}')"
  attached() { hdiutil info 2>/dev/null | grep -qF "$TM/leak.dmg"; }
  check "C12 the test image starts out attached without a mount point" attached
  env -i HOME="$H" PATH="/usr/bin:/bin:/usr/sbin:/sbin" /bin/bash -c '. "$1/lib/common.sh"; eject_image "$2"' _ "$REPO" "$LEAK"
  check "C12 eject_image detaches an image that never mounted" bash -c '! hdiutil info 2>/dev/null | grep -qF "$1"' _ "$LEAK"
  check "C12 eject_image on an image that is not attached is a no-op (exit 0)" env -i PATH="/usr/bin:/bin" /bin/bash -c '. "$1/lib/common.sh"; eject_image "$2"' _ "$REPO" "$LEAK"
  hdiutil attach -nomount "$LEAK" >/dev/null 2>&1
  env -i HOME="$H" PATH="/usr/bin:/bin:/usr/sbin:/sbin" /bin/bash -c '. "$1/lib/common.sh"; cleanup_image "$2"; cleanup_all' _ "$REPO" "$LEAK"
  check "C12 the exit cleanup ejects a registered image" bash -c '! hdiutil info 2>/dev/null | grep -qF "$1"' _ "$LEAK"
  [ -n "$LEAKDEV" ] && hdiutil detach -force "$LEAKDEV" >/dev/null 2>&1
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
check "R1 plan keeps local dotfiles" out_has 'KEEP ~/.zshrc'
check "R1 plan does not propose replacements" out_lacks '  CHG '
check "R1 plan lists new files" out_has "NEW"
check "R1 plan changes no files" test "$before" = "$(snap "$H")"
check "R1 plan changes no preferences" test "$prefs_before" = "$(snap "$P")"
check "R1 plan creates no state, backups or journal" bash -c '[ -z "$(ls -A "$1")" ]' _ "$S"
check "R1 plan never ran an install" bash -c '! grep -qE "bundle install|--install-extension|killall" "$1"' _ "$FL"

run "" restore --yes
check "R2 restore with a failing extension exits 3 (warning, not silent)" rc_is 3
check "R2 the failing extension is named" out_has "bad.broken-extension"
check "R2 new dotfile is placed" file_has "$H/.gitconfig" "Test User"
check "R2 --yes keeps local dotfiles" file_has "$H/.zshrc" "old content"
check "R2 --yes keeps local editor settings" file_has "$H/Library/Application Support/Code/User/settings.json" '"old": true'
run_dir="$(ls -d "$S"/restores/restore-* 2>/dev/null | head -1)"
check "R2 kept files need no backup" absent "$run_dir/backup/.zshrc"
check "R2 the backup lives outside the data folder" bash -c '! find "$1" -name "old content" | grep -q .' _ "$D"
check "R2 undo cannot remove kept files" bash -c '! grep -qF "$2" "$1"' _ "$run_dir/journal.tsv" "$H/.zshrc"
check "R2 preferences were imported through the fake defaults" exists "$P/com.apple.dock.plist"
check "R2 the Dock restart used the fake killall" file_has "$FL" "killall Dock"
check "R2 the missing extension install was attempted" file_has "$FL" "--install-extension ms-python.python"

nruns_before="$(ls "$S/restores" | wc -l | tr -d ' ')"
run "" restore --yes --only dotfiles
check "R3 a second run changes nothing and says so" rc_is 0
check "R3 a no-op run creates no new run folder" test "$nruns_before" = "$(ls "$S/restores" | wc -l | tr -d ' ')"
run "" restore --plan --replace-existing --only dotfiles
check "R3 explicit replacement is visible in the plan" out_has 'CHG  ~/.zshrc'
run "" restore --yes --replace-existing --only dotfiles
check "R3 explicit replacement installs captured content" file_has "$H/.zshrc" "EDITOR=vim"
run "" undo --yes
check "R3 explicit replacement can be undone" file_has "$H/.zshrc" "old content"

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

# R9: versions that are already installed are neither planned nor reinstalled.
sandbox r9; seed_home; XENV=(CAPTURE_SECRETS=0 FAKE_PYENV_VERSIONS="3.11.4\n3.12.1")
run "" capture
check "R9 pyenv versions are captured" file_has "$D/manifest/toolchains/pyenv.txt" "3.12.1"
newhome_for_restore
cp "$FAKENVM" "$H/.nvm/nvm.sh" 2>/dev/null || { mkdir -p "$H/.nvm" && cp "$FAKENVM" "$H/.nvm/nvm.sh"; }
XENV=(FAKE_PYENV_VERSIONS="3.11.4")
run "" restore --plan --only toolchains
check "R9 an installed python is not planned again" out_lacks "3.11.4 via pyenv"
check "R9 a missing python is planned" out_has "3.12.1 via pyenv"
check "R9 a missing node is planned" out_has "v20.1.0 via nvm"
run "" restore --yes --only toolchains
check "R9 only the missing python is installed" file_has "$FL" "pyenv install -s 3.12.1"
check "R9 the installed python is left alone" bash -c '! grep -q "install -s 3.11.4" "$1"' _ "$FL"
mkdir -p "$H/.nvm/versions/node/v20.1.0"
run "" restore --plan --only toolchains
check "R9 an installed node is not planned again" out_lacks "v20.1.0 via nvm"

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
  mkdir -m 700 "$H/.ssh"
  echo local > "$H/.ssh/local.conf"; chmod 640 "$H/.ssh/local.conf"
  run "$PASS1\n" restore --yes --only secrets
  check "S2 withheld config conflict is reported" rc_is 3
  check "S2 the local profile stays" file_has "$H/.zprofile" pre-existing
  check "S2 unrelated SSH files retain their modes" mode_is "$H/.ssh/local.conf" "-rw-r-----"
  check "S2 partial secrets restore has no receipt" absent "$S/receipts/secrets"
  run "$PASS1\n" restore --yes --only secrets --replace-existing
  check "S2 the right passphrase succeeds" rc_is 0
  check "S2 the key is restored" file_has "$H/.ssh/id_ed25519" "BEGIN OPENSSH"
  check "S2 the key is private (600)" mode_is "$H/.ssh/id_ed25519" "-rw-------"
  check "S2 ~/.ssh is private (700)" mode_is "$H/.ssh" "drwx------"
  check "S2 a withheld credential file is restored from the bundle" file_has "$H/.zprofile" "$FAKE_TOKEN"
  check "S2 the file it replaced was backed up" file_has "$(ls -d "$S"/restores/restore-*/backup | tail -1)/.zprofile" "pre-existing"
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

# A captured file that happens to end in .new is covered like any other; only the bundle's own temp file is exempt.
sandbox v13; seed_home
mkdir -p "$H/.hammerspoon"; echo 'init' > "$H/.hammerspoon/init.lua"; echo 'one' > "$H/.hammerspoon/init.lua.new"
printf '%s\n' '~/.hammerspoon' > "$D/capture-extra-paths.txt"
XENV=(CAPTURE_SECRETS=0); run "" capture
check "V13 a captured *.new file is listed in SHA256SUMS" bash -c 'grep -q "init.lua.new$" "$1"' _ "$D/SHA256SUMS"
nf="$(cd "$D" && find payload -name 'init.lua.new' | head -1)"
echo 'two' >> "$D/$nf"
run "" verify
check "V13 changing a *.new file fails verify (exit 1)" rc_is 1
check "V13 and the file is named" out_has "changed: $nf"
reseal
echo 'x' > "$D/payload/stray.new"
run "" verify
check "V13 a stray *.new file added afterwards fails verify (exit 1)" rc_is 1

printf '\n== audit (old Mac, read-only) ==\n'

# gitq DIR ARGS...: run git on a repository without reading the real user's git config.
gitq() {
  local dir="$1"; shift
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_AUTHOR_NAME=T GIT_AUTHOR_EMAIL=t@example.test \
    GIT_COMMITTER_NAME=T GIT_COMMITTER_EMAIL=t@example.test \
    git -c commit.gpgsign=false -c init.defaultBranch=main -C "$dir" "$@" >/dev/null 2>&1
}
# mkrepo NAME [pushed]: a repository under ~/code, with a bare "remote" when pushed.
mkrepo() {
  local dir="$H/code/$1"
  mkdir -p "$dir"
  gitq "$dir" init
  echo one > "$dir/a.txt"
  gitq "$dir" add a.txt; gitq "$dir" commit -m one
  if [ "${2:-}" = "pushed" ]; then
    git init --bare -q "$SB/remote-$1.git" >/dev/null 2>&1
    gitq "$dir" remote add origin "$SB/remote-$1.git"
    gitq "$dir" push -u origin main
  fi
}

sandbox a1
mkrepo clean pushed
mkrepo dirty pushed;      echo new > "$H/code/dirty/untracked.txt"
mkrepo unpushed pushed;   echo two >> "$H/code/unpushed/a.txt"; gitq "$H/code/unpushed" commit -am two
mkrepo noremote
mkrepo stashy pushed;     echo wip >> "$H/code/stashy/a.txt"; gitq "$H/code/stashy" stash
mkrepo secretive pushed;  echo '.env' > "$H/code/secretive/.gitignore"
gitq "$H/code/secretive" add .gitignore; gitq "$H/code/secretive" commit -m ignore; gitq "$H/code/secretive" push
echo 'TOKEN=SUPERSECRETVALUE' > "$H/code/secretive/.env"
mkdir -p "$H/code/webapp/node_modules/dep"; gitq "$H/code/webapp/node_modules/dep" init   # a dependency repo: skipped
XENV=(MIGRATE_APP_DIRS="$SB/none")
before="$(snap "$H")"
run "" audit
check "A1 findings exit 3" rc_is 3
check "A1 a repo with uncommitted work is flagged" out_has "1 uncommitted file(s)"
check "A1 a commit on no remote is flagged by branch" out_has "branch 'main': 1 commit(s) that are on no remote"
check "A1 a repo with no remote is flagged" out_has "no remote at all"
check "A1 a stash is flagged" out_has "1 stash(es)"
check "A1 a git-ignored secret is flagged by name" out_has "git-ignored files that look like secrets"
check "A1 the .env file is named" out_has ".env"
check "A1 the secret value is never printed" out_lacks "SUPERSECRETVALUE"
check "A1 each risky repo is listed with a ~ path" out_has "~/code/dirty"
check "A1 a fully pushed repo is not flagged" out_lacks "~/code/clean"
check "A1 repositories inside node_modules are skipped" out_lacks "node_modules"
check "A1 the summary counts risky repos" out_has "5 of 6 repositories"
check "A1 audit changes nothing, not even .git indexes" test "$before" = "$(snap "$H")"

# Everything pushed and nothing hand-installed: exit 0.
sandbox a2
mkrepo clean pushed
XENV=(MIGRATE_APP_DIRS="$SB/none")
run "" audit
check "A2 nothing at risk exits 0" rc_is 0
check "A2 it says so" out_has "all 1 repositories are fully pushed"

# Folders outside the usual list need --root; with no usual folder it searches ~.
sandbox a3
mkdir -p "$H/clients"
H_SAVE="$H"; H="$H/clients"; mkrepo lonely; H="$H_SAVE"
XENV=(MIGRATE_APP_DIRS="$SB/none")
run "" audit
check "A3 with no usual folder, ~ is searched" out_has "no remote at all"
mkdir -p "$H/elsewhere/proj"; gitq "$H/elsewhere/proj" init
mkdir -p "$H/code"
run "" audit --root "$H/elsewhere"
check "A3 --root adds a folder to search" out_has "~/elsewhere/proj"
run "" audit --depth nope
check "A3 a bad --depth is a usage error (exit 2)" rc_is 2
run "" audit --bogus
check "A3 an unknown flag is a usage error (exit 2)" rc_is 2

# Apps: cask, App Store, Apple and hand-installed are told apart.
sandbox a4
mkapp() {   # mkapp DIR NAME BUNDLE-ID
  mkdir -p "$1/$2.app/Contents"
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0">\n<dict>\n<key>CFBundleIdentifier</key>\n<string>%s</string>\n</dict>\n</plist>\n' "$3" > "$1/$2.app/Contents/Info.plist"
}
mkapp "$H/Apps" Hand com.example.hand
mkapp "$H/Apps" Casked com.example.casked
mkapp "$H/Apps" Store com.example.store; mkdir -p "$H/Apps/Store.app/Contents/_MASReceipt"
mkapp "$H/Apps" Safari com.apple.Safari
mkdir -p "$SB/caskroom/casked/.metadata/1.0/now/Casks"
echo '{"artifacts":[{"app":["Casked.app"]}]}' > "$SB/caskroom/casked/.metadata/1.0/now/Casks/casked.json"
XENV=(MIGRATE_APP_DIRS="$H/Apps" FAKE_CASKROOM="$SB/caskroom")
run "" audit
check "A4 a hand-installed app is flagged by name" out_has "1 app(s) were installed by hand"
check "A4 the hand-installed app is named" out_has "Hand"
check "A4 a cask app is not flagged" out_has "1 app(s) are Homebrew casks"
check "A4 an App Store app is counted, not flagged" out_has "1 app(s) came from the Mac App Store"
check "A4 an Apple app is ignored" out_lacks "Safari"

if [ -n "$TEST_LINK_BIN" ]; then
  sandbox appkeep; seed_home
  mkapp "$H/Applications" iTerm com.example.iterm
  mkapp "$H/Applications" Xcode com.apple.dt.Xcode
  mkdir -p "$H/Applications/Xcode.app/Contents/_MASReceipt" "$SB/caskroom/iterm2/.metadata/1.0/now/Casks"
  echo '{"artifacts":[{"app":["iTerm.app"]}]}' > "$SB/caskroom/iterm2/.metadata/1.0/now/Casks/iterm2.json"
  XENV=(CAPTURE_SECRETS=0 FAKE_CASKROOM="$SB/caskroom" FAKE_BREW_DUMP_MAS=1)
  run "" capture
  check "App identities recorded for both sources" test "$(grep -c '^# migration-machine-apps-v1 ' "$D/manifest/Brewfile")" = 2
  original="$(sha_of "$D/manifest/Brewfile")"
  newhome_for_restore
  mkapp "$H/Applications/Utilities" Local com.example.iterm
  XENV=(FAKE_BREW_INPUT="$SB/input")
  run "" restore --plan --only brew
  check "App plan reports the renamed app" out_has 'KEEP "Local"'
  check "App plan still includes missing Xcode" file_has "$SB/input" 'mas "Xcode"'
  mkapp "$H/Applications" Xcode com.apple.dt.Xcode
  run "" restore --yes --only brew
  check "App restore succeeds" rc_is 0
  check "App restore passes only non-app entries to brew" test "$(cat "$SB/input")" = "$(printf 'tap "homebrew/bundle"\nbrew "jq"')"
  check "App filtering leaves the original Brewfile intact" test "$(sha_of "$D/manifest/Brewfile")" = "$original"
  rm -f "$SB/input"
  run "" doctor
  check "Doctor checks the same filtered list" test "$(cat "$SB/input")" = "$(printf 'tap "homebrew/bundle"\nbrew "jq"')"
  rm -f "$SB/input"
  env -i HOME="$H" TMPDIR="$TM" BASE="$D" PATH="$FAKEBIN:/usr/bin:/bin:/usr/sbin:/sbin" \
    MIGRATE_APP_DIRS="$H/Applications" MIGRATE_LINK_BIN="$TEST_LINK_BIN" MIGRATE_BREW_PATHS="" \
    FAKE_BREW_INPUT="$SB/input" "$BASH" "$REPO/steps/packages.sh"
  check "Provision checks the same filtered list" test "$(cat "$SB/input")" = "$(printf 'tap "homebrew/bundle"\nbrew "jq"')"
  mkapp "$H/Applications" Xcode com.example.other
  rm -f "$SB/input"
  run "" restore --yes --only brew
  check "Conflicting app identity stops installation" rc_is 1
  check "No unfiltered retry on a conflict" absent "$SB/input"
fi

# Launch agents, crontab, shell history.
sandbox a5
mkdir -p "$H/Library/LaunchAgents"
echo '<plist/>' > "$H/Library/LaunchAgents/com.example.sync.plist"
echo '<plist/>' > "$H/Library/LaunchAgents/com.apple.thing.plist"
printf '# nightly\n0 3 * * * /usr/local/bin/backup\n\n' > "$SB/crontab.txt"
echo 'ls' > "$H/.zsh_history"
XENV=(MIGRATE_APP_DIRS="$SB/none" FAKE_CRONTAB="$SB/crontab.txt")
run "" audit
check "A5 a personal launch agent is flagged" out_has "1 personal launch agent(s)"
check "A5 it is named" out_has "com.example.sync"
check "A5 Apple launch agents are ignored" out_lacks "com.apple.thing"
check "A5 only real crontab lines are counted" out_has "1 crontab line(s)"
check "A5 shell history is explained, not copied" out_has ".zsh_history is not migrated"

printf '\n== doctor (new Mac) ==\n'

# A healthy new Mac: capture, restore everything it can without a network, then check.
sandbox d1
mkdir -p "$P/.values"; echo 2 > "$P/.values/NSGlobalDomain.KeyRepeat"
seed_home
printf '[user]\n\tname = Test User\n\temail = test@example.test\n' > "$H/.gitconfig"
XENV=(CAPTURE_SECRETS=0)
run "" capture
newhome_for_restore
mkdir -p "$P/.values"; echo 2 > "$P/.values/NSGlobalDomain.KeyRepeat"
mkdir -p "$H/.ssh"; chmod 700 "$H/.ssh"
printf 'fakekey\n' > "$H/.ssh/id_ed25519"; chmod 600 "$H/.ssh/id_ed25519"
run "" restore --yes --skip-verify --only dotfiles
run "" restore --yes --skip-verify --only config
run "" restore --yes --skip-verify --only editors
run "" restore --yes --skip-verify --only extras
run "" restore --yes --skip-verify --only fonts
mkdir -p "$H/.nvm/versions/node/v20.1.0" "$H/.nvm/alias"; cp "$FAKENVM" "$H/.nvm/nvm.sh"; echo 20 > "$H/.nvm/alias/default"
before_h="$(snap "$H")"; before_p="$(snap "$P")"; before_s="$(snap "$S")"; fl_lines="$(wc -l < "$FL" | tr -d ' ')"
run "" doctor
if [ "$MAC" = 1 ]; then
  check "D1 a restored Mac passes doctor" rc_is 0
else
  check "D1 a restored Mac has no failures (exit 0 or 3)" bash -c '[ "$1" = 0 ] || [ "$1" = 3 ]' _ "$RC"
fi
check "D1 packages are confirmed" out_has "every package in the Brewfile is installed"
check "D1 dotfiles are confirmed" out_has "dotfiles: all in place"
check "D1 keys are confirmed private" out_has "all mode 600"
check "D1 the key repeat rate is spot-checked" out_has "keyboard repeat rate matches (2)"
check "D1 doctor changes no files" test "$before_h" = "$(snap "$H")"
check "D1 doctor changes no preferences" test "$before_p" = "$(snap "$P")"
check "D1 doctor creates no state or backups" test "$before_s" = "$(snap "$S")"
check "D1 doctor ran no install" bash -c '! tail -n +"$(($2 + 1))" "$1" | grep -qE "bundle install|--install-extension|killall|pyenv install|import"' _ "$FL" "$fl_lines"
check "D1 doctor did consult brew (read-only)" bash -c 'tail -n +"$(($2 + 1))" "$1" | grep -q "bundle check"' _ "$FL" "$fl_lines"

# Drift is reported with the command that fixes it.
echo 'edited later' >> "$H/.zshrc"
run "" doctor
check "D2 an edited file is reported as differing from the capture" out_has "differ from the capture"
check "D2 the warning is exit 3" rc_is 3
rm -f "$H/.gitconfig"
run "" doctor
check "D2 a missing file is reported with the restore command" out_has "migrate restore --only dotfiles"

# Missing packages.
XENV=(FAKE_BREW_CHECK_RC=1)
run "" doctor
check "D3 missing packages are counted" out_has "2 package(s) from the Brewfile are missing"
check "D3 and named" out_has "Formula jq needs to be installed"

# Wrong key permissions fail (exit 1), with the fix.
XENV=()
chmod 644 "$H/.ssh/id_ed25519"
run "" doctor
check "D4 a world-readable private key is a failure (exit 1)" rc_is 1
check "D4 the fix is spelled out" out_has "chmod 600 ~/.ssh/id_ed25519"
chmod 600 "$H/.ssh/id_ed25519"; chmod 755 "$H/.ssh"
run "" doctor
check "D4 a loose ~/.ssh is a failure (exit 1)" rc_is 1
chmod 700 "$H/.ssh"

# A different key repeat rate than the old Mac's.
echo 6 > "$P/.values/NSGlobalDomain.KeyRepeat"
run "" doctor
check "D5 a different key repeat rate is a warning" out_has "keyboard repeat rate is '6'; the old Mac had 2"

# Secrets bundle captured but not restored here (no hdiutil needed: doctor only looks).
mkdir -p "$D/secrets"; : > "$D/secrets/secrets.dmg"
run "" doctor
check "D6 a captured bundle that was never restored is a warning" out_has "has not been restored"
mkdir -p "$S/receipts"; printf '2026-01-01T00:00:00 %s restored from %s\n' "$(sha_of "$D/secrets/secrets.dmg")" "$D/secrets/secrets.dmg" > "$S/receipts/secrets"
run "" doctor
check "D6 with the receipt present it is confirmed" out_has "the encrypted bundle was restored on this Mac"

# A warning that comes only from the restore plan (node captured, nvm gone) must reach the summary count.
run "" doctor
warn_before="$(printf '%s\n' "$OUT" | sed -n 's/.* ok, \([0-9]*\) warning(s).*/\1/p' | tail -1)"
rm -f "$H/.nvm/nvm.sh"
run "" doctor
warn_after="$(printf '%s\n' "$OUT" | sed -n 's/.* ok, \([0-9]*\) warning(s).*/\1/p' | tail -1)"
check "D8 the missing nvm is reported" out_has "nvm is not installed"
check "D8 and counted in the summary, not just printed" bash -c '[ "$2" -gt "$1" ]' _ "${warn_before:-0}" "${warn_after:-0}"

# No data folder at all: the checks that do not need it still run, and nothing is created.
sandbox d7
mkdir -p "$H/.ssh"; chmod 700 "$H/.ssh"
XENV=(MIGRATION_DATA="$SB/nodata")
run "" doctor
check "D7 no data folder is a warning, not a crash" rc_is 3
check "D7 the way forward is named" out_has "migrate --data PATH doctor"
check "D7 doctor does not create the data folder" absent "$SB/nodata"
run "" doctor --bogus
check "D7 an unknown flag is a usage error (exit 2)" rc_is 2

printf '\n== undo (reversible restore) ==\n'

nruns() { ls -d "$S"/restores/restore-* 2>/dev/null | wc -l | tr -d ' '; }
run_id() { ls -d "$S"/restores/restore-* 2>/dev/null | LC_ALL=C sort | sed -n "${1}p" | sed 's#.*/##'; }
# kind of seed: a finished capture holding two preference domains, then a "new Mac"
# that already has its own .zshrc and its own Dock settings.
undo_world() {
  sandbox "$1"; seed_home
  cp "$P/com.apple.dock.plist" "$P/com.apple.finder.plist"
  XENV=(CAPTURE_SECRETS=0); run "" capture
  newhome_for_restore
  echo 'old content' > "$H/.zshrc"
  printf '<plist><dict><key>local</key><string>OLDDOCK</string><key>tilesize</key><integer>60</integer></dict></plist>' > "$P/com.apple.dock.plist"
}

# App settings merge recursively. App files only fill gaps.
sandbox appmerge; seed_home
mkdir -p "$H/.hammerspoon" "$H/Library/Application Support/Alfred" "$H/Library/Application Support/espanso"
echo workflow > "$H/Library/Application Support/Alfred/workflow"
echo shortcut > "$H/Library/Application Support/espanso/shortcut"
echo source > "$H/.hammerspoon/init.lua"
echo extra > "$H/.hammerspoon/extra.lua"
echo '<plist><dict><key>settings</key><dict><key>size</key><integer>12</integer></dict><key>added</key><true/></dict></plist>' > "$P/org.hammerspoon.Hammerspoon.plist"
XENV=(CAPTURE_SECRETS=0); run "" capture
newhome_for_restore
mkdir -p "$H/.hammerspoon"
echo destination > "$H/.hammerspoon/init.lua"
echo '<plist><dict><key>settings</key><dict><key>size</key><integer>10</integer><key>local</key><false/></dict></dict></plist>' > "$P/org.hammerspoon.Hammerspoon.plist"
run "" restore --plan --only apps
check "Apps plan keeps conflicting files" out_has "KEEP"
check "Apps plan adds nothing" absent "$H/.hammerspoon/extra.lua"
run "" restore --yes --only apps --replace-existing
check "Apps merge succeeds" rc_is 0
check "Apps keep the new Mac's files" file_has "$H/.hammerspoon/init.lua" destination
check "Apps add missing files" file_has "$H/.hammerspoon/extra.lua" extra
check "Apps restore Alfred without an extra folder" file_has "$H/Library/Application Support/Alfred/workflow" workflow
check "Apps restore espanso without an extra folder" file_has "$H/Library/Application Support/espanso/shortcut" shortcut
check "Apps merge nested preferences, keeping local-only keys" python3 -c \
  'import plistlib,sys; assert plistlib.load(open(sys.argv[1],"rb")) == {"settings":{"size":12,"local":False},"added":True}' "$P/org.hammerspoon.Hammerspoon.plist"
run "" undo --yes
check "Apps undo leaves pre-existing files alone" file_has "$H/.hammerspoon/init.lua" destination
check "Apps undo removes new files" absent "$H/.hammerspoon/extra.lua"
check "Apps undo restores nested settings and removes introduced keys" python3 -c \
  'import plistlib,sys; assert plistlib.load(open(sys.argv[1],"rb")) == {"settings":{"size":10,"local":False}}' "$P/org.hammerspoon.Hammerspoon.plist"
mv "$H/.hammerspoon" "$SB/elsewhere"
ln -s "$SB/elsewhere" "$H/.hammerspoon"
echo invalid > "$P/org.hammerspoon.Hammerspoon.plist"
run "" restore --yes --only apps
check "Apps refuse to replace unreadable settings" rc_is 1
check "Apps preserve the invalid original" file_has "$P/org.hammerspoon.Hammerspoon.plist" invalid
check "Apps do not add files through a linked folder" absent "$SB/elsewhere/extra.lua"

undo_world u1
run "" restore --yes --replace-existing
check "U1 restore applied" bash -c '[ "$1" = 0 ] || [ "$1" = 3 ]' _ "$RC"
check "U1 a new dotfile was added" file_has "$H/.gitconfig" "Test User"
check "U1 an existing dotfile was replaced" file_has "$H/.zshrc" "EDITOR=vim"
check "U1 the Dock keeps local keys and applies captured settings" python3 -c \
  'import plistlib,sys; assert plistlib.load(open(sys.argv[1],"rb")) == {"local":"OLDDOCK","tilesize":48,"autohide":True}' "$P/com.apple.dock.plist"
check "U1 a new preference domain was added" exists "$P/com.apple.finder.plist"
check "U1 exactly one run was journaled" test "$(nruns)" = 1
RID="$(run_id 1)"

run "" undo --list
check "U1 --list shows the run" out_has "$RID"
check "U1 --list says it can be undone" out_has "can be undone"
check "U1 --list exits 0" rc_is 0

echo 'edited later' >> "$H/.cargo/config.toml"
before_h="$(snap "$H")"; before_p="$(snap "$P")"; before_s="$(snap "$S")"
run "" undo --dry-run
check "U1 --dry-run says what would be removed" out_has "REMOVE"
check "U1 --dry-run says what would be restored" out_has "RESTORE"
check "U1 --dry-run names the edited file as kept" out_has "KEEP"
check "U1 --dry-run mentions the preference domains" out_has "com.apple.finder"
check "U1 --dry-run exits 3 because something would be kept" rc_is 3
check "U1 --dry-run changes no files" test "$before_h" = "$(snap "$H")"
check "U1 --dry-run changes no preferences" test "$before_p" = "$(snap "$P")"
check "U1 --dry-run writes nothing to the state folder" test "$before_s" = "$(snap "$S")"

run "" undo
check "U1 without a terminal and without --yes it refuses (exit 2)" rc_is 2
check "U1 and changes nothing" test "$before_h" = "$(snap "$H")"

run "" undo --yes
check "U1 undo finishes with the edited file kept (exit 3)" rc_is 3
check "U1 the added dotfile is gone" absent "$H/.gitconfig"
check "U1 the replaced dotfile has its original content back" file_has "$H/.zshrc" "old content"
check "U1 other restored files are gone" absent "$H/.config/starship.toml"
check "U1 a file edited after the restore is kept" file_has "$H/.cargo/config.toml" "edited later"
check "U1 the kept file is named" out_has "KEEP"
check "U1 undo removes added keys and restores original values" python3 -c \
  'import plistlib,sys; assert plistlib.load(open(sys.argv[1],"rb")) == {"local":"OLDDOCK","tilesize":60}' "$P/com.apple.dock.plist"
check "U1 a domain that did not exist before is deleted again" absent "$P/com.apple.finder.plist"
check "U1 the preferences were changed through the fake defaults" file_has "$FL" "defaults delete com.apple.finder"
check "U1 the Dock was restarted" file_has "$FL" "killall Dock"
check "U1 the run is marked undone" exists "$S/restores/$RID/undone"
check "U1 undo keeps its own log with the run" exists "$S/restores/$RID/undo.log"
check "U1 it says what it cannot undo" out_has "Not undone: Homebrew packages"

run "" undo --list
check "U1 --list shows the run as undone with the kept file" out_has "1 item(s) kept"
run "" undo --yes
check "U1 undoing again says everything is undone (exit 0)" rc_is 0
check "U1 and says why" out_has "already been undone"

# --force finishes the job, after saving the edited version.
run "" undo --yes --force "$RID"
check "U1 --force removes the edited file" absent "$H/.cargo/config.toml"
check "U1 --force saved the edited version first" file_has "$S/restores/$RID/undo-overwritten/.cargo/config.toml" "edited later"
check "U1 --force on a finished undo exits 0" rc_is 0
run "" undo --yes "$RID"
check "U1 undoing the same run again changes nothing (exit 0)" rc_is 0
check "U1 and finds everything already as before" out_has "already as before"
run "" undo --list
check "U1 --list finally shows it as plainly undone" bash -c 'printf "%s\n" "$1" | grep -E "undone *$" >/dev/null && ! printf "%s\n" "$1" | grep -q kept' _ "$OUT"

# Bad input.
run "" undo nonsense
check "U2 an unknown run is an error (exit 1)" rc_is 1
check "U2 it points at --list" out_has "migrate undo --list"
run "" undo ../../etc
check "U2 a path is not accepted as a run id (exit 1)" rc_is 1
run "" undo --bogus
check "U2 an unknown flag is a usage error (exit 2)" rc_is 2

# Two runs: undo is a stack, and never clobbers a later run's result.
undo_world u3
run "" restore --yes --only dotfiles --replace-existing
echo 'second version' > "$D/payload/dotfiles/.zshrc"; reseal
run "" restore --yes --only dotfiles --replace-existing
check "U3 two runs were journaled" test "$(nruns)" = 2
R1="$(run_id 1)"; R2="$(run_id 2)"
check "U3 the second run replaced the first run's file" file_has "$H/.zshrc" "second version"
run "" undo --yes "$R1"
check "U3 undoing the OLD run first keeps the file a later run changed (exit 3)" rc_is 3
check "U3 the later run's version is untouched" file_has "$H/.zshrc" "second version"
check "U3 but what only the old run added is removed" absent "$H/.gitconfig"
run "" undo --yes
check "U3 plain undo takes the newest run that is not undone" out_has "$R2"
check "U3 the newest run is rolled back to the first run's version" file_has "$H/.zshrc" "EDITOR=vim"
run "" undo --yes "$R1"
check "U3 then the old run can finish (exit 0)" rc_is 0
check "U3 and the original file is back" file_has "$H/.zshrc" "old content"

# --all walks every run newest first.
undo_world u4
run "" restore --yes --only dotfiles --replace-existing
echo 'second version' > "$D/payload/dotfiles/.zshrc"; reseal
run "" restore --yes --only dotfiles --replace-existing
run "" undo --yes --all
check "U4 --all undoes every run (exit 0)" rc_is 0
check "U4 the original file is back" file_has "$H/.zshrc" "old content"
check "U4 nothing the restores added is left" absent "$H/.gitconfig"
run "" undo --yes
check "U4 nothing left to undo" out_has "already been undone"

# Safety guards, with hand-written journals.
sandbox u5
mkdir -p "$S/restores/restore-20250101-000000/backup" "$S/receipts"
echo x > "$S/receipts/secrets"
echo victim > "$SB/outside.txt"
echo cur > "$H/gone.txt"
printf 'NEW\tdeadbeef\t%s\nNEW\tdeadbeef\t%s/../outside.txt\nCHG\tabc\t%s/gone.txt\tgone.txt\nREC\tsecrets\n' \
  "$SB/outside.txt" "$H" "$H" > "$S/restores/restore-20250101-000000/journal.tsv"
run "" undo --yes
check "U5 a path outside the home folder is never touched" file_has "$SB/outside.txt" "victim"
check "U5 a path with .. in it is refused" out_has "has a '..' in it"
check "U5 a missing backup is an error, not a silent skip (exit 1)" rc_is 1
check "U5 the file whose backup is missing is left as it is" file_has "$H/gone.txt" "cur"
check "U5 the secrets receipt is cleared with the run" absent "$S/receipts/secrets"
check "U5 a run with failures is not marked undone" absent "$S/restores/restore-20250101-000000/undone"
sandbox u6
run "" undo
check "U6 with nothing restored there is nothing to undo (exit 0)" rc_is 0
check "U6 it says so" out_has "nothing to undo"
check "U6 it creates no state folder" bash -c '[ -z "$(ls -A "$1")" ]' _ "$S"

printf '\n== state folder ==\n'
# The installer replaces ~/.migration-machine on every update. If restore backups lived in it, an update would delete them.
sandbox st1
sd="$(env -i HOME="$H" /bin/bash -c '. "$1/lib/common.sh"; state_dir' _ "$REPO" 2>/dev/null)"
check "ST1 the default state folder is not the installer's folder" bash -c '[ -n "$1" ] && [ "$1" != "$2/.migration-machine" ]' _ "$sd" "$H"
check "ST1 and is not inside it" bash -c 'case "$1/" in "$2/.migration-machine/"*) exit 1;; esac; exit 0' _ "$sd" "$H"

# Read-only npm listings must not leave a debug log under $HOME or make a network version check.
mkdir -p "$T/npmstub"; printf '#!/bin/sh\necho "$NPM_CONFIG_UPDATE_NOTIFIER $npm_config_logs_max $*"\n' > "$T/npmstub/npm"; chmod +x "$T/npmstub/npm"
out="$(env -i HOME="$H" PATH="$T/npmstub:/usr/bin:/bin" /bin/bash -c '. "$1/lib/common.sh"; npm_read ls -g --depth=0' _ "$REPO" 2>&1)"
check "NPM1 read-only npm calls turn off the log file and the update check" test "$out" = "false 0 ls -g --depth=0"
check "NPM1 capture and restore use it for the global package listing" bash -c 'grep -q "npm_read ls -g" "$1/lib/capture.sh" && grep -q "npm_read ls -g" "$1/lib/restore.sh" && ! grep -qE "(^|[^_a-z])npm ls -g" "$1/lib/capture.sh" "$1/lib/restore.sh"' _ "$REPO"

printf '\n== review follow-ups ==\n'

# --- F1: a relative data folder must still get a complete SHA256SUMS ----------
sandbox f1; seed_home; XENV=(CAPTURE_SECRETS=0)
mkdir -p "$SB/reldata"
OUT="$(cd "$SB" && mig --data ./reldata capture 2>&1 < /dev/null)"; RC=$?
check "F1 capture into a relative data folder succeeds" rc_is 0
check "F1 its SHA256SUMS lists the captured files" file_has "$SB/reldata/SHA256SUMS" "payload/dotfiles/.zshrc"
check "F1 and verifies" bash -c 'cd "$1" && . "$2/lib/integrity.sh" && integrity_check ./reldata >/dev/null' _ "$SB" "$REPO"
mkdir -p "$SB/relraw/data/payload" "$SB/relraw/data/manifest"; echo hi > "$SB/relraw/data/payload/f"
mkdir -p "$SB/badsha"
printf '#!/bin/sh\nexit 1\n' > "$SB/badsha/shasum"; cp "$SB/badsha/shasum" "$SB/badsha/sha256sum"; chmod +x "$SB/badsha/shasum" "$SB/badsha/sha256sum"
check "F1 a hashing failure is reported instead of writing an empty SHA256SUMS" \
  bash -c 'cd "$1" && . "$2/lib/integrity.sh" && PATH="$3:$PATH" && ! integrity_write ./data' _ "$SB/relraw" "$REPO" "$SB/badsha"

# --- F2: credentials inside git-ignored folders are found ---------------------
sandbox f2
mkrepo hidden pushed
printf 'private/\nnode_modules/\n' > "$H/code/hidden/.gitignore"
gitq "$H/code/hidden" add .gitignore; gitq "$H/code/hidden" commit -m ignore; gitq "$H/code/hidden" push
mkdir -p "$H/code/hidden/private" "$H/code/hidden/node_modules/dotenv"
echo 'TOKEN=SUPERSECRETVALUE' > "$H/code/hidden/private/.env"
echo 'EXAMPLE=1' > "$H/code/hidden/node_modules/dotenv/.env.example"
mkrepo deps pushed
printf 'node_modules/\n' > "$H/code/deps/.gitignore"
gitq "$H/code/deps" add .gitignore; gitq "$H/code/deps" commit -m ignore; gitq "$H/code/deps" push
mkdir -p "$H/code/deps/node_modules/dotenv"; echo 'EXAMPLE=1' > "$H/code/deps/node_modules/dotenv/.env.example"
XENV=(MIGRATE_APP_DIRS="$SB/none")
run "" audit
check "F2 a .env inside an ignored folder is flagged" out_has "private/.env"
check "F2 its value is never printed" out_lacks "SUPERSECRETVALUE"
check "F2 files inside dependency folders are not flagged" out_lacks "node_modules/dotenv"
check "F2 a repo whose only ignored files are dependencies stays clean" out_lacks "~/code/deps"

# --- F3: commits that no branch name covers, and ambiguous branch names -------
sandbox f3
mkrepo detached pushed
gitq "$H/code/detached" checkout --detach
echo d > "$H/code/detached/d.txt"; gitq "$H/code/detached" add d.txt; gitq "$H/code/detached" commit -m detached-work
mkrepo ambig pushed
gitq "$H/code/ambig" checkout -b release
echo r > "$H/code/ambig/r.txt"; gitq "$H/code/ambig" add r.txt; gitq "$H/code/ambig" commit -m release-work
gitq "$H/code/ambig" tag release
gitq "$H/code/ambig" checkout main
mkrepo sane pushed
XENV=(MIGRATE_APP_DIRS="$SB/none")
run "" audit
check "F3 a commit made on a detached HEAD is flagged" out_has "detached HEAD: 1 commit(s) that are on no remote"
check "F3 an unpushed branch that shares a name with a tag is flagged" out_has "branch 'release': 1 commit(s) that are on no remote"
check "F3 a clean repo next to them is not flagged" out_lacks "~/code/sane"

# --- F4: an explicit --fingerprint is enforced even with no data folder -------
sandbox f4
printf '%s\n' '{"name":"t","config":{},"steps":[{"id":"rec","title":"Rec","run":"tests/fixtures/steps/record_env.sh","validation":"","required":false}]}' > "$D/prov.json"
mkdir -p "$SB/markers"; XENV=(MARKER_DIR="$SB/markers")
run "" provision -m "$D/prov.json" --ui cli
check "F4 without --fingerprint an empty data folder lets the step run (exit 0)" rc_is 0
rm -f "$SB/markers"/*
run "" provision -m "$D/prov.json" --ui cli --fingerprint 12345678
check "F4 a fingerprint that cannot match stops provision (exit 1)" rc_is 1
check "F4 no step ran" test -z "$(ls "$SB/markers")"

# --- F5: a staged symlink replaces a destination link to a folder -------------
sandbox f5; seed_home
mkdir -p "$H/.config/nvim" "$H/themes-old"; echo old > "$H/themes-old/a.vim"
ln -s "$H/themes-old" "$H/.config/nvim/colors"
OLDLINK="$H/themes-old"
printf '%s\n' '~/.config/nvim' > "$D/capture-extra-paths.txt"
XENV=(CAPTURE_SECRETS=0); run "" capture
newhome_for_restore
mkdir -p "$H/.config/nvim" "$H/themes-other"; echo keep > "$H/themes-other/b.vim"
ln -s "$H/themes-other" "$H/.config/nvim/colors"
OTHER="$H/themes-other"
run "" restore --yes --only extras
check "F5 default restore leaves the local link alone" test "$(readlink "$H/.config/nvim/colors")" = "$OTHER"
run "" restore --yes --only extras --replace-existing
check "F5 the link itself is replaced" test "$(readlink "$H/.config/nvim/colors")" = "$OLDLINK"
check "F5 nothing is left inside the folder the old link pointed at" bash -c 'ls "$1"/*.migrate-tmp.* >/dev/null 2>&1 && exit 1; exit 0' _ "$OTHER"
check "F5 that folder is untouched" file_has "$OTHER/b.vim" keep
run "" undo --yes
check "F5 undo puts the original link back" test "$(readlink "$H/.config/nvim/colors")" = "$OTHER"

# --- F6: a small but real preference domain is captured -----------------------
sandbox f6; seed_home
printf '<plist><dict><key>a</key><true/></dict></plist>' > "$P/com.apple.dock.plist"
XENV=(CAPTURE_SECRETS=0); run "" capture
check "F6 a 47-byte one-key export is not mistaken for an empty domain" exists "$D/manifest/macos-defaults/com.apple.dock.plist"
sandbox f6b; seed_home
head -c 42 /dev/zero | tr '\0' 'x' > "$P/com.apple.dock.plist"
XENV=(CAPTURE_SECRETS=0); run "" capture
check "F6 an export the size of an empty plist is still dropped" absent "$D/manifest/macos-defaults/com.apple.dock.plist"
if [ "$MAC" = 1 ] && command -v plutil >/dev/null 2>&1; then
  sandbox f6c; seed_home; rm -f "$P/com.apple.dock.plist"
  if plutil -create binary1 "$P/com.apple.dock.plist" 2>/dev/null && plutil -insert autohide -bool true "$P/com.apple.dock.plist" 2>/dev/null; then
    XENV=(CAPTURE_SECRETS=0); run "" capture
    check "F6 a real one-key binary plist (under 64 bytes) is captured" exists "$D/manifest/macos-defaults/com.apple.dock.plist"
    sandbox f6d; seed_home; rm -f "$P/com.apple.dock.plist"
    plutil -create binary1 "$P/com.apple.dock.plist" 2>/dev/null
    XENV=(CAPTURE_SECRETS=0); run "" capture
    check "F6 a real empty binary plist is dropped" absent "$D/manifest/macos-defaults/com.apple.dock.plist"
  else
    skip "F6 real binary plist checks need plutil -create"
  fi
else
  skip "F6 real binary plist checks need macOS"
fi

if [ "$MAC" = 1 ]; then
  # --- F7: a credential-bearing preference export is still imported ----------
  sandbox f7; seed_home
  printf '<?xml version="1.0"?><plist version="1.0"><dict><key>GitHubToken</key><string>%s</string><key>Theme</key><string>dark</string></dict></plist>\n' "$FAKE_TOKEN" > "$P/com.googlecode.iterm2.plist"
  run "$GOODIN" capture
  check "F7 capture withheld the credential-bearing export" absent "$D/manifest/app-prefs-com.googlecode.iterm2.plist"
  check "F7 the token is not in the data folder in plaintext" bash -c '! grep -rqF "$2" "$1"' _ "$D" "$FAKE_TOKEN"
  newhome_for_restore
  run "$PASS1\n" restore --yes --only secrets
  check "F7 restoring the bundle exits 0" rc_is 0
  check "F7 the preference domain was imported" test -f "$P/com.googlecode.iterm2.plist"
  check "F7 the import went through the journaled importer" awk -F '\t' '$1=="DEF" && $2=="app" && $3=="com.googlecode.iterm2" {f=1} END {exit !f}' "$(ls -d "$S"/restores/restore-*/journal.tsv | head -1)"
  check "F7 the export was not dropped into ~/.migration-machine" absent "$H/.migration-machine/withheld/manifest/app-prefs-com.googlecode.iterm2.plist"
  run "" undo --yes
  check "F7 undo removes the imported domain again" absent "$P/com.googlecode.iterm2.plist"

  # --- F8: a skipped secret file must not look like a finished step ----------
  sandbox f8; seed_home; seed_token
  run "$GOODIN" capture
  newhome_for_restore
  mkdir -p "$H/.zprofile"
  run "$PASS1\n" restore --yes --only secrets
  check "F8 a skipped credential file is not exit 0" bash -c '[ "$1" != 0 ]' _ "$RC"
  check "F8 the skipped file is named" out_has ".zprofile"
  check "F8 no receipt is written" absent "$S/receipts/secrets"
  check "F8 the other secrets were still restored" file_has "$H/.ssh/id_ed25519" "BEGIN OPENSSH"
  rmdir "$H/.zprofile"
  run "$PASS1\n" restore --yes --only secrets
  check "F8 once the obstruction is gone the step completes" rc_is 0
  check "F8 and the receipt is written" exists "$S/receipts/secrets"
else
  skip "F7-F8 need macOS (hdiutil)"
fi

printf '\n== review follow-ups, round 2 ==\n'

# --- G1: an ignored credential under a non-ASCII folder name is still found ----
sandbox g1
mkrepo intl pushed
printf 'private/\n' > "$H/code/intl/.gitignore"
gitq "$H/code/intl" add .gitignore; gitq "$H/code/intl" commit -m ignore; gitq "$H/code/intl" push
mkdir -p "$H/code/intl/private/配置"
echo 'TOKEN=SUPERSECRETVALUE' > "$H/code/intl/private/配置/.env"
XENV=(MIGRATE_APP_DIRS="$SB/none")
run "" audit
check "G1 a .env under a non-ASCII folder is flagged" out_has "private/配置/.env"
check "G1 the repository is not reported as safe (exit 3)" rc_is 3

# --- G2: commits kept only by a local tag ------------------------------------
sandbox g2
mkrepo tagged pushed
gitq "$H/code/tagged" checkout --detach
echo s > "$H/code/tagged/s.txt"; gitq "$H/code/tagged" add s.txt; gitq "$H/code/tagged" commit -m saved
gitq "$H/code/tagged" tag -a -m save local-save
gitq "$H/code/tagged" checkout main
mkrepo released pushed
gitq "$H/code/released" tag v1.0
XENV=(MIGRATE_APP_DIRS="$SB/none")
run "" audit
check "G2 a commit kept only by a local tag is flagged" out_has "1 commit(s) that only a tag keeps"
check "G2 the tag is named" out_has "local-save"
check "G2 a tag on a pushed commit is not flagged" out_lacks "~/code/released"

# --- G4: an identical file that lost its executable bit is restored -----------
sandbox g4; seed_home
mkdir -p "$H/bin"; printf '#!/bin/sh\necho hi\n' > "$H/bin/tool"; chmod 755 "$H/bin/tool"
printf '%s\n' '~/bin/tool' > "$D/capture-extra-paths.txt"
XENV=(CAPTURE_SECRETS=0); run "" capture
newhome_for_restore
mkdir -p "$H/bin"; printf '#!/bin/sh\necho hi\n' > "$H/bin/tool"; chmod 644 "$H/bin/tool"
run "" restore --plan --only extras
check "G4 the plan lists the permission change" out_has "(permissions only)"
run "" restore --yes --only extras
check "G4 default restore preserves the local mode" test ! -x "$H/bin/tool"
run "" restore --yes --only extras --replace-existing
check "G4 restore makes the tool executable again" test -x "$H/bin/tool"
run "" restore --plan --only extras
check "G4 a second plan has nothing to change for it" out_lacks "bin/tool"
run "" undo --yes
check "G4 undo puts the old permissions back" test ! -x "$H/bin/tool"
check "G4 and leaves the contents alone" file_has "$H/bin/tool" "echo hi"

# --- G5: retrying undo does not replay preference rollbacks that already ran ---
sandbox g5; seed_home
XENV=(CAPTURE_SECRETS=0); run "" capture
newhome_for_restore
run "" restore --yes
G5RUN="$(basename "$(ls -d "$S"/restores/restore-* | head -1)")"
check "G5 the restore imported the dock domain" exists "$P/com.apple.dock.plist"
echo '# my edit' >> "$H/.zshrc"
run "" undo --yes
check "G5 the first undo keeps the edited file (exit 3)" rc_is 3
check "G5 and deletes the domain that did not exist before" absent "$P/com.apple.dock.plist"
printf '<plist><dict><key>orientation</key><string>left</string></dict></plist>' > "$P/com.apple.dock.plist"
run "" undo --yes --force "$G5RUN"
check "G5 the forced retry finishes the edited file" absent "$H/.zshrc"
check "G5 and leaves the domain the app recreated since" file_has "$P/com.apple.dock.plist" "orientation"

if [ "$MAC" = 1 ] && command -v plutil >/dev/null 2>&1; then
  # --- G3: verify looks inside binary preference plists ----------------------
  sandbox g3; seed_home
  printf '<?xml version="1.0"?><plist version="1.0"><dict><key>GitHubToken</key><string>%s</string></dict></plist>\n' "$FAKE_TOKEN" > "$P/com.googlecode.iterm2.plist"
  plutil -convert binary1 "$P/com.googlecode.iterm2.plist"
  XENV=(CAPTURE_SECRETS=0 CAPTURE_SCAN=0); run "" capture
  check "G3 the binary export was captured in plaintext (scan off)" exists "$D/manifest/app-prefs-com.googlecode.iterm2.plist"
  run "" verify
  check "G3 verify flags the binary plist that holds a token (exit 3)" rc_is 3
  check "G3 and names it" out_has "manifest/app-prefs-com.googlecode.iterm2.plist"
  check "G3 without saying nothing was found" out_lacks "no credentials found in the plaintext files"
else
  skip "G3 needs macOS (plutil)"
fi

printf '\n== review follow-ups, round 3 ==\n'

# --- H1: a credential inside a read-only folder is still kept out of plaintext --
sandbox h1; seed_home
mkdir -p "$H/.config/nvim"
printf 'vim.g.token = "%s"\n' "$FAKE_TOKEN" > "$H/.config/nvim/init.lua"
chmod 555 "$H/.config/nvim"
XENV=(CAPTURE_SECRETS=0); run "" capture
check "H1 capture names the withheld file" out_has "~/.config/nvim/init.lua"
check "H1 the token is not in the data folder" bash -c '! grep -rqF "$2" "$1"' _ "$D" "$FAKE_TOKEN"
check "H1 the folder keeps its read-only mode" mode_is "$D/payload/config/nvim" "dr-xr-xr-x"
check "H1 no staging folder is left behind" bash -c 'ls "$1"/migcap.* >/dev/null 2>&1 && exit 1 || exit 0' _ "$TM"
chmod -R u+w "$SB"

# --- H1: a credential that still cannot be taken out stops the capture ---------
sandbox h1b; seed_home; seed_token
mkdir -p "$SB/xbin"
cat > "$SB/xbin/rm" <<'EOF'
#!/bin/sh
for a in "$@"; do case "$a" in */migcap.*/payload/*/.zprofile) exit 1 ;; esac; done
exec /bin/rm "$@"
EOF
chmod +x "$SB/xbin/rm"
XENV=(CAPTURE_SECRETS=0 PATH="$SB/xbin:$FAKEBIN:$T/bin:/usr/bin:/bin:/usr/sbin:/sbin")
run "" capture
check "H1 a credential left in plaintext fails the capture (exit 1)" rc_is 1
check "H1 it says which file and why" out_has "could not take ~/.zprofile out of the plaintext copy"
check "H1 nothing was published" absent "$D/SHA256SUMS"
check "H1 the token never reached the data folder" bash -c '! grep -rqF "$2" "$1"' _ "$D" "$FAKE_TOKEN"
check "H1 the plaintext staging copy is removed" bash -c 'ls "$1"/migcap.* >/dev/null 2>&1 && exit 1 || exit 0' _ "$TM"

# --- H3: a receipt for one bundle does not vouch for another -------------------
fresh_capture h3
mkdir -p "$D/secrets"; echo 'bundle one' > "$D/secrets/secrets.dmg"; reseal
mkdir -p "$S/receipts"
printf '2026-01-01T00:00:00 %s restored from %s\n' "$(sha_of "$D/secrets/secrets.dmg")" "$D/secrets/secrets.dmg" > "$S/receipts/secrets"
XENV=()
run "" provision -m example-homebrew --only secrets --dry-run --ui cli
check "H3 the bundle that was restored counts as done" out_has "Already set"
run "" doctor
check "H3 doctor confirms it" out_has "the encrypted bundle was restored on this Mac"
echo 'bundle two' > "$D/secrets/secrets.dmg"; reseal
run "" provision -m example-homebrew --only secrets --dry-run --ui cli
check "H3 a newer bundle is not taken as restored" out_has "Would run"
check "H3 and is not reported as already set" out_lacks "Already set"
run "" doctor
check "H3 doctor says this bundle has not been restored" out_has "is for a different encrypted bundle"
printf '2026-01-01T00:00:00 restored from %s\n' "$D/secrets/secrets.dmg" > "$S/receipts/secrets"
run "" provision -m example-homebrew --only secrets --dry-run --ui cli
check "H3 a receipt without a digest does not count" out_has "Would run"

if [ "$MAC" = 1 ]; then
  # --- H2: a private folder in the bundle is not restored world-readable -------
  sandbox h2; seed_home
  mkdir -p "$H/.private-service/team"
  echo 'api_key=abc' > "$H/.private-service/creds"; chmod 644 "$H/.private-service/creds"
  echo 'notes' > "$H/.private-service/team/notes"
  chmod 750 "$H/.private-service/team"; chmod 700 "$H/.private-service"
  printf '%s\n' '~/.private-service' > "$D/secrets-extra-paths.txt"
  run "$GOODIN" capture
  newhome_for_restore
  H2_UMASK="$(umask)"; umask 022
  run "$PASS1\n" restore --yes --only secrets
  umask "$H2_UMASK"
  check "H2 restoring the bundle exits 0" rc_is 0
  check "H2 a private folder stays private (700)" mode_is "$H/.private-service" "drwx------"
  check "H2 a group-only folder keeps its limits (750)" mode_is "$H/.private-service/team" "drwxr-x---"
  check "H2 the credential is restored" file_has "$H/.private-service/creds" "api_key"
  check "H2 the receipt names the bundle it restored" \
    bash -c '[ "$(awk "NR == 1 { print \$2 }" "$1")" = "$2" ]' _ "$S/receipts/secrets" "$(sha_of "$D/secrets/secrets.dmg")"
else
  skip "H2 needs macOS (hdiutil)"
fi

printf '\n== review follow-ups, round 4 ==\n'

# --- I1: undoing an older run never throws away a later run's preference import --
undo_world i1
run "" restore --yes --only macos
echo '<plist><dict><key>local</key><string>SECONDDOCK</string></dict></plist>' > "$D/manifest/macos-defaults/com.apple.dock.plist"; reseal
run "" restore --yes --only macos
check "I1 two preference runs were journaled" test "$(nruns)" = 2
R1="$(run_id 1)"; R2="$(run_id 2)"
run "" undo --dry-run --all
check "I1 --all --dry-run knows the newer run releases the domain first" out_lacks "KEEP"
check "I1 and it would finish cleanly (exit 0)" rc_is 0
run "" undo --yes "$R1"
check "I1 undoing the OLDER run keeps a domain the later run imported (exit 3)" rc_is 3
check "I1 the later run's preferences are untouched" file_has "$P/com.apple.dock.plist" "SECONDDOCK"
check "I1 the later run is named" out_has "a later restore, $R2, imported it too"
run "" undo --list
check "I1 --list says the older run has kept items" out_has "item(s) kept"
run "" undo --yes
check "I1 plain undo then takes the later run" out_has "$R2"
check "I1 which puts back what the older run imported" file_has "$P/com.apple.dock.plist" "autohide"
run "" undo --yes "$R1"
check "I1 then the older run can finish (exit 0)" rc_is 0
check "I1 and the original preferences are back" file_has "$P/com.apple.dock.plist" "OLDDOCK"

undo_world i1f
run "" restore --yes --only macos
echo '<plist><dict><key>local</key><string>SECONDDOCK</string></dict></plist>' > "$D/manifest/macos-defaults/com.apple.dock.plist"; reseal
run "" restore --yes --only macos
R1="$(run_id 1)"
run "" undo --yes --force "$R1"
check "I1 --force replaces it anyway (exit 0)" rc_is 0
check "I1 --force put back the original preferences" file_has "$P/com.apple.dock.plist" "OLDDOCK"
check "I1 --force saved the later run's preferences first" file_has "$S/restores/$R1/undo-overwritten/.defaults/com.apple.dock.plist" "SECONDDOCK"

# --- I2: npm globals go into the node a new terminal starts (nvm's default) ------
fresh_capture i2
printf 'typescript\n' > "$D/manifest/toolchains/npm-global.txt"; reseal
newhome_for_restore
mkdir -p "$H/.nvm/versions/node/v20.1.0/bin" "$SB/node18/bin"
cp "$FAKENVM" "$H/.nvm/nvm.sh"
printf '#!/bin/sh\nexit 0\n' > "$H/.nvm/versions/node/v20.1.0/bin/node"
printf '#!/bin/sh\necho "npm20 $*" >> "$FAKE_LOG"\n' > "$H/.nvm/versions/node/v20.1.0/bin/npm"
printf '#!/bin/sh\necho "npm18 $*" >> "$FAKE_LOG"\n' > "$SB/node18/bin/npm"
chmod +x "$H/.nvm/versions/node/v20.1.0/bin/node" "$H/.nvm/versions/node/v20.1.0/bin/npm" "$SB/node18/bin/npm"
XENV=(PATH="$SB/node18/bin:$FAKEBIN:$T/bin:/usr/bin:/bin:/usr/sbin:/sbin")
run "" restore --plan --only toolchains
check "I2 the plan names the node the globals go into" out_has "into node 20"
run "" restore --yes --only toolchains
check "I2 toolchains finish cleanly" rc_is 0
check "I2 the globals are installed with the restored default's npm" file_has "$FL" "npm20 install -g typescript"
check "I2 not with the npm this process inherited" bash -c '! grep -q "npm18 install" "$1"' _ "$FL"
rm -f "$H/.nvm/versions/node/v20.1.0/bin/node"; : > "$FL"
run "" restore --yes --only toolchains
check "I2 a default nvm cannot find is a warning (exit 3)" rc_is 3
check "I2 the reason is given" out_has "nvm could not find node 20"
check "I2 and nothing is installed into the wrong node" bash -c '! grep -q "install -g" "$1"' _ "$FL"

# --- I3: git config cannot hide work from the audit -----------------------------
sandbox i3
mkrepo quiet pushed; echo 'work' > "$H/code/quiet/important-work.txt"
gitq "$H/code/quiet" config status.showUntrackedFiles no
mkrepo broken pushed; printf 'junk' > "$H/code/broken/.git/index"
XENV=(MIGRATE_APP_DIRS="$SB/none")
run "" audit
check "I3 findings exit 3" rc_is 3
check "I3 an untracked file is found with status.showUntrackedFiles=no" out_has "~/code/quiet"
check "I3 and counted" out_has "1 uncommitted file(s)"
check "I3 a status that fails is reported, not read as clean" out_has "uncommitted changes: could not be checked"

# --- I4: only the exact image this command opened is ejected --------------------
sandbox i4
mkdir -p "$SB/hd" "$SB/caps/current/secrets" "$SB/caps/other/secrets"; ln -s "$SB/caps" "$SB/link"
printf '#!/bin/sh\ncase "$1" in\n  info) cat "$FAKE_HD_INFO" ;;\n  attach) exit 0 ;;\n  *) echo "hdiutil $*" >> "$FAKE_LOG" ;;\nesac\n' > "$SB/hd/hdiutil"; chmod +x "$SB/hd/hdiutil"
hd_info() { printf '================================================\nimage-path      : %s\nimage-alias     : %s\n/dev/%s\tGUID_partition_scheme\t\n/dev/%ss1\tApple_HFS\t\n' "$1" "$1" "$2" "$2"; }
hd() { env -i HOME="$H" TMPDIR="$TM" PATH="$SB/hd:/usr/bin:/bin" FAKE_LOG="$FL" FAKE_HD_INFO="$SB/info" "$BASH" -c "$1" _ "$REPO" "$2"; }
hd_info "$SB/caps/other/secrets/secrets.dmg" disk9 > "$SB/info"
hd '. "$1/lib/common.sh"; eject_image "$2"' "$SB/caps/current/secrets/secrets.dmg"
check "I4 another capture's open bundle is not ejected" bash -c '! grep -q detach "$1"' _ "$FL"
hd_info "$SB/link/current/secrets/secrets.dmg" disk7 > "$SB/info"
hd '. "$1/lib/common.sh"; eject_image "$2"' "$SB/caps/current/secrets/secrets.dmg"
check "I4 the same file opened through a symlinked folder is ejected" file_has "$FL" "hdiutil detach /dev/disk7"
out="$(printf 'pw\n' | hd '. "$1/lib/common.sh"; LOG=/dev/null; attach_bundle "$2" m >/dev/null 2>&1; printf "[%s]" "${_CLEAN_IMAGES[*]-}"' "$SB/caps/current/secrets/secrets.dmg")"
check "I4 an opened bundle is left to its mount point, not ejected by file at exit" test "$out" = "[]"

# --- I5: hdiutil create leaving the new bundle attached is not "not encrypted" ----
# Seen on a busy Mac: create returned while its helper still held the image attached,
# isencrypted failed, capture threw the bundle away as "NOT encrypted" and left it
# attached (unlocked) after it exited. The stand-in hdiutil does the same on purpose.
if [ "$MAC" = 1 ]; then
  sandbox i5; seed_home; seed_token
  mkdir -p "$SB/hdw"
  cat > "$SB/hdw/hdiutil" <<'HDW'
#!/bin/bash
real=/usr/bin/hdiutil
case "$1" in
  create)
    pw="$(cat)"; printf '%s' "$pw" | "$real" "$@" || exit $?
    printf '%s' "$pw" | "$real" attach -nomount -stdinpass "${@: -1}" 2>/dev/null | awk '/^\/dev\/disk/ {print $1; exit}' > "$HDW_DEV" ;;
  isencrypted)
    if "$real" info 2>/dev/null | grep -qF -- "$2"; then echo "hdiutil: isencrypted failed - Resource busy" >&2; exit 1; fi
    exec "$real" "$@" ;;
  *) exec "$real" "$@" ;;
esac
HDW
  chmod +x "$SB/hdw/hdiutil"
  XENV=(PATH="$SB/hdw:$FAKEBIN:$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" HDW_DEV="$SB/hdw.dev")
  run "$GOODIN" capture
  check "I5 the stand-in really left the new bundle attached" test -s "$SB/hdw.dev"
  check "I5 capture detaches it and keeps the bundle (exit 3)" rc_is 3
  check "I5 the encrypted bundle exists" exists "$D/secrets/secrets.dmg"
  check "I5 nothing of this capture is left attached" bash -c '! hdiutil info 2>/dev/null | grep -qF -- "$1"' _ "$SB/"
  # Never leave a test image attached on the machine running the tests.
  dev="$(cat "$SB/hdw.dev" 2>/dev/null)"
  if [ -n "$dev" ] && hdiutil info 2>/dev/null | awk -v d="$dev" '/^image-path/ {ip=$0} $1 == d {print ip; exit}' | grep -qF -- "$SB/"; then
    hdiutil detach -force "$dev" >/dev/null 2>&1
  fi
else
  skip "I5 needs macOS (hdiutil)"
fi

printf '\n== review follow-ups, round 5 ==\n'

# --- J1: a bundle that failed is not "no bundle" --------------------------------
# A stand-in hdiutil that always fails, so this runs on any OS.
sandbox j1; seed_home; seed_token
mkdir -p "$SB/nohd"; printf '#!/bin/sh\necho "hdiutil: create failed (stand-in)" >&2\nexit 1\n' > "$SB/nohd/hdiutil"; chmod +x "$SB/nohd/hdiutil"
XENV=(PATH="$SB/nohd:$FAKEBIN:$T/bin:/usr/bin:/bin:/usr/sbin:/sbin")
run "$GOODIN" capture
check "J1 a capture whose bundle could not be built fails (exit 1)" rc_is 1
check "J1 and its report says the bundle failed" file_has "$D/manifest/capture-report.txt" "encrypted bundle: failed"
check "J1 the credential file is not in plaintext" bash -c '! grep -rqF "$2" "$1"' _ "$D" "$FAKE_TOKEN"
newhome_for_restore; XENV=()
run "" restore --yes --only secrets
check "J1 restoring its secrets fails instead of skipping (exit 1)" rc_is 1
check "J1 the reason is given" out_has "could not build the encrypted secrets bundle"
check "J1 restore reports FAILED, not COMPLETE" out_has "Result: FAILED"
run "" verify
check "J1 verify names the failed bundle" out_has "could not build the encrypted secrets bundle"
run "" doctor
check "J1 doctor names the failed bundle" out_has "could not build the encrypted secrets bundle"
out="$(env -i HOME="$H" PATH="/usr/bin:/bin" MIGRATION_DATA="$D" MIGRATE_ROOT="$REPO" MIGRATE_STATE_DIR="$S" "$BASH" "$REPO/steps/secrets.sh" 2>&1)"; rc=$?
check "J1 the provision step fails too (exit 1)" test "$rc" = 1
check "J1 and says why" bash -c 'printf "%s\n" "$1" | grep -qF "could not build the encrypted secrets bundle"' _ "$out"

# --- K1: an opened bundle whose volume unmounted but whose disk stayed attached ----
# Seen on a busy Mac: detaching the opened bundle by its mount point failed after the
# volume had gone, restore warned, and the unlocked disk stayed attached after exit
# because nothing detached it by disk. The stand-in hdiutil does that on every detach
# by mount point: it unmounts the volume, leaves the disk, and reports it busy.
k1_attached() { hdiutil info 2>/dev/null | grep -qF -- "$SB/"; }
if [ "$MAC" = 1 ]; then
  sandbox k1; seed_home; seed_token
  mkdir -p "$SB/hdu"
  cat > "$SB/hdu/hdiutil" <<'HDU'
#!/bin/bash
if [ "$1" = detach ]; then
  t="${@: -1}"
  case "$t" in
    /dev/*) ;;
    *) /usr/sbin/diskutil unmount "$t" >/dev/null 2>&1 && echo "unmounted $t" >> "$HDU_LOG"
       echo "hdiutil: couldn't eject \"disk\" - Resource busy" >&2; exit 16 ;;
  esac
fi
exec /usr/bin/hdiutil "$@"
HDU
  chmod +x "$SB/hdu/hdiutil"
  XENV=(PATH="$SB/hdu:$FAKEBIN:$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" HDU_LOG="$SB/hdu.log")
  run "$GOODIN" capture
  check "K1 capture keeps its checked bundle (exit 3)" rc_is 3
  check "K1 the stand-in really unmounted the checked bundle and reported it busy" file_has "$SB/hdu.log" "unmounted"
  check "K1 capture leaves nothing of it attached" bash -c '! hdiutil info 2>/dev/null | grep -qF -- "$1"' _ "$SB/"
  newhome_for_restore; XENV=(PATH="$SB/hdu:$FAKEBIN:$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" HDU_LOG="$SB/hdu.log")
  : > "$SB/hdu.log"
  run "$PASS1\n" restore --yes --only secrets
  check "K1 the stand-in really left the opened bundle's disk attached" file_has "$SB/hdu.log" "unmounted"
  check "K1 restore ejects the disk and completes (exit 0)" rc_is 0
  check "K1 the secrets were restored" file_has "$H/.ssh/id_ed25519" "BEGIN OPENSSH"
  check "K1 restore leaves nothing of the bundle attached" bash -c '! hdiutil info 2>/dev/null | grep -qF -- "$1"' _ "$SB/"
  run "$PASS1\n" verify --secrets
  check "K1 verify --secrets opens the bundle" out_has "passphrase opened the bundle"
  check "K1 and does not warn that it stayed open" bash -c '! printf "%s\n" "$1" | grep -qF "could not detach"' _ "$OUT"
  check "K1 verify leaves nothing of it attached" bash -c '! hdiutil info 2>/dev/null | grep -qF -- "$1"' _ "$SB/"
  XENV=()
  # Never leave a test image attached on the machine running the tests.
  if k1_attached; then
    hdiutil info 2>/dev/null | awk -v sb="$SB/" '/^image-path/ {ip = $0; seen = 0; next}
      !seen && index(ip, sb) && $1 ~ /^\/dev\/disk[0-9]+$/ {print $1; seen = 1}' |
      while read -r dev; do hdiutil detach -force "$dev" >/dev/null 2>&1; done
  fi
else
  skip "K1 needs macOS (hdiutil)"
fi

printf '\n== review follow-ups, round 6 ==\n'

# --- L1: a recapture whose bundle failed does not publish the earlier bundle -------
# An earlier capture's secrets.dmg stayed in the data folder, was checksummed with the
# new capture, and restore used it: the older keys came back and secrets said COMPLETE.
sandbox l1; seed_home; seed_token
if [ "$MAC" = 1 ]; then
  run "$GOODIN" capture
  check "L1 the first capture made a bundle" exists "$D/secrets/secrets.dmg"
else
  mkdir -p "$D/secrets"; printf 'an earlier bundle\n' > "$D/secrets/secrets.dmg"
fi
cp -p "$D/secrets/secrets.dmg" "$SB/earlier.dmg"
mkdir -p "$SB/nohd"; printf '#!/bin/sh\necho "hdiutil: create failed (stand-in)" >&2\nexit 1\n' > "$SB/nohd/hdiutil"; chmod +x "$SB/nohd/hdiutil"
XENV=(PATH="$SB/nohd:$FAKEBIN:$T/bin:/usr/bin:/bin:/usr/sbin:/sbin")
run "$GOODIN" capture
check "L1 a recapture whose bundle fails exits 1" rc_is 1
check "L1 the earlier bundle is no longer in the data folder" absent "$D/secrets/secrets.dmg"
check "L1 it was moved to this Mac's state folder, not deleted" bash -c 'cmp -s "$1" "$2"/earlier-bundles/secrets-*.dmg' _ "$SB/earlier.dmg" "$S"
check "L1 capture says where it went" out_has "earlier-bundles"
check "L1 SHA256SUMS lists no secrets bundle" bash -c '! grep -qF "secrets/secrets.dmg" "$1/SHA256SUMS"' _ "$D"
newhome_for_restore; XENV=()
run "$PASS1\n" restore --yes --only secrets
check "L1 restoring its secrets fails (exit 1)" rc_is 1
check "L1 with the reason" out_has "could not build the encrypted secrets bundle"
check "L1 the earlier capture's key is not restored" absent "$H/.ssh/id_ed25519"
check "L1 no secrets receipt is written" absent "$S/receipts/secrets"
# A folder published before this fix still holds the earlier bundle next to the report.
cp -p "$SB/earlier.dmg" "$D/secrets/secrets.dmg"; reseal
run "$PASS1\n" restore --yes --only secrets
check "L1 an earlier bundle left in a failed capture's folder is not restored (exit 1)" rc_is 1
check "L1 it is named as an earlier capture's" out_has "left by an earlier capture"
check "L1 and still no key comes back" absent "$H/.ssh/id_ed25519"
run "" verify
check "L1 verify fails it too" out_has "left by an earlier capture"
run "" doctor
check "L1 doctor fails it too" out_has "left by an earlier capture"
out="$(env -i HOME="$H" PATH="/usr/bin:/bin" MIGRATION_DATA="$D" MIGRATE_ROOT="$REPO" MIGRATE_STATE_DIR="$S" "$BASH" "$REPO/steps/secrets.sh" 2>&1)"; rc=$?
check "L1 the provision step fails (exit 1)" test "$rc" = 1
mkdir -p "$S/receipts"; printf '2026-01-01T00:00:00 %s restored from x\n' "$(sha_of "$D/secrets/secrets.dmg")" > "$S/receipts/secrets"
check "L1 and its check does not pass on a receipt for the earlier bundle" \
  bash -c '! env -i HOME="$1" PATH=/usr/bin:/bin MIGRATION_DATA="$2" MIGRATE_STATE_DIR="$3" "$4" "$5/steps/secrets.sh" --check' _ "$H" "$D" "$S" "$BASH" "$REPO"

# --- L2: --all --dry-run previews a file two runs changed as a real undo does it ---
undo_world l2
run "" restore --yes --only dotfiles --replace-existing
echo 'second version' > "$D/payload/dotfiles/.zshrc"; reseal
run "" restore --yes --only dotfiles --replace-existing
check "L2 two runs changed .zshrc" test "$(nruns)" = 2
before_h="$(snap "$H")"
run "" undo --all --dry-run
check "L2 --all --dry-run keeps nothing" out_lacks "KEEP"
check "L2 it would finish cleanly (exit 0)" rc_is 0
check "L2 it restores .zshrc in both runs" bash -c '[ "$(printf "%s\n" "$1" | grep -c "RESTORE  *~/.zshrc$")" = 2 ]' _ "$OUT"
check "L2 the preview changed nothing" test "$before_h" = "$(snap "$H")"
run "" undo --yes --all
check "L2 the real undo agrees (exit 0)" rc_is 0
check "L2 and the original .zshrc is back" file_has "$H/.zshrc" "old content"

printf '\n== review follow-ups, round 7 ==\n'

# --- N1: capture never writes through a linked folder into the live home ----------
# With ~/.ssh a link to a folder elsewhere, the staging copy kept the link, and moving
# a credential-bearing ~/.ssh/config into it replaced the live config. A stand-in
# hdiutil that fails still lets staging and the credential scan run, on any OS.
sandbox n1; seed_home
mv "$H/.ssh" "$SB/realssh"; ln -s "$SB/realssh" "$H/.ssh"
printf 'Host work\n  # deploy token %s\n' "$FAKE_TOKEN" > "$SB/ssh-config-real"
rm -f "$SB/realssh/config"; ln -s "$SB/ssh-config-real" "$SB/realssh/config"
mkdir -p "$H/.private-service" "$SB/realteam"; echo 'k=1' > "$SB/realteam/key"
ln -s "$SB/realteam" "$H/.private-service/team"
printf '%s\n' '~/.private-service' '~/.private-service/team' > "$D/secrets-extra-paths.txt"
before="$(snap "$SB/realssh")$(snap "$SB/realteam")"
mkdir -p "$SB/nohd"; printf '#!/bin/sh\necho "hdiutil: create failed (stand-in)" >&2\nexit 1\n' > "$SB/nohd/hdiutil"; chmod +x "$SB/nohd/hdiutil"
XENV=(PATH="$SB/nohd:$FAKEBIN:$T/bin:/usr/bin:/bin:/usr/sbin:/sbin")
run "$GOODIN" capture
XENV=()
check "N1 the live ~/.ssh/config is still a link" test -L "$SB/realssh/config"
check "N1 nothing in the folders the links point to changed" test "$before" = "$(snap "$SB/realssh")$(snap "$SB/realteam")"
check "N1 nothing was copied into a linked folder" absent "$SB/realteam/team"
check "N1 the token is not in the data folder in plaintext" bash -c '! grep -rqF "$2" "$1"' _ "$D" "$FAKE_TOKEN"
if [ "$MAC" = 1 ]; then
  sandbox n1m; seed_home
  mv "$H/.ssh" "$SB/realssh"; ln -s "$SB/realssh" "$H/.ssh"
  run "$GOODIN" capture
  check "N1 a capture with a linked ~/.ssh makes its bundle" exists "$D/secrets/secrets.dmg"
  newhome_for_restore
  run "$PASS1\n" restore --yes --only secrets
  check "N1 the keys in the linked ~/.ssh are restored" file_has "$H/.ssh/id_ed25519" "BEGIN OPENSSH"
  check "N1 into a real folder, not a link back to the old Mac's folder" bash -c '[ -d "$1" ] && [ ! -L "$1" ]' _ "$H/.ssh"
else
  skip "N1 bundle round trip needs macOS (hdiutil)"
fi

# --- N2: a credential that is readable by others here is not "already restored" ---
if [ "$MAC" = 1 ]; then
  sandbox n2; seed_home
  mkdir -p "$H/.private-service"; echo 'api_key=abc' > "$H/.private-service/creds"; chmod 600 "$H/.private-service/creds"
  printf '%s\n' '~/.private-service' > "$D/secrets-extra-paths.txt"
  run "$GOODIN" capture
  newhome_for_restore
  mkdir -p "$H/.private-service"; echo 'api_key=abc' > "$H/.private-service/creds"; chmod 644 "$H/.private-service/creds"
  run "$PASS1\n" restore --yes --only secrets --replace-existing
  check "N2 restoring the bundle exits 0" rc_is 0
  check "N2 the credential is private again (600)" mode_is "$H/.private-service/creds" "-rw-------"
  check "N2 the change went through the journal" awk -F '\t' -v d="$H/.private-service/creds" '$1 == "CHG" && $3 == d {f = 1} END {exit !f}' "$(ls -d "$S"/restores/restore-*/journal.tsv | head -1)"
else
  skip "N2 needs macOS (hdiutil)"
fi

# --- N3: a change the undo journal could not record is rolled back --------------
# A stand-in cp turns the run's journal into a folder just before the first file is
# copied into place, so recording that change fails (even for root).
undo_world n3
mkdir -p "$SB/jcp"
cat > "$SB/jcp/cp" <<'JCP'
#!/bin/bash
for a; do last="$a"; done
case "$last" in
  *.migrate-tmp.*|*/.migrate.??????)
    for j in "$MIGRATE_STATE_DIR"/restores/*/journal.tsv; do
      [ -f "$j" ] && rm -f "$j" && mkdir "$j"
    done ;;
esac
exec /bin/cp "$@"
JCP
chmod +x "$SB/jcp/cp"
before_h="$(snap "$H")"
XENV=(PATH="$SB/jcp:$FAKEBIN:$T/bin:/usr/bin:/bin:/usr/sbin:/sbin")
run "" restore --yes --only dotfiles --replace-existing
XENV=()
check "N3 a restore whose undo journal cannot be written fails (exit 1)" rc_is 1
check "N3 it says why" out_has "could not write the undo journal"
check "N3 an added dotfile it could not record is not left behind" absent "$H/.gitconfig"
check "N3 a replaced dotfile it could not record is put back" file_has "$H/.zshrc" "old content"
check "N3 the home folder is exactly as it was" test "$before_h" = "$(snap "$H")"

printf '\n== review follow-ups, round 8 ==\n'

# --- P1: a file whose name has a line break is never published unscanned ----------
# The scanner lists paths one per line, so such a name was split into names that do
# not exist, "withheld" as nothing, and the token went out in plaintext.
sandbox p1; seed_home
mkdir -p "$H/.config/nvim" "$D/payload/config/nvim"
echo 'set number' > "$H/.config/nvim/init.vim"
printf 'token = "%s"\n' "$FAKE_TOKEN" > "$H/.config/nvim/private"$'\n'"settings"
echo 'x' > "$H/.config/nvim/tab"$'\t'"name.lua"
printf 'token = "%s"\n' "$FAKE_TOKEN" > "$D/payload/config/nvim/left"$'\n'"over"
XENV=(CAPTURE_SECRETS=0)
run "" capture
XENV=()
check "P1 the token is not in the data folder in plaintext" bash -c '! grep -rqF "$2" "$1"' _ "$D" "$FAKE_TOKEN"
check "P1 no name with a line break or a tab is published" bash -c '[ -z "$(find "$1" -name "*$2*" -o -name "*$3*")" ]' _ "$D" $'\n' $'\t'
check "P1 capture says it left them out" out_has "whose name contains a line break or a tab"
check "P1 one an earlier capture left is gone" bash -c '[ ! -e "$1" ]' _ "$D/payload/config/nvim/left"$'\n'"over"
check "P1 an ordinary file beside them is still captured" file_has "$D/payload/config/nvim/init.vim" "set number"
check "P1 the files on this Mac are untouched" file_has "$H/.config/nvim/private"$'\n'"settings" "$FAKE_TOKEN"
check "P1 the published folder verifies" bash -c 'cd "$1" && shasum -a 256 -c SHA256SUMS >/dev/null 2>&1' _ "$D"

# --- P2: undo puts back permissions that the restore changed ---------------------
# Same bytes, only the mode differs: the restore makes ~/.zshrc private as on the old
# Mac, and undo must make it 644 again rather than call it "already as before".
sandbox p2; seed_home; chmod 600 "$H/.zshrc"
XENV=(CAPTURE_SECRETS=0); run "" capture; XENV=()
newhome_for_restore
echo 'export EDITOR=vim' > "$H/.zshrc"; chmod 644 "$H/.zshrc"
run "" restore --yes --only dotfiles --replace-existing
check "P2 the restore made ~/.zshrc private" mode_is "$H/.zshrc" "-rw-------"
run "" undo --all --dry-run
check "P2 the preview says it will be restored" out_has "RESTORE"
check "P2 the preview leaves the file alone" mode_is "$H/.zshrc" "-rw-------"
run "" undo --yes
check "P2 undo exits 0" rc_is 0
check "P2 undo puts the old permissions back (644)" mode_is "$H/.zshrc" "-rw-r--r--"
check "P2 with the same content" file_has "$H/.zshrc" "EDITOR=vim"
check "P2 and does not call it already as before" out_has "0 already as before"

# --- P3: doctor reads the permissions of what a link points to ------------------
sandbox p3
mkdir -p "$SB/keys"; chmod 700 "$SB/keys"; ln -s "$SB/keys" "$H/.ssh"
echo 'k' > "$SB/keys/id_ed25519"; chmod 600 "$SB/keys/id_ed25519"
echo 'k' > "$SB/rsa-key"; chmod 600 "$SB/rsa-key"; ln -s "$SB/rsa-key" "$SB/keys/id_rsa"
XENV=(MIGRATION_DATA="$SB/nodata")
run "" doctor
check "P3 a linked private ~/.ssh is private" out_has "~/.ssh is private (700)"
check "P3 linked keys are checked where they point" out_has "2 SSH private key(s), all mode 600"
check "P3 no permission failure is reported" out_lacks "Run: chmod"
chmod 644 "$SB/rsa-key"
run "" doctor
check "P3 a loose key behind a link still fails (exit 1)" rc_is 1
check "P3 with the fix" out_has "chmod 600 ~/.ssh/id_rsa"
XENV=()

# --- P4: audit searches a folder of code that is a link -------------------------
sandbox p4
mkdir -p "$SB/disk/clients/proj" "$SB/disk/code/app"
for r in "$SB/disk/clients/proj" "$SB/disk/code/app"; do
  gitq "$r" init; echo one > "$r/a.txt"; gitq "$r" add a.txt; gitq "$r" commit -m one; echo new > "$r/wip.txt"
done
ln -s "$SB/disk/clients" "$H/clients"; ln -s "$SB/disk/code" "$H/code"
XENV=(MIGRATE_APP_DIRS="$SB/none")
run "" audit --root "$H/clients"
XENV=()
check "P4 a linked --root is searched" out_has "~/clients/proj"
check "P4 a linked ~/code is searched" out_has "~/code/app"
check "P4 their uncommitted work is reported" out_has "1 uncommitted file(s)"

printf '\n== review follow-ups, round 9 ==\n'

# --- Q1: a secret lands private even in a folder that is already open here --------
if [ "$MAC" = 1 ]; then
  sandbox q1; seed_home
  mkdir -p "$H/.private-service"; chmod 700 "$H/.private-service"
  echo 'api_key=abc' > "$H/.private-service/creds"; echo 'shared=1' > "$H/.private-service/shared"
  chmod 644 "$H/.private-service/creds" "$H/.private-service/shared"
  printf '%s\n' '~/.private-service' > "$D/secrets-extra-paths.txt"
  run "$GOODIN" capture
  newhome_for_restore
  mkdir -p "$H/.private-service"; chmod 755 "$H/.private-service"
  echo 'shared=1' > "$H/.private-service/shared"; chmod 644 "$H/.private-service/shared"
  run "$PASS1\n" restore --yes --only secrets --replace-existing
  check "Q1 restoring the bundle exits 0" rc_is 0
  check "Q1 a new credential in an open folder is private (600)" mode_is "$H/.private-service/creds" "-rw-------"
  check "Q1 an identical file that others could read is made private too" mode_is "$H/.private-service/shared" "-rw-------"
  check "Q1 the folder that was already here is not changed" mode_is "$H/.private-service" "drwxr-xr-x"
  check "Q1 the public key keeps its usual 644" mode_is "$H/.ssh/id_ed25519.pub" "-rw-r--r--"
  run "$PASS1\n" restore --yes --only secrets
  check "Q1 a second restore finds nothing to change" bash -c '[ "$(ls -d "$1"/restores/restore-* | wc -l | tr -d " ")" = 1 ]' _ "$S"
  # The journal should reflect the final public key mode.
  run "" undo --yes
  check "Q1 undo exits 0" rc_is 0
  check "Q1 undo keeps nothing it restored" out_has "0 kept"
  check "Q1 undo removes the restored public key" absent "$H/.ssh/id_ed25519.pub"
  check "Q1 and puts the identical file back as it was (644)" mode_is "$H/.private-service/shared" "-rw-r--r--"
else
  skip "Q1 needs macOS (hdiutil)"
fi

# --- Q2: a chmod since the restore counts as an edit ---------------------------
undo_world q2
run "" restore --yes --only dotfiles --replace-existing
check "Q2 the restore replaced ~/.zshrc" file_has "$H/.zshrc" "EDITOR=vim"
chmod 600 "$H/.zshrc"
run "" undo --yes
check "Q2 undo keeps a file whose permissions you changed" out_has "edited since the restore"
check "Q2 its content is untouched" file_has "$H/.zshrc" "EDITOR=vim"
check "Q2 and so are its permissions" mode_is "$H/.zshrc" "-rw-------"
run "" undo --yes --force "$(run_id 1)"
check "Q2 --force puts the old file back" file_has "$H/.zshrc" "old content"
check "Q2 after saving your version" bash -c 'grep -qF "EDITOR=vim" "$1"/restores/*/undo-overwritten/.zshrc' _ "$S"

# --- Q3: recapturing never writes through a link an earlier capture published ---
sandbox q3; seed_home
mkdir -p "$H/.config/nvim" "$SB/dotfiles/lua"
echo 'linked = true' > "$SB/dotfiles/init.lua"; echo 'mod = 1' > "$SB/dotfiles/lua/mod.lua"
ln -s "$SB/dotfiles/init.lua" "$H/.config/nvim/init.lua"; ln -s "$SB/dotfiles/lua" "$H/.config/nvim/lua"
XENV=(CAPTURE_SECRETS=0); run "" capture; XENV=()
check "Q3 the first capture keeps them as links" bash -c '[ -L "$1/init.lua" ] && [ -L "$1/lua" ]' _ "$D/payload/config/nvim"
before="$(snap "$SB/dotfiles")"
rm "$H/.config/nvim/init.lua" "$H/.config/nvim/lua"; mkdir "$H/.config/nvim/lua"
echo 'local = true' > "$H/.config/nvim/init.lua"; echo 'mod = 2' > "$H/.config/nvim/lua/mod.lua"
XENV=(CAPTURE_SECRETS=0); run "" capture; XENV=()
check "Q3 the files the old links point to are unchanged" test "$before" = "$(snap "$SB/dotfiles")"
check "Q3 the data folder now has the real file" bash -c '[ ! -L "$1" ] && grep -q "local = true" "$1"' _ "$D/payload/config/nvim/init.lua"
check "Q3 and the real folder" bash -c '[ ! -L "$1" ] && grep -q "mod = 2" "$1/mod.lua"' _ "$D/payload/config/nvim/lua"
check "Q3 the published folder verifies" bash -c 'cd "$1" && shasum -a 256 -c SHA256SUMS >/dev/null 2>&1' _ "$D"

# --- Q4: --diff hides a password stored in a plist on this Mac ------------------
sandbox q4; seed_home
mkdir -p "$H/.config/nvim"
printf '<?xml version="1.0"?>\n<plist version="1.0">\n<dict>\n\t<key>theme</key>\n\t<string>dark</string>\n</dict>\n</plist>\n' > "$H/.config/nvim/settings.plist"
XENV=(CAPTURE_SECRETS=0); run "" capture; XENV=()
newhome_for_restore
mkdir -p "$H/.config/nvim"
printf '<?xml version="1.0"?>\n<plist version="1.0">\n<dict>\n\t<key>Password</key>\n\t<string>Plist-Pass-4821x</string>\n</dict>\n</plist>\n' > "$H/.config/nvim/settings.plist"
run "" restore --plan --diff
check "Q4 the password in this Mac's plist is not printed" out_lacks "Plist-Pass-4821x"
check "Q4 the diff says it is hidden" out_has "diff hidden"

printf '\n== review follow-ups, round 10 ==\n'

# --- R1: an audit that could not search everywhere never says "nothing at risk" ----
if [ "$(id -u)" != 0 ]; then
  sandbox r1
  r="$H/code/locked/proj"; mkdir -p "$r"
  gitq "$r" init; echo one > "$r/a.txt"; gitq "$r" add a.txt; gitq "$r" commit -m one; echo wip > "$r/wip.txt"
  chmod 000 "$H/code/locked"
  XENV=(MIGRATE_APP_DIRS="$SB/none")
  run "" audit
  chmod 755 "$H/code/locked"
  check "R1 a code folder it cannot read fails the audit (exit 1)" rc_is 1
  check "R1 it names the folder" out_has "code/locked"
  check "R1 it does not say nothing is at risk" out_lacks "Nothing at risk"
  run "" audit
  check "R1 once it can be read, the work in it is found" out_has "1 uncommitted file(s)"
  run "" audit --root "$H/nope"
  check "R1 a --root that is not a folder fails (exit 1)" rc_is 1
  check "R1 and says so" out_has "is not a folder"
  XENV=()
else
  skip "R1 needs a user that cannot read a mode-000 folder (not root)"
fi

printf '\n== review follow-ups, round 11 ==\n'

# --- S1: recapturing never deletes through a folder an earlier capture published as a link
# The earlier capture published ~/.config/nvim/private as a link; now it is a real folder
# whose credential file is withheld. Removing the old plaintext copy went through the link.
sandbox s1; seed_home
mkdir -p "$H/.config/nvim" "$SB/live"
printf 'token = "%s"\n' "$FAKE_TOKEN" > "$SB/live/auth"; echo 'x = 1' > "$SB/live/plain.lua"
ln -s "$SB/live" "$H/.config/nvim/private"
XENV=(CAPTURE_SECRETS=0); run "" capture; XENV=()
check "S1 the first capture keeps the folder as a link" test -L "$D/payload/config/nvim/private"
before="$(snap "$SB/live")"
rm "$H/.config/nvim/private"; mkdir "$H/.config/nvim/private"
printf 'token = "%s"\n' "$FAKE_TOKEN" > "$H/.config/nvim/private/auth"; echo 'y = 2' > "$H/.config/nvim/private/new.lua"
XENV=(CAPTURE_SECRETS=0); run "" capture; XENV=()
check "S1 nothing in the folder the old link points to is deleted or changed" test "$before" = "$(snap "$SB/live")"
check "S1 the data folder has the real folder now" bash -c '[ ! -L "$1" ] && [ -f "$1/new.lua" ]' _ "$D/payload/config/nvim/private"
check "S1 the token is not in the data folder" bash -c '! grep -rqF "$2" "$1"' _ "$D" "$FAKE_TOKEN"
check "S1 no earlier copy is left beside it" bash -c '! ls -d "$1"/payload.* "$1"/manifest.* >/dev/null 2>&1' _ "$D"
check "S1 the published folder verifies" bash -c 'cd "$1" && shasum -a 256 -c SHA256SUMS >/dev/null 2>&1' _ "$D"

# --- S2: what was removed from the old Mac since is not restored from an earlier capture
sandbox s2; seed_home
XENV=(CAPTURE_SECRETS=0 FAKE_PYENV_VERSIONS="3.12.1"); run "" capture
check "S2 the python version is captured" file_has "$D/manifest/toolchains/pyenv.txt" "3.12.1"
rm -f "$H/.config/starship.toml"
XENV=(CAPTURE_SECRETS=0); run "" capture; XENV=()
check "S2 a python removed since is no longer listed" absent "$D/manifest/toolchains/pyenv.txt"
check "S2 a dotfile removed since is no longer in the data folder" absent "$D/payload/config/starship.toml"
newhome_for_restore
run "" restore --plan
check "S2 the restore plan does not install the removed python" out_lacks "3.12.1"
check "S2 or bring back the removed dotfile" out_lacks "starship.toml"

# --- S3: nvm is loaded without switching to a version first ----------------------
# A .nvmrc naming a node that is not installed makes a plain `. nvm.sh` return 3.
sandbox s3; seed_home
XENV=(CAPTURE_SECRETS=0); run "" capture; XENV=()
newhome_for_restore
mkdir -p "$H/.nvm"; cp "$FAKENVM" "$H/.nvm/nvm.sh"
XENV=(FAKE_NVM_USE_RC=3)
run "" restore --yes --only toolchains
XENV=()
check "S3 the captured node version is installed" file_has "$FL" "nvm install 20.1.0"
check "S3 the default alias is restored" file_has "$FL" "nvm alias default 20"
check "S3 toolchains finish cleanly" rc_is 0

printf '\n== review follow-ups, round 12 ==\n'

# --- T1: a forced retry of an undo only finishes the files the first attempt kept
# The first undo puts .zshrc back, removes the added .cargo/config.toml, finds
# starship.toml already gone, and keeps the edited .gitconfig. Files the first attempt
# settled are the user's again: the retry must not overwrite or delete them.
undo_world t1
printf 'old git\n' > "$H/.gitconfig"
run "" restore --yes --replace-existing
RID="$(run_id 1)"
echo 'edited later' >> "$H/.gitconfig"
rm -f "$H/.config/starship.toml"
run "" undo --yes
check "T1 the first undo keeps the edited file (exit 3)" rc_is 3
check "T1 and puts the other replaced file back" file_has "$H/.zshrc" "old content"
echo 'mine now' >> "$H/.zshrc"
echo 'my cargo' > "$H/.cargo/config.toml"
echo 'my prompt' > "$H/.config/starship.toml"
run "" undo --yes --force "$RID"
check "T1 the retry finishes (exit 0)" rc_is 0
check "T1 the kept file gets its original back" file_has "$H/.gitconfig" "old git"
check "T1 a file the first undo put back keeps the edit made since" file_has "$H/.zshrc" "mine now"
check "T1 a file the first undo removed and the user made again stays" file_has "$H/.cargo/config.toml" "my cargo"
check "T1 a file that was already gone and made again stays" file_has "$H/.config/starship.toml" "my prompt"
check "T1 nothing but the kept file is saved aside" bash -c '[ "$(find "$1" -type f | wc -l | tr -d " ")" = 1 ]' _ "$S/restores/$RID/undo-overwritten"

# --- T2: with Homebrew's nvm, every nvm call uses the folder the check looked in --
# Real nvm keeps its versions beside nvm.sh when NVM_DIR is not set; Homebrew's nvm.sh
# lives in the formula's folder, while restore checks ~/.nvm for installed versions.
sandbox t2; seed_home
XENV=(CAPTURE_SECRETS=0); run "" capture; XENV=()
newhome_for_restore
mkdir -p "$SB/brew-nvm"; cp "$FAKENVM" "$SB/brew-nvm/nvm.sh"
XENV=(FAKE_BREW_NVM_PREFIX="$SB/brew-nvm")
run "" restore --yes --only toolchains
check "T2 the node version is installed into ~/.nvm" exists "$H/.nvm/versions/node/v20.1.0"
check "T2 the default alias is written to ~/.nvm" file_has "$H/.nvm/alias/default" "20"
check "T2 nothing is written beside Homebrew's nvm.sh" bash -c '[ "$(ls -A "$1")" = nvm.sh ]' _ "$SB/brew-nvm"
run "" restore --yes --only toolchains
XENV=()
check "T2 the next restore finds the node it installed" out_has "node v20.1.0 is already installed"

printf '\n== send and receive ==\n'

# The old and the new Mac each get a throwaway home. `receive` listens on 127.0.0.1
# only (MIGRATE_LINK_BIND), so nothing is offered to the network, and it runs from a
# copy of the install, so building the helper on first use leaves the repo alone.
GO_BIN="$(command -v go 2>/dev/null || true)"
if [ -z "$GO_BIN" ] || ! command -v python3 >/dev/null 2>&1; then
  skip "X1-X7 send and receive need Go and python3"
else
  LROOT="$T/install"; LGO="$T/gobin"; GOC="$("$GO_BIN" env GOCACHE)"
  mkdir -p "$LROOT" "$LGO"; ln -s "$GO_BIN" "$LGO/go"
  cp -R "$REPO/migrate" "$REPO/lib" "$REPO/link" "$REPO/steps" "$REPO/manifests" "$LROOT/"

  # side NAME [PATH]: write $SB/NAME.sh, which runs the copied migrate as this sandbox.
  side() {
    local kv
    { printf '#!%s\nexec env -i' "$BASH"
      for kv in HOME="$H" TMPDIR="$TM" LC_ALL=C SHELL=/bin/zsh \
          PATH="${2:-$FAKEBIN:$T/bin:$LGO:/usr/bin:/bin:/usr/sbin:/sbin}" GOCACHE="$GOC" \
          MIGRATION_DATA="$D" MIGRATE_STATE_DIR="$S" MIGRATE_BREW_PATHS= MIGRATE_UI=cli \
          MIGRATE_APP_DIRS="$SYS/Applications:$H/Applications" \
          FAKE_PREFS="$P" FAKE_LOG="$FL" FAKE_CODE_STATE="$CS" MIGRATE_LINK_BIND=127.0.0.1 \
          ${XENV[@]+"${XENV[@]}"}; do
        printf ' %q' "$kv"
      done
      printf ' %q %q "$@"\n' "$BASH" "$LROOT/migrate"
    } > "$SB/$1.sh"
    chmod +x "$SB/$1.sh"
  }
  lrun() { local s="$1"; shift; OUT="$("$s" "$@" 2>&1 < /dev/null)"; RC=$?; }
  has() { printf '%s\n' "$1" | grep -qF -- "$2"; }
  # pair CODES OLD-ARGS...: the new Mac runs receive, the old Mac OLD-ARGS, and the
  # codes are typed as CODES says (tests/fixtures/pair.py).
  pair() {
    local codes="$1" po="$NEWSB/pair"; shift
    rm -rf "$po"; mkdir -p "$po"
    python3 "$REPO/tests/fixtures/pair.py" "$codes" "$po" "$NEWSB/new.sh" "$OLDSB/old.sh" "$@"; PRC=$?
    NOUT="$(cat "$po/new.out")"; NRC="$(cat "$po/new.rc")"
    OOUT="$(cat "$po/old.out")"; ORC="$(cat "$po/old.rc")"
  }
  # tree_of DIR: what a transfer must reproduce (paths, modes, contents, links).
  tree_of() {
    (cd "$1" && find payload manifest secrets SHA256SUMS 2>/dev/null | LC_ALL=C sort | while IFS= read -r f; do
      if [ -L "$f" ]; then printf '%s link %s\n' "$f" "$(readlink "$f")"
      elif [ -d "$f" ]; then printf '%s %s\n' "$f" "$(ls -ld "$f" | cut -c1-10)"
      else printf '%s %s %s\n' "$f" "$(ls -ld "$f" | cut -c1-10)" "$(cksum < "$f")"; fi
    done)
  }

  # --- X1: capture on the old Mac, send, receive, check, plan -------------------
  sandbox l1; seed_home
  mkapp "$H/Applications" iTerm com.example.iterm
  mkdir -p "$SB/caskroom/iterm2/.metadata/1.0/now/Casks"
  echo '{"artifacts":[{"app":["iTerm.app"]}]}' > "$SB/caskroom/iterm2/.metadata/1.0/now/Casks/iterm2.json"
  XENV=(CAPTURE_SECRETS=0 FAKE_CASKROOM="$SB/caskroom")
  OLDSB="$SB"; OD="$D"; side old; XENV=()
  sandbox l1new; NEWSB="$SB"; ND="$H/Migration Data"; D="$ND"; side new
  pair right send
  check "X1 neither Mac hung" test "$PRC" = 0
  check "X1 send captures first" has "$OOUT" "Step 1 of 3: capture this Mac"
  check "X1 send finishes (exit 0)" test "$ORC" = 0
  check "X1 the old Mac is not told to copy the folder by hand" bash -c '! printf "%s" "$1" | grep -qF "move or sync"' _ "$OOUT"
  check "X1 or to restore there" bash -c '! printf "%s" "$1" | grep -qF "Next: migrate restore"' _ "$OOUT"
  check "X1 receive finishes (exit 0)" test "$NRC" = 0
  check "X1 the new Mac has the old Mac's folder, file for file, with modes" \
    bash -c '[ -n "$1" ] && [ "$1" = "$2" ]' _ "$(tree_of "$OD")" "$(tree_of "$ND")"
  check "X1 the new Mac checks it against the fingerprint that came with it" has "$NOUT" "fingerprint matches the capture you noted"
  check "X1 the new Mac shows the restore plan" has "$NOUT" "PLAN ONLY"
  check "X1 and the command to run next, quoted for a path with a space" has "$NOUT" 'migrate --data ~/Migration\ Data restore'
  check "X1 and then finish, with the same folder" has "$NOUT" 'migrate --data ~/Migration\ Data finish'
  check "X1 which a shell reads back as the received folder" env HOME="$H" "$BASH" -c \
    'want="$2"; line="$(printf "%s\n" "$1" | grep -F "migrate --data" | tail -1)"; eval "set -- $line"; [ "$3" = "$want" ]' _ "$NOUT" "$ND"
  check "X1 nothing is restored by receive" absent "$NEWSB/home/.zshrc"
  check "X1 the received folder is private" mode_is "$ND" drwx------
  check "X1 no staging folder is left" absent "$ND.incoming"
  check "X1 the helper is built on first use" bash -c '[ -x "$1/bin/mm-link" ] && [ -s "$1/bin/mm-link.src" ]' _ "$LROOT"
  check "X1 and only once" bash -c '[ "$(printf "%s\n%s\n" "$1" "$2" | grep -c "Building the helper")" = 1 ]' _ "$NOUT" "$OOUT"

  # --- X2: a wrong code sends nothing ------------------------------------------
  sandbox l2new; NEWSB="$SB"; ND="$D/migration-data"; D="$ND"; side new
  pair wrong send --skip-capture
  check "X2 neither Mac hung" test "$PRC" = 0
  check "X2 a wrong code stops the old Mac (exit 1)" test "$ORC" = 1
  check "X2 and the new Mac (exit 1)" test "$NRC" = 1
  check "X2 the new Mac is told why" has "$NOUT" "did not match"
  check "X2 nothing is written on the new Mac" bash -c '! [ -e "$1" ] && ! [ -e "$1.incoming" ]' _ "$ND"

  # --- X3: receive never fills a folder that is already there -------------------
  sandbox l3; echo keep > "$D/keep"; side new
  lrun "$SB/new.sh" receive --no-bonjour --wait 5s
  check "X3 receive refuses an existing data folder (exit 2)" rc_is 2
  check "X3 and says why" out_has "already exists"
  check "X3 and leaves it alone" file_has "$D/keep" keep

  # --- X8: receive --install: the tools first, the Brewfile while files arrive ----
  # install_side [VAR=VALUE...]: the new Mac runs receive --install against its own
  # fake system folder, with the admin tests' fake sudo.
  install_side() {
    XENV=(MIGRATE_TEST_SYSTEM_ROOT="$SYS" MIGRATE_TEST_SUDO="$FAKEBIN/sudo" FAKE_SUDO_STATE="$SB/sudo" FAKE_SUDO_JAIL="$SB" "$@")
    side new-plain; XENV=()
    printf '#!%s\nexec %q "$@" --install\n' "$BASH" "$SB/new-plain.sh" > "$SB/new.sh"
    chmod +x "$SB/new.sh"
  }
  check "X8 the old Mac's data folder has a Brewfile" exists "$OD/manifest/Brewfile"
  # This new Mac has neither the Command Line Tools nor Homebrew yet.
  sandbox l8new; NEWSB="$SB"; ND="$D/migration-data"; D="$ND"
  mkapp "$H/Applications/Tools" Renamed com.example.iterm
  install_side FAKE_BREW_INSTALLED="$SB/installed"
  pair right send --skip-capture
  NFL="$NEWSB/fake.log"
  check "X8 neither Mac hung" test "$PRC" = 0
  check "X8 receive --install finishes (exit 0)" test "$NRC" = 0
  check "X8 the password is asked once" test "$(grep -c ASKED "$NFL")" = 1
  check "X8 before the old Mac is paired" bash -c 'printf "%s\n" "$1" | awk "/^Password for/ { p = NR } /type this code/ && !c { c = NR } END { exit !(p && c && p < c) }"' _ "$NOUT"
  check "X8 the Command Line Tools and Homebrew are installed" \
    bash -c '[ -d "$1/Library/Developer/CommandLineTools" ] && [ -x "$1/opt/homebrew/bin/brew" ]' _ "$NEWSB/sys"
  check "X8 the Brewfile is handed over as soon as it is checked" has "$NOUT" "manifest/Brewfile is here and checked"
  check "X8 installs from a private filtered copy" grep -q 'brew bundle install --file=.*/install/Brewfile --no-upgrade' "$NFL"
  check "X8 renamed app kept during early install" has "$NOUT" 'KEEP "Renamed"'
  check "X8 Homebrew receives only the remaining entries" test "$(cat "$SB/installed")" = "$(printf 'tap "homebrew/bundle"\nbrew "jq"')"
  check "X8 received Brewfile still includes the cask" file_has "$ND/manifest/Brewfile" 'cask "iterm2"'
  check "X8 after the admin steps, once sudo forgot the password" \
    bash -c 'awk "/^brew-installer/ { a = NR } /^brew bundle install/ { b = NR } /^brew bundle: sudo forgotten/ { f = NR } /^brew bundle: sudo remembered/ { r = NR } END { exit !(a && b && a < b && f && !r) }" "$1"' _ "$NFL"
  check "X8 it reports the result" has "$NOUT" "Everything in the Brewfile is installed"
  check "X8 in five steps" has "$NOUT" "Step 5 of 5: preview the rest of the restore"
  check "X8 the data folder still arrives whole" bash -c '[ -n "$1" ] && [ "$1" = "$2" ]' _ "$(tree_of "$OD")" "$(tree_of "$ND")"
  check "X8 the install logs are kept" bash -c 'grep -q "Using jq" "$1"/logs/receive-*-brew.log' _ "$NEWSB/state"
  check "X8 sudo remembers nothing afterwards" absent "$NEWSB/sudo/cached"

  # --- X9: tools already there, so no password; a package that fails is named -----
  sandbox l9new; NEWSB="$SB"; ND="$D/migration-data"; D="$ND"
  mkdir -p "$SYS/Library/Developer/CommandLineTools" "$SYS/opt/homebrew/bin"
  printf '#!/bin/sh\nexit 0\n' > "$SYS/opt/homebrew/bin/brew"; chmod 755 "$SYS/opt/homebrew/bin/brew"
  install_side FAKE_BREW_INSTALL_FAIL=1
  pair right send --skip-capture
  check "X9 neither Mac hung" test "$PRC" = 0
  check "X9 with the tools already installed, no password is asked" test "$(grep -c ASKED "$NEWSB/fake.log")" = 0
  check "X9 and it says so" has "$NOUT" "no password is needed"
  check "X9 a package that did not install means exit 3" test "$NRC" = 3
  check "X9 it is named" has "$NOUT" "not installed: jq"
  check "X9 with what to run next" has "$NOUT" "migrate restore installs the rest"
  check "X9 the data folder still arrives" exists "$ND/manifest/Brewfile"

  # --- X10: a refused password does not stop the transfer --------------------------
  sandbox l10new; NEWSB="$SB"; ND="$D/migration-data"; D="$ND"; install_side FAKE_SUDO_DENY=1
  pair right send --skip-capture
  check "X10 neither Mac hung" test "$PRC" = 0
  check "X10 the files still arrive" bash -c '[ -n "$1" ] && [ "$1" = "$2" ]' _ "$(tree_of "$OD")" "$(tree_of "$ND")"
  check "X10 with a warning (exit 3)" test "$NRC" = 3
  check "X10 that says the tools were not installed" has "$NOUT" "were not installed"
  check "X10 and nothing ran as root" bash -c '! grep -q "^sudo RUN" "$1"' _ "$NEWSB/fake.log"

  # --- X4/X5: an unfinished capture is not sent; a changed helper is rebuilt -----
  touch "$OD/.capture-in-progress"
  lrun "$OLDSB/old.sh" send --skip-capture --to 127.0.0.1:9
  check "X4 send refuses an unfinished capture (exit 1)" rc_is 1
  check "X4 and says nothing was sent" out_has "nothing was sent"
  check "X4 an up-to-date helper is not rebuilt" out_lacks "Building the helper"
  # A release stamps its helper on a build machine; the Mac running it may use
  # another language setting, which sorts file names differently.
  sed 's/ LC_ALL=C / LC_ALL=en_US.UTF-8 /' "$OLDSB/old.sh" > "$OLDSB/old-en.sh"; chmod +x "$OLDSB/old-en.sh"
  lrun "$OLDSB/old-en.sh" send --skip-capture --to 127.0.0.1:9
  check "X4 nor under another language setting" out_lacks "Building the helper"
  rm -f "$OD/.capture-in-progress"
  printf '\n// changed\n' >> "$LROOT/link/main.go"
  lrun "$OLDSB/old.sh" send --skip-capture --to 127.0.0.1:9
  check "X5 a helper built from older source is rebuilt" out_has "Building the helper"
  check "X5 an unreachable new Mac is reported (exit 1)" rc_is 1
  check "X5 with what to check" out_has "could not connect to the new Mac"

  # --- X6: no helper and no Go: say what to install ------------------------------
  rm -rf "${LROOT:?}/bin"
  sandbox l6; side nogo "$FAKEBIN:$T/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  if PATH="$FAKEBIN:$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" command -v go >/dev/null 2>&1; then
    skip "X6 Go is in a system folder here"
  else
    lrun "$SB/nogo.sh" receive --no-bonjour --wait 5s
    check "X6 without Go or a built helper, receive fails (exit 1)" rc_is 1
    check "X6 and says how to get Go" out_has "brew install go"
  fi

  # --- X7: bad options are refused before anything happens -----------------------
  lrun "$SB/nogo.sh" receive --wait banana
  check "X7 a bad --wait is refused (exit 2)" rc_is 2
  lrun "$SB/nogo.sh" send --to
  check "X7 --to without an address is refused (exit 2)" rc_is 2
  check "X7 and nothing is captured" absent "$D/payload"

  # --- Y1: migrate scan maps the home folder and changes nothing ------------------
  # X6 removed the helper. Scan builds it again on first use, in another home:
  # Go keeps its own usage counters in the home it builds in.
  sandbox y0; side scan
  lrun "$SB/scan.sh" scan
  check "Y1 scan builds the helper on first use" out_has "Building the helper"
  sandbox y1; seed_home; side scan
  mkdir -p "$H/code/app/node_modules/m" "$H/Documents/old" "$H/Library/Caches/c"
  echo '{}' > "$H/code/app/package.json"; echo x > "$H/code/app/node_modules/m/i.js"
  echo hist > "$H/.zsh_history"; echo note > "$H/Documents/old/a.txt"; echo c > "$H/Library/Caches/c/f"
  before="$(snap "$H")"
  lrun "$SB/scan.sh" scan
  check "Y1 a scan with something to decide exits 3" rc_is 3
  check "Y1 it says it only reads" out_has "Scanning this Mac (read-only)"
  check "Y1 shell history is left for you to decide" out_has "Skip it: migrate scan --skip ~/.zsh_history"
  check "Y1 node_modules is made again, not copied" out_has "~/code/app/node_modules"
  check "Y1 caches are left behind" out_has "~/Library/Caches"
  check "Y1 the home folder is unchanged" test "$before" = "$(snap "$H")"
  check "Y1 the map is saved where only you can read it" mode_is "$S/scan/latest.json" -rw-------
  check "Y1 in a private folder" mode_is "$S/scan" drwx------
  check "Y1 the map is JSON" python3 -c 'import json, sys; json.load(open(sys.argv[1]))' "$S/scan/latest.json"

  # --- Y2: choices are recorded, then followed ------------------------------------
  lrun "$SB/scan.sh" scan --move '~/.zsh_history' --skip "$H/Documents/old"
  check "Y2 recording choices exits 0" rc_is 0
  check "Y2 and says what was recorded" out_has "Recorded: leave ~/Documents/old on this Mac"
  check "Y2 without scanning" out_lacks "Scanning this Mac"
  check "Y2 in a file only you can read" mode_is "$S/scan/choices.txt" -rw-------
  lrun "$SB/scan.sh" scan --move "$H/.zsh_history"
  check "Y2 a path is recorded once" test "$(grep -c zsh_history "$S/scan/choices.txt")" = 1
  lrun "$SB/scan.sh" scan
  check "Y2 with everything decided, the scan exits 0" rc_is 0
  check "Y2 and lists your choices" out_has "skip ~/Documents/old"
  JSON="$("$SB/scan.sh" scan --json 2>/dev/null)"
  check "Y2 --json prints only JSON, with the choices" python3 -c \
    'import json, sys; m = json.loads(sys.argv[1]); assert len(m["choices"]) == 2' "$JSON"
  check "Y2 the home folder is still unchanged" test "$before" = "$(snap "$H")"

  # --- Y3: choices can be forgotten -----------------------------------------------
  lrun "$SB/scan.sh" scan --reset '~/.zsh_history'
  check "Y3 a choice is forgotten" out_has "Forgot your choice for ~/.zsh_history"
  check "Y3 and only that one" bash -c 'grep -qF Documents/old "$1" && ! grep -qF zsh_history "$1"' _ "$S/scan/choices.txt"
  mkdir -p "$H/01" "$H/1"
  lrun "$SB/scan.sh" scan --skip '~/01' --move '~/1'
  check "Y3 choices for ~/01 and ~/1 are both kept" bash -c \
    'grep -qxF "$(printf "skip\t01")" "$1" && grep -qxF "$(printf "move\t1")" "$1"' _ "$S/scan/choices.txt"
  lrun "$SB/scan.sh" scan --reset '~/1'
  check "Y3 forgetting ~/1 keeps ~/01" bash -c \
    'grep -qxF "$(printf "skip\t01")" "$1" && ! grep -qxF "$(printf "move\t1")" "$1"' _ "$S/scan/choices.txt"
  lrun "$SB/scan.sh" scan --reset all
  check "Y3 --reset all forgets every choice" absent "$S/scan/choices.txt"

  # --- Y4: what cannot be a choice is refused, and nothing is recorded ------------
  lrun "$SB/scan.sh" scan --move /etc/hosts
  check "Y4 a path outside the home folder is refused (exit 2)" rc_is 2
  lrun "$SB/scan.sh" scan --move "$H"
  check "Y4 the whole home folder is refused (exit 2)" rc_is 2
  check "Y4 and says why" out_has "whole home folder"
  lrun "$SB/scan.sh" scan --move "$H/.zshrc" --skip "$H/nope"
  check "Y4 a missing path is refused (exit 2)" rc_is 2
  check "Y4 and the good path before it is not recorded either" absent "$S/scan/choices.txt"
  lrun "$SB/scan.sh" scan --json --skip "$H/.zshrc"
  check "Y4 recording and scanning at once is refused (exit 2)" rc_is 2
  lrun "$SB/scan.sh" scan --everything
  check "Y4 an unknown option is refused (exit 2)" rc_is 2

  sandbox publiccert
  mkdir -p "$SB/tools"
  cat > "$SB/tools/profiles" <<'PROFILES'
#!/bin/sh
printf 'Enrolled via DEP: No\nMDM enrollment: %s\n' "${FAKE_MDM:-No}"
PROFILES
  cat > "$SB/tools/security" <<'SECURITY'
#!/bin/sh
[ "$1" = find-certificate ] && [ "$2" = -a ] && [ "$3" = -c ] && [ "$5" = -p ] || exit 1
cat "$FAKE_CERT"
SECURITY
  chmod +x "$SB/tools/profiles" "$SB/tools/security"
  openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -out "$SB/test.pem" -subj /CN=Fixture -days 1 2>/dev/null || exit 1
  XENV=(PATH="$SB/tools:$FAKEBIN:/usr/bin:/bin" FAKE_CERT="$SB/test.pem")
  run "" certificate --export Fixture
  check "Certificate public export succeeds" rc_is 0
  check "Certificate output is DER" openssl x509 -inform DER -in "$(find "$H/Certificates" -name '*.cer' | head -1)" -noout
  run "" certificate --export Fixture
  check "Certificate export refuses overwrite" rc_is 1
  cat "$SB/test.pem" "$SB/test.pem" > "$SB/matches.pem"
  XENV[1]="FAKE_CERT=$SB/matches.pem"
  run "" certificate --export Fixture
  check "Certificate ambiguous name refused" out_has "Expected one matching"
  XENV+=(FAKE_MDM=Yes)
  run "" certificate --export Fixture
  check "Certificate managed Mac requires IT" rc_is 2

  sandbox paths; seed_home
  printf 'export PATH=/Users/old/bin:/Users/older/bin\n' > "$H/.zshrc"
  printf '[core]\n\texcludesfile = /Users/old/ignore\n' > "$H/.gitconfig"
  chmod 444 "$H/.gitconfig"
  mkdir -p "$H/Library/Keychains"
  echo placeholder > "$H/Library/Keychains/login.keychain-db"
  XENV=(CAPTURE_SECRETS=0)
  run "" capture
  check "Paths keychain review on finish list" file_has "$D/manifest/finish-list.tsv" keychain-review
  newhome_for_restore
  run "" finish --list
  check "Paths manual identity handoff" out_has "Keychain: confirm passwords and certificate identities"
  run "" restore --plan --only dotfiles --rewrite-home /Users/old
  check "Paths plan names the rewrite" out_has "PATH ~/.zshrc"
  check "Paths preview does not write" absent "$H/.zshrc"
  check "Paths preview leaves read-only capture alone" mode_is "$D/payload/dotfiles/.gitconfig" "-r--r--r--"
  run "" restore --yes --only dotfiles --rewrite-home /Users/old
  check "Paths read-only settings restore succeeds" rc_is 0
  check "Paths read-only Git settings rewritten" file_has "$H/.gitconfig" "$H/ignore"
  check "Paths read-only mode preserved" mode_is "$H/.gitconfig" "-r--r--r--"
  check "Paths capture still read-only" mode_is "$D/payload/dotfiles/.gitconfig" "-r--r--r--"
  check "Paths capture still uses old home" file_has "$D/payload/dotfiles/.gitconfig" /Users/old/ignore
  check "Paths change only the complete prefix" file_has "$H/.zshrc" "$H/bin:/Users/older/bin"
  check "Paths original capture unchanged" file_has "$D/payload/dotfiles/.zshrc" /Users/old/bin
  run "" undo --yes
  check "Paths undo uses final bytes" absent "$H/.zshrc"
  check "Paths undo removes the read-only addition" absent "$H/.gitconfig"
  run "" restore --yes --rewrite-home /
  check "Paths unsafe prefix refused" rc_is 2
  run "" send --home --skip-capture
  check "Home cannot silently send an old backup" rc_is 2

  if [ "$MAC" = 1 ]; then
    sandbox homeold; seed_home
    profile="Library/Application Support/Google/Chrome/Profile 2"
    mkdir -p "$H/$profile" "$H/.claude/commands" "$H/Clients" "$H/Library/Keychains" "$H/Projects/repo"
    gitq "$H/Projects/repo" init
    echo project > "$H/Projects/repo/README"
    gitq "$H/Projects/repo" add README
    gitq "$H/Projects/repo" commit -m initial
    echo loose > "$H/Projects/todo"
    echo bookmark > "$H/$profile/Bookmarks"
    echo '{"browser":{"show_home_button":true},"other":"omit me"}' > "$H/$profile/Preferences"
    mkdir -p "$H/Library/Application Support/Google/Chrome/Default"
    echo '{"download":{"prompt_for_download":true}}' > "$H/Library/Application Support/Google/Chrome/Default/Preferences"
    echo ignored > "$H/$profile/Cookies"
    echo local > "$H/loose.txt"
    echo report > "$H/Clients/report"
    echo omit > "$H/Clients/skip"
    echo command > "$H/.claude/commands/task.md"
    echo unrelated > "$H/.claude/history.jsonl"
    echo placeholder > "$H/Library/Keychains/login.keychain-db"
    echo 'export PATH=/Users/old/bin' > "$H/.zshrc"
    run "" scan --skip "$H/Clients/skip"
    run "" scan --preview --home
    check "Home preview succeeds" rc_is 0
    check "Home preview shows the second profile" out_has "Profile 2/Bookmarks"
    check "Home preview explains skipped work" out_has 'SKIP "Clients/skip"'
    check "Home preview excludes session data" out_lacks "Profile 2/Cookies"
    OLDSB="$SB"; side old
    sandbox homenew; NEWSB="$SB"; D="$SB/received"; side new
    pair encrypted send --home
    check "Home sends a combined backup" test "$ORC" = 0
    check "Home receives a combined backup" test "$NRC" = 0
    run "" finish --list
    check "Home lists identity handoff" out_has "Keychain: confirm passwords"
    check "Home lists browser handoff" out_has "Browsers: confirm each profile"
    check "Home sends discovered repositories through Git" file_has "$D/manifest/repos.tsv" "Projects/repo"
    check "Home sends the repository only once using its relative path" test "$(cut -f1 "$D/manifest/repos.tsv")" = "Projects/repo"
    check "Home bookmark data not in plaintext" absent "$D/payload/browser/chrome/Default/Bookmarks"
    mkdir -p "$H/Clients"; echo destination > "$H/Clients/report"
    mkdir -p "$H/Library/Application Support/Google/Chrome/Default"
    echo '{"local":true}' > "$H/Library/Application Support/Google/Chrome/Default/Preferences"
    run "$PASS1\n" restore --yes --only secrets --rewrite-home /Users/old
    check "Home restore succeeds" rc_is 0
    check "Home includes loose file" file_has "$H/loose.txt" local
    check "Home includes non-Git work beside repositories" file_has "$H/Projects/todo" loose
    check "Home leaves repository creation to the repos phase" absent "$H/Projects/repo"
    check "Home preserves conflict" file_has "$H/Clients/report" destination
    check "Home excludes skip" absent "$H/Clients/skip"
    check "Home rewrites new settings" file_has "$H/.zshrc" "$H/bin"
    check "Home includes second profile bookmarks" file_has "$H/$profile/Bookmarks" bookmark
    check "Home transfers only portable browser options" test "$(cat "$H/$profile/Preferences")" = '{"browser":{"show_home_button":true}}'
    check "Home preserves the local default profile" file_has "$H/Library/Application Support/Google/Chrome/Default/Preferences" '"local":true'
    check "Home does not migrate sessions" absent "$H/$profile/Cookies"
    check "Home includes local agent commands" file_has "$H/.claude/commands/task.md" command
    check "Home excludes agent activity" absent "$H/.claude/history.jsonl"
    check "Home excludes the keychain database" absent "$H/Library/Keychains/login.keychain-db"
    report="$(find "$S" -name 'home-*.txt' | head -1)"
    check "Home report stays private" mode_is "$report" "-rw-------"
    check "Home report lists skipped paths" file_has "$report" 'SKIP "Clients/skip"'
    check "Home report distinguishes local conflicts" file_has "$report" "$(printf 'KEPT\t-\tClients/report')"
    check "Home report never becomes user content" absent "$H/.migration-machine/home-coverage.txt"
    run "" doctor
    check "Home doctor checks final rewritten bytes" out_has "0 changed or missing"
    echo edited > "$H/loose.txt"
    run "" doctor
    check "Home doctor names changes after restore" out_has 'Check "loose.txt"'
    run "q\n" finish --offline
    check "Home final report includes the live check" file_has "$S/finish-report.txt" "1 changed or missing"
    check "Home final report locates the coverage file" file_has "$S/finish-report.txt" "$report"
    echo local > "$H/loose.txt"
    run "$PASS1\n" restore --yes --only repos
    check "Home restores a discovered repository" file_has "$H/Projects/repo/README" project
    run "" undo --yes
    check "Home undo removes the new repository" absent "$H/Projects/repo"
    run "" undo --yes
    check "Home undo removes only additions" absent "$H/$profile/Bookmarks"
    check "Home undo leaves existing work" file_has "$H/Clients/report" destination
  fi

  sandbox ypreview
  mkdir -p "$H/Client work/old"
  printf draft > "$H/Client work/report"
  printf skip > "$H/Client work/old/private"
  run "" scan --all
  check "Preview discovers custom folders" out_has "scan --move ~/'Client work'"
  run "" scan --move "$H/Client work" --skip "$H/Client work/old"
  before="$(snap "$H"; snap "$S")"
  run "" --data "$SB/future" scan --preview
  check "Preview needs no existing data folder" rc_is 0
  check "Preview shows the exact selected size" out_has "1 file(s), 5 bytes"
  check "Preview omits skipped files" out_lacks "private"
  check "Preview creates no capture" absent "$SB/future"
  check "Preview changes no home or scan files" test "$before" = "$(snap "$H"; snap "$S")"
  run "" scan --preview --reset all
  check "Preview cannot edit choices" rc_is 2

  sandbox ygit; seed_home
  mkdir -p "$H/code" "$H/.config/nvim"
  echo private > "$H/.config/nvim/private.lua"
  gitq "$H/.config/nvim" init && gitq "$H/.config/nvim" add private.lua &&
    gitq "$H/.config/nvim" commit -m private || exit 1
  run "" scan --skip "$H/.config/nvim/private.lua"
  XENV=(CAPTURE_SECRETS=0)
  run "" capture
  check "Git config refuses a skip with recoverable history outside repo roots" rc_is 2
  check "Git config never publishes the history" absent "$D/payload/config/nvim/.git"
  run "" scan --skip "$H/.config/nvim/.git"
  run "" capture
  check "Git config can exclude history and the private file together" rc_is 0
  check "Git config excluded history stays behind" absent "$D/payload/config/nvim/.git"
  check "Git config excluded file stays behind" absent "$D/payload/config/nvim/private.lua"

  sandbox y6; seed_home
  mkdir -p "$H/.config/nvim"
  echo keep > "$H/.config/nvim/init.lua"
  echo skip > "$H/.config/nvim/private.lua"
  run "" scan --skip "$H/.zshrc" --skip "$H/.config/nvim/private.lua"
  XENV=(CAPTURE_SECRETS=0)
  run "" capture
  check "Y6 skip-only capture needs no encryption" rc_is 0
  check "Y6 skipped dotfile omitted" absent "$D/payload/dotfiles/.zshrc"
  check "Y6 nested skip honored by regular capture" absent "$D/payload/config/nvim/private.lua"
  check "Y6 sibling still captured" file_has "$D/payload/config/nvim/init.lua" keep
  run "" scan --move "$H/.config/nvim"
  run "" capture
  check "Y6 moves refuse disabled encryption" rc_is 2
  check "Y6 refusal preserves prior capture" file_has "$D/payload/config/nvim/init.lua" keep
  mv "$S/scan/choices.txt" "$S/scan/saved"
  ln -s missing "$S/scan/choices.txt"
  run "" capture
  check "Y6 a broken choice file cannot silently disable skips" rc_is 1
  rm "$S/scan/choices.txt"; mv "$S/scan/saved" "$S/scan/choices.txt"

  if [ "$MAC" = 1 ]; then
    mkdir -p "$H/code/app"
    gitq "$H/code/app" init
    echo private > "$H/code/app/private"
    run "" scan --skip "$H/code/app/private"
    XENV=()
    run "" capture
    check "Y6 no partial repository exclusion through git history" rc_is 2
    check "Y6 repository conflict explains the fix" out_has "skip the entire repository"
    run "" scan --reset "$H/code/app/private" --skip "$H/code/app"
    run "" capture
    check "Y6 missing passphrase stops combined capture" rc_is 1
    check "Y6 encryption failure preserves previous backup" file_has "$D/payload/config/nvim/init.lua" keep
    mkdir -p "$H/Documents" "$H/.agents/skills/review" "$H/Clients"
    echo incoming > "$H/Clients/existing"
    echo proposal > "$H/Clients/proposal"
    run "" scan --move "$H/Clients"
    assets="$H/Library/Application Support/Studio/Templates"
    mkdir -p "$assets"
    echo report > "$assets/report"
    echo original > "$assets/local"
    echo excluded > "$assets/skip"
    echo unrelated > "$assets/../other"
    run "" scan --move "$assets" --skip "$assets/skip"
    run "" scan --preview
    check "Y6 preview includes app templates" out_has "Studio/Templates/report"
    check "Y6 preview excludes unselected app files" out_lacks "Studio/other"
    echo document > "$H/Documents/note"
    echo instructions > "$H/.agents/skills/review/SKILL.md"
    echo plugin > "$H/.config/nvim/plugin.lua"
    run "" scan --move "$H/Documents/note" --move "$H/.agents/skills/review" --skip "$H/.ssh/config"
    XENV=(); OLDSB="$SB"; side old
    sandbox y6new; NEWSB="$SB"; D="$SB/received"; side new
    pair encrypted send
    check "Y6 normal send captures choices" test "$ORC" = 0
    check "Y6 combined receive succeeds" test "$NRC" = 0
    check "Y6 plan mentions selected files" has "$NOUT" "SELECTED"
    check "Y6 usual config travels too" exists "$D/payload/dotfiles/.gitconfig"
    check "Y6 skipped repository is not carried" absent "$D/manifest/repos.tsv"
    check "Y6 selected editor files never published in plaintext" absent "$D/payload/config/nvim"
    check "Y6 combined count excludes ordinary secrets" test "$(cat "$D/manifest/included-files")" = 8
    assets="$H/Library/Application Support/Studio/Templates"
    mkdir -p "$assets"; echo destination > "$assets/local"
    mkdir -p "$H/Clients"; echo local > "$H/Clients/existing"
    mkdir -p "$H/.config/nvim"
    echo destination > "$H/.config/nvim/init.lua"
    run "$PASS1\n" restore --yes
    check "Y6 combined restore succeeds" bash -c '[ "$1" = 0 ] || [ "$1" = 3 ]' _ "$RC"
    check "Y6 selected settings protected" file_has "$H/.config/nvim/init.lua" destination
    check "Y6 missing settings added" file_has "$H/.config/nvim/plugin.lua" plugin
    check "Y6 skipped settings absent" absent "$H/.config/nvim/private.lua"
    check "Y6 skipped SSH config absent in both copies" absent "$H/.ssh/config"
    check "Y6 ordinary encrypted files restored" exists "$H/.ssh/id_ed25519"
    check "Y6 regular dotfiles restored" exists "$H/.gitconfig"
    check "Y6 selected personal file restored" file_has "$H/Documents/note" document
    check "Y6 custom folder fills gaps" file_has "$H/Clients/proposal" proposal
    check "Y6 custom folder preserves local files" file_has "$H/Clients/existing" local
    check "Y6 selected skill restored" exists "$H/.agents/skills/review/SKILL.md"
    check "Y6 adds missing app template" file_has "$assets/report" report
    check "Y6 keeps local app template" file_has "$assets/local" destination
    check "Y6 skips excluded app template" absent "$assets/skip"
    check "Y6 omits unrelated app data" absent "$assets/../other"
    check "Y6 no duplicate selection under metadata" absent "$H/.migration-machine/selected"
    run "" undo --yes
    check "Y6 undo removes added selection" absent "$H/Documents/note"
    check "Y6 undo removes new client files" absent "$H/Clients/proposal"
    check "Y6 undo leaves local client files" file_has "$H/Clients/existing" local
    check "Y6 undo removes added template" absent "$assets/report"
    check "Y6 undo preserves existing template" file_has "$assets/local" destination
    check "Y6 undo keeps local settings" file_has "$H/.config/nvim/init.lua" destination
  fi

  if [ "$MAC" = 1 ]; then
    sandbox y5; seed_home; side scan
    mkdir -p "$H/Documents/drafts"
    echo original > "$H/Documents/existing"
    echo excluded > "$H/Documents/drafts/skip"
    echo included > "$H/Documents/drafts/keep me"
    mkdir -p "$H/.agents/skills/code review/scripts" "$H/.config/nvim/lua"
    echo instructions > "$H/.agents/skills/code review/SKILL.md"
    echo helper > "$H/.agents/skills/code review/scripts/check"
    chmod 700 "$H/.agents/skills/code review/scripts/check"
    echo unrelated > "$H/.agents/history"
    echo source > "$H/.config/nvim/init.lua"
    echo plugin > "$H/.config/nvim/lua/plugin.lua"
    lrun "$SB/scan.sh" scan --all
    check "Y5 scan shows a selectable skill" out_has "scan --move ~/'.agents/skills/code review'"
    lrun "$SB/scan.sh" scan --move '~/.agents/skills/code review' --move '~/.config/nvim' --move '~/Library/Application Support/Code/User/settings.json'
    check "Y5 developer choices recorded" rc_is 0
    lrun "$SB/scan.sh" scan --move '~/Documents' --skip '~/Documents/drafts' --move '~/Documents/drafts/keep me'
    check "Y5 choices recorded" rc_is 0
    D="$SB/selection"
    XENV=("MIGRATE_LINK_BIN=$LROOT/bin/mm-link")
    run "$GOODIN" capture --selected
    check "Y5 selected capture is encrypted" rc_is 0
    check "Y5 no plaintext documents" absent "$D/payload/Documents"
    check "Y5 selected capture verifies" mig verify
    run "" capture
    check "Y5 normal capture cannot erase a selection" rc_is 2
    OLDSB="$SB"; side old
    sandbox y5new; NEWSB="$SB"; D="$SB/received"; side new
    pair right send --skip-capture
    check "Y5 transfer sends the selection without recapturing" test "$ORC" = 0
    check "Y5 receive verifies the selected files" test "$NRC" = 0
    check "Y5 receive does not restore automatically" absent "$H/Documents"
    mkdir -p "$H/Documents"
    echo local > "$H/Documents/existing"
    mkdir -p "$H/.config/nvim"
    echo local > "$H/.config/nvim/init.lua"
    saved_count="$(cat "$D/manifest/selected-files")"
    echo 999 > "$D/manifest/selected-files"; reseal
    run "$PASS1\n" restore --yes
    check "Y5 wrong file count blocks restore" rc_is 1
    check "Y5 no partial skill on a failed preflight" absent "$H/.agents"
    check "Y5 no partial settings on a failed preflight" absent "$H/.config/nvim/lua/plugin.lua"
    echo "$saved_count" > "$D/manifest/selected-files"; reseal
    run "$PASS1\n" restore --yes
    check "Y5 selected restore succeeds" rc_is 0
    check "Y5 nested move wins" file_has "$H/Documents/drafts/keep me" included
    check "Y5 skipped sibling stays behind" absent "$H/Documents/drafts/skip"
    check "Y5 existing files stay" file_has "$H/Documents/existing" local
    check "Y5 local editor config stays" file_has "$H/.config/nvim/init.lua" local
    check "Y5 missing editor file added" file_has "$H/.config/nvim/lua/plugin.lua" plugin
    check "Y5 VS Code settings added" file_has "$H/Library/Application Support/Code/User/settings.json" "editor.fontSize"
    check "Y5 local skill arrives" file_has "$H/.agents/skills/code review/SKILL.md" instructions
    check "Y5 skill helper stays executable" test -x "$H/.agents/skills/code review/scripts/check"
    check "Y5 unrelated agent data stays behind" absent "$H/.agents/history"
    check "Y5 no unrelated configuration" absent "$H/.zshrc"
    check "Y5 no unrelated key folder" absent "$H/.ssh"
    run "" undo --yes
    check "Y5 undo removes just the addition" absent "$H/Documents/drafts/keep me"
    check "Y5 undo leaves local files" file_has "$H/Documents/existing" local
    check "Y5 undo removes the skill" absent "$H/.agents/skills/code review/SKILL.md"
    check "Y5 undo leaves local editor config" file_has "$H/.config/nvim/init.lua" local
  fi
fi

printf '\n== repositories ==\n'
TAB="$(printf '\t')"

# same_repo OLD NEW -> 0 when NEW has OLD's HEAD, branches, tags, stashes, staged and
# unstaged changes, and untracked files. Prints what differs.
same_repo() {
  local q a b rc=0
  for q in "symbolic-ref -q HEAD" "rev-parse -q --verify HEAD" \
           "for-each-ref --format=%(objectname)%(refname) refs/heads refs/tags" \
           "stash list --format=%H%gs" \
           "status --porcelain=v2 --untracked-files=all" "diff --cached --binary" "diff --binary" "ls-files -v"; do
    # shellcheck disable=SC2086  # the git arguments are words on purpose
    a="$(GIT_CONFIG_GLOBAL=/dev/null git --no-optional-locks -C "$1" $q 2>&1)"
    # shellcheck disable=SC2086
    b="$(GIT_CONFIG_GLOBAL=/dev/null git --no-optional-locks -C "$2" $q 2>&1)"
    [ "$a" = "$b" ] || { printf '  differs: git %s\n' "$q"; rc=1; }
  done
  return "$rc"
}
# no_build_dirs DIR -> 0 when restore left no folder it builds a repository in.
no_build_dirs() { ! find "$1" -name '.*.migrate.*' 2>/dev/null | grep -q .; }

# --- G1: no secrets bundle, no repositories; discovery ----------------------------
sandbox g1
mkrepo one pushed
mkdir -p "$H/clients/two" "$H/.vim/plugged/three"
gitq "$H/clients/two" init; gitq "$H/.vim/plugged/three" init
XENV=(CAPTURE_SECRETS=0)
run "" capture
check "G1 with the bundle off, repository work is not carried" out_has "exists only on this Mac is NOT carried"
check "G1 and it says how many it found in the code folders" out_has "Found 1 git repository."
check "G1 no repository list is written" absent "$D/manifest/repos.tsv"
printf '%s\n' '# more code' '~/clients' > "$D/repo-roots.txt"
run "" capture
check "G1 repo-roots.txt adds a folder to search" out_has "Found 2 git repositories."
rm -rf "$H/code"; rm -f "$D/repo-roots.txt"
run "" capture
check "G1 with no code folder, the home folder is searched, but not tools' hidden folders" out_has "Found 1 git repository."

if [ "$MAC" = 1 ]; then
  # --- G2: capture carries what only this Mac has, and changes nothing ---------
  sandbox g2; seed_home
  mkrepo work pushed
  W="$H/code/work"
  printf '.env\n*.log\n' > "$W/.gitignore"; echo gone > "$W/gone.txt"; echo run > "$W/run.sh"
  gitq "$W" add .gitignore gone.txt run.sh; gitq "$W" commit -m base; gitq "$W" push
  echo two >> "$W/a.txt"; gitq "$W" commit -am local-only
  gitq "$W" tag v-local; gitq "$W" branch spike
  echo wip >> "$W/a.txt"; gitq "$W" stash
  echo staged > "$W/staged.txt"; gitq "$W" add staged.txt
  echo unstaged >> "$W/a.txt"; rm "$W/gone.txt"; chmod +x "$W/run.sh"
  echo notes > "$W/notes.txt"; echo 'SECRET=from-the-old-mac' > "$W/.env"; echo noise > "$W/build.log"
  echo private.txt >> "$W/.git/info/exclude"; echo mine > "$W/private.txt"
  printf '#!/bin/sh\nexit 0\n' > "$W/.git/hooks/pre-commit"; chmod +x "$W/.git/hooks/pre-commit"
  mkrepo solo; echo two > "$H/code/solo/b.txt"; gitq "$H/code/solo" add b.txt; gitq "$H/code/solo" commit -m two
  mkrepo tidy pushed
  before="$(snap "$H/code")"
  run "$GOODIN" capture
  check "G2 capture finishes" test "$RC" -ne 1
  check "G2 capture leaves the repositories exactly as they were" test "$before" = "$(snap "$H/code")"
  check "G2 the report counts them" file_has "$D/manifest/capture-report.txt" "repositories:    3 (2 with work that exists only on this Mac)"
  check "G2 it says what travels" out_has "~/code/work: cloned again from $SB/remote-work.git; carries 1 commit(s) on no remote, 1 stash(es)"
  check "G2 a repository with no remote travels whole" out_has "~/code/solo: it has no remote, so its whole history is carried"
  check "G2 a fully pushed one is only cloned again" out_has "~/code/tidy: nothing exists only here"
  check "G2 the .env stays out of plaintext" bash -c '! grep -rqF "SECRET=from-the-old-mac" "$1/payload" "$1/manifest"' _ "$D"
  check "G2 the repository list has all three" test "$(grep -c . "$D/manifest/repos.tsv")" = 3
  check "G2 a stash counts as a stash, not as commits" file_has "$D/manifest/repos.tsv" "code/work$TAB$SB/remote-work.git${TAB}1${TAB}1$TAB"

  # --- G3: plan, restore, re-run, doctor ---------------------------------------
  OLDH="$H"
  newhome_for_restore
  run "" restore --plan --only repos
  check "G3 the plan exits 0" rc_is 0
  check "G3 the plan shows the clone and the work on top" out_has "REPO ~/code/work  clone from $SB/remote-work.git, then add 1 commit(s) that are on no remote, 1 stash(es)"
  check "G3 the plan shows a repository with no remote" out_has "REPO ~/code/solo  create it with its whole history"
  check "G3 the plan changes nothing" absent "$H/code"
  run "$PASS1\n" restore --yes --only repos
  check "G3 restore exits 0" rc_is 0
  for r in work solo tidy; do
    check "G3 ~/code/$r is as it was on the old Mac" same_repo "$OLDH/code/$r" "$H/code/$r"
  done
  check "G3 the git-ignored .env is back" file_has "$H/code/work/.env" "SECRET=from-the-old-mac"
  check "G3 a file excluded in .git/info is still excluded" file_has "$H/code/work/.git/info/exclude" "private.txt"
  check "G3 the hook is back, executable" test -x "$H/code/work/.git/hooks/pre-commit"
  check "G3 the executable bit change is back" test -x "$H/code/work/run.sh"
  check "G3 ignored build output is not carried" absent "$H/code/work/build.log"
  check "G3 the receipt is written" exists "$S/receipts/repos"
  check "G3 each repository is in the undo journal" test "$(cat "$S"/restores/restore-*/journal.tsv | grep -c '^REPO')" = 3
  check "G3 no build folder is left behind" no_build_dirs "$H/code"
  check "G3 no mount or temp folder is left behind" bash -c 'ls "$1"/migmnt.* "$1"/migrepo.* >/dev/null 2>&1 && exit 1; mount | grep -q migmnt && exit 1; exit 0' _ "$TM"
  run "$PASS1\n" restore --yes --only repos
  check "G3 a second restore exits 0" rc_is 0
  check "G3 and finds them already restored" out_has "~/code/work: already restored"
  check "G3 a re-run that changes nothing leaves no new undo run" test "$(ls -d "$S"/restores/restore-* | wc -l | tr -d ' ')" = 1
  run "" doctor
  check "G3 doctor finds them all" out_has "all 3 captured repositories are here, exactly as on the old Mac"

  # --- G4: undo moves them aside, and keeps one you changed --------------------
  echo mine >> "$H/code/work/a.txt"
  run "" undo --yes
  check "G4 undo exits 3 when it kept one" rc_is 3
  check "G4 an unchanged repository is moved aside, not deleted" exists "$(ls -d "$S"/restores/restore-*/undone-repos | head -1)/code/solo/.git"
  check "G4 it is gone from the code folder" absent "$H/code/solo"
  check "G4 a repository changed since is kept" file_has "$H/code/work/a.txt" "mine"
  check "G4 and undo says why" out_has "repository changed since the restore"
  check "G4 the receipt is cleared" absent "$S/receipts/repos"
  run "" doctor
  check "G4 doctor sees the missing ones" out_has "not restored yet: ~/code/solo, ~/code/tidy"
  run "" undo --yes --force "$(basename "$(ls -d "$S"/restores/restore-* | head -1)")"
  check "G4 --force moves the changed one aside too" absent "$H/code/work"
  check "G4 with your change kept" file_has "$(ls -d "$S"/restores/restore-* | head -1)/undone-repos/code/work/a.txt" "mine"

  # --- G5: what is already in a repository's place ------------------------------
  newhome_for_restore
  mkdir -p "$H/code/work" "$H/code/solo"
  echo 'SECRET=from-the-old-mac' > "$H/code/work/.env"
  gitq "$H/code/solo" init; echo other > "$H/code/solo/other.txt"
  gitq "$H/code/solo" add other.txt; gitq "$H/code/solo" commit -m other
  run "$PASS1\n" restore --yes --only repos
  check "G5 a different repository in the way is a warning (exit 3)" rc_is 3
  check "G5 it is left alone" file_has "$H/code/solo/other.txt" "other"
  check "G5 and restore says how to get the old Mac's" out_has "move that folder aside and run: migrate restore --only repos"
  check "G5 a folder holding only a matching .env becomes the repository" same_repo "$OLDH/code/work" "$H/code/work"
  check "G5 and restore says it kept the file" out_has "already in its folder were kept"
  check "G5 the step is not marked as done" absent "$S/receipts/repos"
  # A folder holding a file the repository does not have: kept, so not an exact match.
  newhome_for_restore
  mkdir -p "$H/code/work"; echo mine > "$H/code/work/extra.txt"
  run "$PASS1\n" restore --yes --only repos
  check "G5 a folder with a file of its own becomes the repository, with a warning (exit 3)" rc_is 3
  check "G5 and restore does not call it an exact match" out_has "~/code/work: restored, but it does not match the old Mac exactly"
  check "G5 it names the file that differs" out_has "this Mac: ? extra.txt"
  check "G5 the file is kept" file_has "$H/code/work/extra.txt" "mine"
  run "" doctor
  check "G5 doctor agrees" out_has "restored, but not exactly as on the old Mac: ~/code/work"
  # A folder where the repository has a file, and a move that fails part way, change nothing.
  newhome_for_restore
  mkdir -p "$H/code/work/a.txt"
  echo mine > "$H/code/work/unique.txt"; echo child > "$H/code/work/a.txt/child"
  run "$PASS1\n" restore --yes --only repos
  check "G5 a folder where the repository has a file is refused" out_has "where the old Mac's repository has the file a.txt"
  check "G5 and what was there is untouched" file_has "$H/code/work/unique.txt" "mine"
  check "G5 all of it" file_has "$H/code/work/a.txt/child" "child"
  newhome_for_restore
  mkdir -p "$H/code/work/locked"
  echo mine > "$H/code/work/unique.txt"; echo kept > "$H/code/work/locked/b"
  chmod 555 "$H/code/work/locked"
  run "$PASS1\n" restore --yes --only repos
  chmod 755 "$H/code/work/locked"
  check "G5 a move that fails part way exits 1" rc_is 1
  check "G5 and puts back what it had moved" file_has "$H/code/work/unique.txt" "mine"
  check "G5 and keeps the rest" file_has "$H/code/work/locked/b" "kept"
  check "G5 and says the folder was left as it was" out_has "so its folder was left as it was"
  check "G5 no build folder is left after a failed merge" no_build_dirs "$H/code"

  # --- G6: a remote that lost commits, a remote that is gone, and a retry -------
  sandbox g6; seed_home
  git init --bare -q "$SB/rw.git"
  mkdir -p "$H/code/rw"; gitq "$H/code/rw" init
  echo a > "$H/code/rw/a"; gitq "$H/code/rw" add a; gitq "$H/code/rw" commit -m a
  echo b > "$H/code/rw/b"; gitq "$H/code/rw" add b; gitq "$H/code/rw" commit -m b
  gitq "$H/code/rw" remote add origin "file://$SB/rw.git"; gitq "$H/code/rw" push -u origin main
  echo c > "$H/code/rw/c"; gitq "$H/code/rw" add c; gitq "$H/code/rw" commit -m c
  mkrepo moved pushed; echo two >> "$H/code/moved/a.txt"; gitq "$H/code/moved" commit -am two
  run "$GOODIN" capture
  OLDH="$H"
  # The remote's history is rewritten: it loses the commit the carried work builds on.
  # (--git-dir: newer git refuses -C on a bare repository.)
  git --git-dir="$SB/rw.git" update-ref refs/heads/main "$(git -C "$OLDH/code/rw" rev-parse HEAD~2)"
  mv "$SB/remote-moved.git" "$SB/remote-moved.away"
  newhome_for_restore
  run "$PASS1\n" restore --yes --only repos
  check "G6 restore exits 1 when a repository could not be rebuilt" rc_is 1
  check "G6 a remote that lost commits says how to carry the full history" out_has "CAPTURE_REPOS_FULL=1"
  check "G6 a remote that cannot be reached says so" out_has "could not clone it from $SB/remote-moved.git"
  check "G6 nothing half-built is left" absent "$H/code/rw"
  check "G6 no build folder is left" no_build_dirs "$H/code"
  check "G6 no receipt" absent "$S/receipts/repos"
  mv "$SB/remote-moved.away" "$SB/remote-moved.git"
  run "$PASS1\n" restore --yes --only repos
  check "G6 a retry restores the one whose remote is back" same_repo "$OLDH/code/moved" "$H/code/moved"
  H="$OLDH"; XENV=(CAPTURE_REPOS_FULL=1)
  run "$GOODIN" capture
  XENV=()
  newhome_for_restore
  run "$PASS1\n" restore --yes --only repos
  check "G6 after a capture with CAPTURE_REPOS_FULL=1 it restores" rc_is 0
  check "G6 exactly" same_repo "$OLDH/code/rw" "$H/code/rw"

  # --- G7: a password in a remote URL never reaches plaintext -------------------
  sandbox g7; seed_home
  mkrepo tokened
  gitq "$H/code/tokened" remote add origin "https://x-access-token:$FAKE_TOKEN@example.invalid/o/r.git"
  run "$GOODIN" capture
  check "G7 capture finishes" test "$RC" -ne 1
  check "G7 the repository list shows the URL without the password" file_has "$D/manifest/repos.tsv" "https://example.invalid/o/r.git"
  check "G7 the token is nowhere in plaintext" bash -c '! grep -rqF "$2" "$1"' _ "$D" "$FAKE_TOKEN"

  # --- G8: what the remote has now decides what travels, not this Mac's view of it ---
  sandbox g8; seed_home
  mkrepo squashed pushed
  Q="$H/code/squashed"
  gitq "$Q" checkout -b feature; echo f > "$Q/f.txt"; gitq "$Q" add f.txt; gitq "$Q" commit -m feat
  gitq "$Q" push -u origin feature; gitq "$Q" checkout main
  gitq "$Q" tag -a v1 -m release
  # Squash-merged and deleted on the remote; this Mac still has origin/feature.
  git --git-dir="$SB/remote-squashed.git" update-ref -d refs/heads/feature
  mkrepo offline pushed
  mv "$SB/remote-offline.git" "$SB/remote-offline.away"
  # All it has that the remote lacks is a tag, so what travels for it is only that tag.
  mkrepo tagonly pushed
  gitq "$H/code/tagonly" tag -a v2 -m release
  # A shallow clone whose remote cannot be reached, and an untracked link to a folder.
  mkrepo deep pushed
  echo two >> "$H/code/deep/a.txt"; gitq "$H/code/deep" commit -am two; gitq "$H/code/deep" push
  gitq "$H/code" clone --depth 1 --branch main "file://$SB/remote-deep.git" shallow
  mv "$SB/remote-deep.git" "$SB/remote-deep.away"
  mkrepo linky pushed
  mkdir "$H/code/linky/d"; echo in > "$H/code/linky/d/in.txt"; ln -s d "$H/code/linky/a-link"; echo z > "$H/code/linky/z.txt"
  # A committed folder replaced by a file, and a committed file replaced by a folder.
  mkrepo swap pushed
  mkdir "$H/code/swap/dir"; echo a > "$H/code/swap/dir/a"; echo f > "$H/code/swap/f2"
  gitq "$H/code/swap" add dir f2; gitq "$H/code/swap" commit -m tree; gitq "$H/code/swap" push
  rm -r "$H/code/swap/dir" "$H/code/swap/f2"; echo now-a-file > "$H/code/swap/dir"
  mkdir "$H/code/swap/f2"; echo x > "$H/code/swap/f2/x"
  echo nl > "$H/code/swap/new"$'\n'"line"
  # Local edits git is told to look past.
  mkrepo flags pushed
  for f in cfg1 cfg2 cfg3; do echo base > "$H/code/flags/$f"; done
  gitq "$H/code/flags" add cfg1 cfg2 cfg3; gitq "$H/code/flags" commit -m cfg; gitq "$H/code/flags" push
  gitq "$H/code/flags" update-index --assume-unchanged cfg1 cfg3
  gitq "$H/code/flags" update-index --skip-worktree cfg2
  echo local-edit > "$H/code/flags/cfg1"; echo local-edit > "$H/code/flags/cfg2"
  # A remote given as a path relative to the repository.
  mkrepo rel pushed
  gitq "$H/code/rel" remote set-url origin ../../../remote-rel.git
  # A remote reached only through the repository's own ssh command (a stand-in for ssh
  # that runs the remote side here).
  printf '%s\n' '#!/bin/sh' '[ "$1" = "-G" ] && exit 1' \
    'while [ $# -gt 0 ]; do case "$1" in -o|-p) shift 2 ;; -*) shift ;; *) break ;; esac; done' \
    'shift; exec sh -c "$*"' > "$SB/fakessh"
  chmod +x "$SB/fakessh"
  mkrepo sshy pushed
  gitq "$H/code/sshy" remote set-url origin "ssh://fake.invalid$SB/remote-sshy.git"
  gitq "$H/code/sshy" config core.sshCommand "$SB/fakessh"
  # A git-ignored .env, which a copy cloned by hand on the new Mac would not have.
  mkrepo envy pushed
  echo .env > "$H/code/envy/.gitignore"; gitq "$H/code/envy" add .gitignore; gitq "$H/code/envy" commit -m ignore
  gitq "$H/code/envy" push; echo 'KEY=from-the-old-mac' > "$H/code/envy/.env"; chmod 600 "$H/code/envy/.env"
  printf '#!/bin/sh\nexit 0\n' > "$H/code/envy/.git/hooks/pre-push"; chmod +x "$H/code/envy/.git/hooks/pre-push"
  # Untracked files with names git's lists of names would misread.
  mkrepo oddq; echo plain > "$H/code/oddq/q"; echo quoted > "$H/code/oddq/\"q\""
  mkrepo oddnl; echo x > "$H/code/oddnl/x"; echo y > "$H/code/oddnl/y"; echo both > "$H/code/oddnl/x"$'\n'"y"
  mkrepo oddcr; echo c > "$H/code/oddcr/c"; echo cr > "$H/code/oddcr/c"$'\r'
  # A submodule moved to another commit, with the move staged.
  mkrepo sub pushed; echo two >> "$H/code/sub/a.txt"; gitq "$H/code/sub" commit -am two; gitq "$H/code/sub" push
  mkrepo super pushed
  gitq "$H/code/super" -c protocol.file.allow=always submodule add "$SB/remote-sub.git" mod
  gitq "$H/code/super/mod" checkout HEAD~1; gitq "$H/code/super" add mod; gitq "$H/code/super" commit -m sub
  gitq "$H/code/super" push; gitq "$H/code/super/mod" checkout main; gitq "$H/code/super" add mod
  check "G8 (the submodule move is staged)" test "$(git -C "$H/code/super" diff --cached --name-only)" = mod
  # Git LFS: commits hold pointers, the contents are in .git/lfs/objects (written here
  # by hand, as git-lfs would).
  lfsobj() {   # lfsobj REPO CONTENT -> where REPO keeps that content
    local oid; oid="$(printf '%s' "$2" | shasum -a 256 | cut -d' ' -f1)"
    printf '%s/.git/lfs/objects/%s/%s/%s\n' "$1" "${oid:0:2}" "${oid:2:2}" "$oid"
  }
  lfsadd() {   # lfsadd REPO FILE CONTENT: stage FILE as a pointer to CONTENT
    local o; o="$(lfsobj "$1" "$3")"
    mkdir -p "$(dirname "$o")"; printf '%s' "$3" > "$o"
    printf 'version https://git-lfs.github.com/spec/v1\noid sha256:%s\nsize %s\n' "$(basename "$o")" "${#3}" > "$1/$2"
    gitq "$1" add "$2"
  }
  mkrepo lfsy pushed
  lfsadd "$H/code/lfsy" pushed.bin "content the LFS store has"; gitq "$H/code/lfsy" commit -m pushed; gitq "$H/code/lfsy" push
  lfsadd "$H/code/lfsy" local.bin "content only this Mac has"; gitq "$H/code/lfsy" commit -m local
  lfsadd "$H/code/lfsy" staged.bin "staged content"
  mkrepo lfsolo
  lfsadd "$H/code/lfsolo" solo.bin "content of a repository with no remote"; gitq "$H/code/lfsolo" commit -m solo
  # A repository with no commit yet: a staged file, edited since.
  mkdir -p "$H/code/unborn"; gitq "$H/code/unborn" init
  echo staged > "$H/code/unborn/s.txt"; gitq "$H/code/unborn" add s.txt; echo edited >> "$H/code/unborn/s.txt"
  # One with no commit yet whose remote cannot be reached.
  mkdir -p "$H/code/unbornr"; gitq "$H/code/unbornr" init; gitq "$H/code/unbornr" remote add origin "$SB/remote-never.git"
  echo staged > "$H/code/unbornr/s.txt"; gitq "$H/code/unbornr" add s.txt; echo new > "$H/code/unbornr/u.txt"
  # Everything pushed but a note and a ref of its own beside its branches and tags, and a
  # hook that runs a helper kept in a folder of its own.
  mkrepo noted pushed
  gitq "$H/code/noted" notes add -m "reviewed on the old Mac" HEAD
  gitq "$H/code/noted" update-ref refs/backup/before-rewrite HEAD
  mkdir -p "$H/code/noted/.git/hooks/lib"
  printf '#!/bin/sh\nexec "$(dirname "$0")/lib/check.sh"\n' > "$H/code/noted/.git/hooks/pre-commit"
  printf '#!/bin/sh\nexit 0\n' > "$H/code/noted/.git/hooks/lib/check.sh"
  chmod +x "$H/code/noted/.git/hooks/pre-commit" "$H/code/noted/.git/hooks/lib/check.sh"
  # One whose git folder is kept apart (so its .git is a file), with no remote, an edit
  # and a hook; a linked worktree; and a bare repository with a worktree of its own,
  # both reached through .git files.
  mkdir -p "$H/code/sepg" "$H/gitdirs"; gitq "$H/code/sepg" init --separate-git-dir="$H/gitdirs/sepg.git"
  echo one > "$H/code/sepg/a.txt"; gitq "$H/code/sepg" add a.txt; gitq "$H/code/sepg" commit -m "only on this Mac"
  echo edited >> "$H/code/sepg/a.txt"
  printf '#!/bin/sh\nexit 0\n' > "$H/gitdirs/sepg.git/hooks/pre-commit"; chmod +x "$H/gitdirs/sepg.git/hooks/pre-commit"
  check "G8 (its .git is a file)" test -f "$H/code/sepg/.git"
  mkrepo wtmain pushed; gitq "$H/code/wtmain" worktree add -b side "$H/code/wtlink"
  echo new > "$H/code/wtlink/new.txt"
  mkdir -p "$H/code/bw"; git clone -q --bare "$SB/remote-wtmain.git" "$H/code/bw/.bare" >/dev/null 2>&1
  printf 'gitdir: ./.bare\n' > "$H/code/bw/.git"; gitq "$H/code/bw" worktree add "$H/code/bw/w1" main
  check "G8 (the bare repository has a worktree)" test -f "$H/code/bw/w1/.git"
  run "$GOODIN" capture
  check "G8 one whose git folder is kept apart is carried" out_has "~/code/sepg: it has no remote, so its whole history is carried"
  check "G8 and capture says where its git folder will be" out_has "sepg.git: on the new Mac it is put inside the repository, as .git"
  check "G8 a linked worktree is not carried on its own" out_has "~/code/wtlink: not carried: it is a linked worktree of "
  check "G8 and its uncommitted changes are named" out_has "~/code/wtlink has uncommitted changes that are not carried"
  check "G8 a submodule is not carried on its own" out_has "~/code/super/mod: not carried: it is a submodule: "
  check "G8 a .git file pointing at a bare repository is not carried" out_has "~/code/bw: not carried: its .git file points at a bare repository"
  check "G8 nor a worktree of that bare repository" out_has "~/code/bw/w1: not carried: it is a linked worktree of a bare repository"
  check "G8 Git LFS contents the remote may lack are carried" out_has "1 changed or untracked file(s); with the contents of 2 Git LFS file(s) it points at"
  check "G8 all of them when there is no remote" out_has "~/code/lfsolo: it has no remote, so its whole history is carried; with the contents of 1 Git LFS file(s) it points at"
  check "G8 notes and other refs of its own count as work only here" out_has "~/code/noted: cloned again from $SB/remote-noted.git; carries 0 commit(s) on no remote, 0 stash(es), 0 changed or untracked file(s), 2 other ref(s) of its own (notes, say)"
  check "G8 one with no commit yet whose remote cannot be asked is captured" out_has "~/code/unbornr: its remote could not be asked what it has"
  check "G8 its own ssh command reaches the remote" out_has "~/code/sshy: nothing exists only here: it is cloned again from ssh://fake.invalid"
  check "G8 a relative remote is asked from the repository" out_has "~/code/rel: nothing exists only here: it is cloned again from ../../../remote-rel.git"
  check "G8 capture finishes" test "$RC" -ne 1
  check "G8 a branch deleted on the remote counts as work only here" out_has "~/code/squashed: cloned again from $SB/remote-squashed.git; carries 1 commit(s) on no remote"
  check "G8 so does a tag the remote does not have" out_has "1 tag(s) the remote does not have"
  check "G8 a remote that cannot be asked gets the whole history carried" out_has "~/code/offline: its remote could not be asked what it has"
  OLDH="$H"
  newhome_for_restore
  mv "$SB/remote-tagonly.git" "$SB/remote-tagonly.away"
  run "$PASS1\n" restore --yes --only repos
  check "G8 restore exits 1 while a remote it needs cannot be reached" rc_is 1
  check "G8 the deleted branch and the unpushed tag are back" same_repo "$OLDH/code/squashed" "$H/code/squashed"
  check "G8 a repository whose remote is gone is rebuilt from its carried history" same_repo "$OLDH/code/offline" "$H/code/offline"
  check "G8 and restore says to fetch once the remote is back" out_has "so it was rebuilt from the history carried for it"
  check "G8 one carried only in part is not rebuilt without its remote" absent "$H/code/tagonly"
  check "G8 and says to sign in and retry" out_has "could not clone it from $SB/remote-tagonly.git"
  check "G8 not that its remote lost commits" out_lacks "no longer has"
  check "G8 one with a staged move of a submodule matches the old Mac" out_has "~/code/super: restored; it matches the old Mac"
  check "G8 so does one with local notes and a ref of its own" out_has "~/code/noted: restored; it matches the old Mac"
  check "G8 one with no commit yet is created without its unreachable remote" out_has "it has no commit yet, so it was created without its remote"
  check "G8 one whose git folder was kept apart matches the old Mac" out_has "~/code/sepg: restored; it matches the old Mac"
  mv "$SB/remote-tagonly.away" "$SB/remote-tagonly.git"
  run "$PASS1\n" restore --yes --only repos
  check "G8 a retry once the remote is back restores it" rc_is 0
  check "G8 exactly" same_repo "$OLDH/code/tagonly" "$H/code/tagonly"
  check "G8 the shallow clone was shallow on the old Mac" test -f "$OLDH/code/shallow/.git/shallow"
  check "G8 rebuilt without its remote, its history can be read" git -C "$H/code/shallow" rev-list --count HEAD
  check "G8 and it matches the old Mac" same_repo "$OLDH/code/shallow" "$H/code/shallow"
  check "G8 a repository with an untracked link to a folder is restored" same_repo "$OLDH/code/linky" "$H/code/linky"
  check "G8 folders and files swapped for each other are restored" same_repo "$OLDH/code/swap" "$H/code/swap"
  check "G8 a repository is cloned with its own ssh command" same_repo "$OLDH/code/sshy" "$H/code/sshy"
  check "G8 with its git-ignored .env" file_has "$H/code/envy/.env" "from-the-old-mac"
  check "G8 files marked assume-unchanged or skip-worktree keep their flags" same_repo "$OLDH/code/flags" "$H/code/flags"
  check "G8 and their local edits" file_has "$H/code/flags/cfg1" "local-edit"
  check "G8 both kinds" file_has "$H/code/flags/cfg2" "local-edit"
  check "G8 a relative remote is cloned from beside its place" same_repo "$OLDH/code/rel" "$H/code/rel"
  check "G8 a staged move of a submodule is staged again" test "$(git -C "$OLDH/code/super" ls-files -s mod)" = "$(git -C "$H/code/super" ls-files -s mod)"
  check "G8 the .env keeps its permissions" test "$(stat -f %Lp "$H/code/envy/.env")" = 600
  check "G8 untracked files with odd names are back" file_has "$H/code/oddnl/x"$'\n'"y" "both"
  check "G8 the Git LFS content only the old Mac had is back" file_has "$(lfsobj "$H/code/lfsy" "content only this Mac has")" "content only this Mac has"
  check "G8 so is that of a staged file" file_has "$(lfsobj "$H/code/lfsy" "staged content")" "staged content"
  check "G8 and that of a repository with no remote" file_has "$(lfsobj "$H/code/lfsolo" "content of a repository with no remote")" "content of a repository with no remote"
  check "G8 but not what the remote's LFS store has" absent "$(lfsobj "$H/code/lfsy" "content the LFS store has")"
  check "G8 a repository with no commit yet is restored" same_repo "$OLDH/code/unborn" "$H/code/unborn"
  check "G8 so is one whose remote cannot be reached" same_repo "$OLDH/code/unbornr" "$H/code/unbornr"
  check "G8 with that remote" test "$(git -C "$H/code/unbornr" remote get-url origin 2>&1)" = "$SB/remote-never.git"
  check "G8 local notes are back" test "$(GIT_CONFIG_GLOBAL=/dev/null git -C "$H/code/noted" notes show HEAD 2>&1)" = "reviewed on the old Mac"
  check "G8 so is a ref of its own" test "$(git -C "$H/code/noted" rev-parse -q --verify refs/backup/before-rewrite)" = "$(git -C "$OLDH/code/noted" rev-parse HEAD)"
  check "G8 a hook's helper in a folder of its own is back" test -x "$H/code/noted/.git/hooks/lib/check.sh"
  check "G8 so the hook runs" sh -c 'cd "$1" && .git/hooks/pre-commit' _ "$H/code/noted"
  check "G8 one whose git folder was kept apart is back, with its commit and edit" same_repo "$OLDH/code/sepg" "$H/code/sepg"
  check "G8 with that folder inside it" test -d "$H/code/sepg/.git"
  check "G8 and its hook" test -x "$H/code/sepg/.git/hooks/pre-commit"
  echo changed >> "$H/code/linky/z.txt"
  echo changed >> "$H/code/oddq/\"q\""; echo changed >> "$H/code/oddnl/x"$'\n'"y"; echo changed >> "$H/code/oddcr/c"$'\r'
  echo again >> "$H/code/unborn/s.txt"
  run "$PASS1\n" restore --yes --only repos
  check "G8 a change after an untracked link to a folder is still noticed" out_has "~/code/linky: restored earlier and changed since"
  check "G8 not taken for a match" out_lacks "~/code/linky: already restored"
  check "G8 a change to a file named in quotes is noticed" out_has "~/code/oddq: restored earlier and changed since"
  check "G8 a change to a file with a line break in its name is noticed" out_has "~/code/oddnl: restored earlier and changed since"
  check "G8 a change to a file whose name ends in a carriage return is noticed" out_has "~/code/oddcr: restored earlier and changed since"
  check "G8 a change to a staged file in a repository with no commit yet is noticed" out_has "~/code/unborn: restored earlier and changed since"
  # What restore records when the result was not exact: what it got differs from the capture.
  awk -F'\t' -v OFS='\t' '$1 ~ /\/code\/linky$/ { $3 = "not-what-was-captured" } { print }' "$S/repos-restored.tsv" > "$TM/record"
  mv "$TM/record" "$S/repos-restored.tsv"
  run "" doctor
  check "G8 doctor warns about a repository that was not restored exactly" out_has "restored, but not exactly as on the old Mac: ~/code/linky"
  check "G8 and does not count it as fine" out_lacks "changed since they were restored, which is fine"
  newhome_for_restore
  mkdir -p "$H/code"; gitq "$H/code" clone --branch main "$SB/remote-envy.git" envy
  check "G8 (the copy cloned by hand is there)" test -f "$H/code/envy/.gitignore"
  # A copy with all of the old Mac's work but the Git LFS contents only it had.
  cp -Rp "$OLDH/code/lfsy" "$H/code/lfsy"; rm -rf "$H/code/lfsy/.git/lfs"
  run "$PASS1\n" restore --yes --only repos
  check "G8 a copy without the Git LFS contents only the old Mac had is not taken as restored" out_has "~/code/lfsy: a copy of it is already there with the old Mac's work, but not with the old Mac's Git LFS file contents, so it was left alone"
  check "G8 a copy cloned by hand without its .env is not taken as restored" out_has "~/code/envy: a copy of it is already there and differs"
  cp "$OLDH/code/envy/.env" "$H/code/envy/.env"; chmod 644 "$H/code/envy/.env"
  run "$PASS1\n" restore --yes --only repos
  check "G8 nor one whose .env others can read, where the old Mac's was private" out_has "~/code/envy: a copy of it is already there and differs"
  chmod 600 "$H/code/envy/.env"
  run "$PASS1\n" restore --yes --only repos
  check "G8 nor one with the old Mac's work but not its hooks" out_has "~/code/envy: a copy of it is already there with the old Mac's work, but not with the old Mac's hooks, so it was left alone"
  check "G8 which is left as it is" absent "$H/code/envy/.git/hooks/pre-push"
  run "" restore --plan --only repos
  check "G8 the plan does not call such a copy restored either" out_has "a copy with the old Mac's work is already there"
  cp -p "$OLDH/code/envy/.git/hooks/pre-push" "$H/code/envy/.git/hooks/"
  run "$PASS1\n" restore --yes --only repos
  check "G8 with them, a copy cloned by hand matches the old Mac" out_has "~/code/envy: already restored: it matches the old Mac"
  check "G8 the copy without Git LFS contents is left as it is" absent "$(lfsobj "$H/code/lfsy" "content only this Mac has")"
  cp -Rp "$OLDH/code/lfsy/.git/lfs" "$H/code/lfsy/.git/lfs"
  run "$PASS1\n" restore --yes --only repos
  check "G8 with them, it matches the old Mac" out_has "~/code/lfsy: already restored: it matches the old Mac"

  # --- G9: undo keeps a repository that holds one it keeps ---------------------
  sandbox g9; seed_home
  mkrepo parent pushed
  mkdir -p "$H/code/parent/child"; gitq "$H/code/parent/child" init
  echo c > "$H/code/parent/child/c.txt"; gitq "$H/code/parent/child" add c.txt; gitq "$H/code/parent/child" commit -m c
  run "$GOODIN" capture
  check "G9 capture finds the inner one too" out_has "~/code/parent/child: it has no remote"
  OLDH="$H"
  newhome_for_restore
  run "$PASS1\n" restore --yes --only repos
  check "G9 both are restored" same_repo "$OLDH/code/parent/child" "$H/code/parent/child"
  echo mine >> "$H/code/parent/child/c.txt"
  run "" undo --yes
  check "G9 undo keeps the inner one you changed" file_has "$H/code/parent/child/c.txt" "mine"
  check "G9 and the one that holds it" exists "$H/code/parent/.git"
  check "G9 and says why" out_has "which stays, so it stays too"
  run "" undo --yes --force "$(basename "$(ls -d "$S"/restores/restore-* | head -1)")"
  check "G9 --force moves both aside" absent "$H/code/parent"
  check "G9 with your change kept" file_has "$(ls -d "$S"/restores/restore-* | head -1)/undone-repos/code/parent/child/c.txt" "mine"

  # --- G10: a merge or a rebase stopped part way is finished first ---------------
  sandbox g10; seed_home
  for r in merging rebasing; do
    mkrepo "$r" pushed
    gitq "$H/code/$r" checkout -b other; echo theirs > "$H/code/$r/a.txt"; gitq "$H/code/$r" commit -am theirs
    gitq "$H/code/$r" checkout main; echo ours > "$H/code/$r/a.txt"; gitq "$H/code/$r" commit -am ours
  done
  gitq "$H/code/merging" merge other; gitq "$H/code/rebasing" rebase other
  mkrepo calm pushed
  check "G10 (both stopped on a conflict)" test -f "$H/code/merging/.git/MERGE_HEAD" -a -d "$H/code/rebasing/.git/rebase-merge"
  run "$GOODIN" capture
  check "G10 capture reports an error" rc_is 1
  check "G10 it says to finish or stop the merge" out_has "~/code/merging could not be captured: it is in the middle of a merge: finish it (git commit) or stop it (git merge --abort)"
  check "G10 and the rebase" out_has "~/code/rebasing could not be captured: it is in the middle of a rebase: finish it (git rebase --continue) or stop it (git rebase --abort)"
  check "G10 neither is in the repository list" bash -c '! grep -qE "^code/(merging|rebasing)" "$1"' _ "$D/manifest/repos.tsv"
  check "G10 the others still travel" file_has "$D/manifest/repos.tsv" "code/calm"
  check "G10 the merge is left as it was" test -f "$H/code/merging/.git/MERGE_HEAD"
  gitq "$H/code/merging" merge --abort; gitq "$H/code/rebasing" rebase --abort
  run "$GOODIN" capture
  check "G10 once they are stopped, capture carries them" test "$(grep -c . "$D/manifest/repos.tsv")" = 3
else
  skip "G2-G10 repository round trips need macOS (hdiutil)"
fi

printf '\n== admin ==\n'
# asked -> how many times the fake sudo asked for a password in this sandbox
asked() { grep -c 'ASKED' "$FL"; }
sudo_lines() { grep '^sudo ' "$FL"; }
MPKG="https://distfiles.macports.org/MacPorts/MacPorts-2.10.5-15-Sequoia.pkg"

# --- A1: listing and planning ask for nothing and change nothing -------------
sandbox a1; mkdir -p "$D/manifest"
printf '10.0.0.5 build.internal ci.internal\n' > "$D/manifest/hosts.txt"
before="$(snap "$SYS")"
run "" admin
check "A1 the list shows every admin step" bash -c 'for a in command-line-tools homebrew macports ports touchid-sudo hosts swiftdialog; do printf "%s\n" "$1" | grep -q "^  $a " || exit 1; done' _ "$OUT"
run "" admin --plan hosts touchid-sudo
check "A1 --plan says what would change" out_has "add 2 entries to /etc/hosts (backed up first): build.internal, ci.internal"
check "A1 --plan exits 0" rc_is 0
check "A1 listing and planning ask for no password" test "$(asked)" = 0
check "A1 and change nothing" test "$before" = "$(snap "$SYS")"
run "" admin no-such-step
check "A1 an unknown step is refused (exit 2)" rc_is 2

# --- A2: one batch, one password, forgotten before and after ------------------
sandbox a2; mkdir -p "$D/manifest" "$SB/sudo"
printf '10.0.0.5 build.internal ci.internal\n' > "$D/manifest/hosts.txt"
cp "$SYS/etc/hosts" "$SB/hosts.orig"
: > "$SB/sudo/cached"   # sudo remembered a password from before this run
run "" admin hosts touchid-sudo
check "A2 the batch works (exit 0)" rc_is 0
check "A2 it lists the steps before asking" bash -c 'printf "%s\n" "$1" | awk "/need your password/ { l = NR } /^Password for/ { p = NR } END { exit !(l && p && l < p) }"' _ "$OUT"
check "A2 the password is asked once" test "$(asked)" = 1
check "A2 sudo first forgets a password it remembered" test "$(sudo_lines | head -n 1)" = "sudo -k"
check "A2 and forgets it again at the end" test "$(sudo_lines | tail -n 1)" = "sudo -k"
check "A2 so sudo remembers nothing afterwards" absent "$SB/sudo/cached"
check "A2 the entries are added" file_has "$SYS/etc/hosts" "10.0.0.5 build.internal ci.internal"
check "A2 inside one marked block" test "$(grep -c '^# >>> migration-machine' "$SYS/etc/hosts")" = 1
check "A2 the old lines are kept" file_has "$SYS/etc/hosts" "broadcasthost"
check "A2 Touch ID goes in sudo_local" file_has "$SYS/etc/pam.d/sudo_local" "auth       sufficient     pam_tid.so"
check "A2 /etc/pam.d/sudo itself is not touched" test "$(printf '%b' "$PAM_SUDO")" = "$(cat "$SYS/etc/pam.d/sudo")"
check "A2 the old /etc/hosts is backed up" bash -c 'cmp -s "$1" "$2"/admin-*/backup/etc/hosts' _ "$SB/hosts.orig" "$S/admin"
check "A2 a root command only ever names a full path" bash -c '! grep "^sudo RUN [^/]" "$1"' _ "$FL"
run "" admin hosts touchid-sudo
check "A2 run again, there is nothing to do (exit 0)" rc_is 0
check "A2 and it asks for nothing" test "$(asked)" = 1
check "A2 and says so" out_has "Nothing here needs your password"
printf '10.0.0.9 nas.internal\n' >> "$D/manifest/hosts.txt"
run "" admin hosts
check "A2 a new entry rewrites the block, not a second one" test "$(grep -c '^# >>> migration-machine' "$SYS/etc/hosts")" = 1
check "A2 and the block has it" file_has "$SYS/etc/hosts" "10.0.0.9 nas.internal"

# --- A3: values from the data folder are checked before anything happens -------
sandbox a3; mkdir -p "$D/manifest"
printf '10.0.0.5 ok.internal\n10.0.0.6 bad;touch${IFS}/tmp/pwned\n' > "$D/manifest/hosts.txt"
before="$(snap "$SYS")"
run "" admin hosts
check "A3 a bad host name is refused (exit 1)" rc_is 1
check "A3 it says which line" out_has 'line 2: "bad;touch${IFS}/tmp/pwned" is not a host name'
check "A3 no password is asked" test "$(asked)" = 0
check "A3 nothing changed" test "$before" = "$(snap "$SYS")"
printf '999.1.1.1 x.internal\n' > "$D/manifest/hosts.txt"
run "" admin --plan hosts
check "A3 a bad address is refused (exit 3)" rc_is 3
check "A3 and named" out_has '"999.1.1.1" is not an IP address'
printf 'git +doc\n$(id)\n' > "$D/manifest/portfile.txt"
run "" admin --plan ports
check "A3 a bad port name is refused" out_has '"$(id)" is not a port name'
run "" admin --plan --macports-pkg "http://example.com/MacPorts.pkg" macports
check "A3 a MacPorts installer address must be https (exit 3)" rc_is 3
check "A3 and it says so" out_has "https"

# --- A4: undo puts system files back, keeps what you edited -------------------
sandbox a4; mkdir -p "$D/manifest"
printf '10.0.0.5 build.internal\n' > "$D/manifest/hosts.txt"
cp "$SYS/etc/hosts" "$SB/hosts.orig"
run "" admin hosts touchid-sudo
run "" undo --list
check "A4 undo --list shows the admin run" out_has "admin-"
: > "$FL"
run "" undo --dry-run
check "A4 undo --dry-run would put /etc/hosts back" out_has "RESTORE  /etc/hosts"
check "A4 and remove sudo_local" out_has "REMOVE   /etc/pam.d/sudo_local"
check "A4 a dry run asks nothing" test "$(asked)" = 0
check "A4 and changes nothing" exists "$SYS/etc/pam.d/sudo_local"
echo '10.1.1.1 mine.internal' >> "$SYS/etc/hosts"
run "" undo --yes
check "A4 a file you edited since is kept (exit 3)" rc_is 3
check "A4 and reported" out_has "KEEP     /etc/hosts"
check "A4 your edit is still there" file_has "$SYS/etc/hosts" "mine.internal"
check "A4 the rest is undone" absent "$SYS/etc/pam.d/sudo_local"
check "A4 with one password" test "$(asked)" = 1
run "" undo --yes --force "$(ls "$S/admin")"
check "A4 --force puts the old file back (exit 0)" rc_is 0
check "A4 exactly as it was" cmp -s "$SB/hosts.orig" "$SYS/etc/hosts"
check "A4 after saving your version" bash -c 'grep -q mine.internal "$1"/admin-*/undo-overwritten/etc/hosts' _ "$S/admin"
run "" undo --yes
check "A4 nothing is left to undo" out_has "already been undone"

# --- A5: older macOS: Touch ID goes in /etc/pam.d/sudo, and undo restores it ----
sandbox a5
printf '# sudo: auth account password session\nauth       sufficient     pam_smartcard.so\nauth       required       pam_opendirectory.so\naccount    required       pam_permit.so\n' > "$SYS/etc/pam.d/sudo"
cp "$SYS/etc/pam.d/sudo" "$SB/sudo.orig"
run "" admin touchid-sudo
check "A5 without sudo_local, Touch ID is added to /etc/pam.d/sudo" file_has "$SYS/etc/pam.d/sudo" "pam_tid.so"
check "A5 before the first auth rule" bash -c 'awk "/pam_tid/ { t = NR } /pam_smartcard/ { s = NR } END { exit !(t && t < s) }" "$1"' _ "$SYS/etc/pam.d/sudo"
check "A5 no sudo_local is created" absent "$SYS/etc/pam.d/sudo_local"
run "" undo --yes
check "A5 undo restores it exactly" cmp -s "$SB/sudo.orig" "$SYS/etc/pam.d/sudo"
sandbox a5b
printf 'auth       optional       /opt/homebrew/lib/pam/pam_reattach.so\nauth       sufficient     pam_opendirectory.so\n' > "$SYS/etc/pam.d/sudo_local"
cp "$SYS/etc/pam.d/sudo_local" "$SB/local.orig"
run "" admin touchid-sudo
check "A5 with rules in sudo_local already, Touch ID goes before the first one that decides" bash -c 'awk "/pam_reattach/ { r = NR } /pam_tid/ { t = NR } /pam_opendirectory/ { o = NR } END { exit !(r && t && o && r < t && t < o) }" "$1"' _ "$SYS/etc/pam.d/sudo_local"
run "" undo --yes
check "A5 and undo restores sudo_local exactly" cmp -s "$SB/local.orig" "$SYS/etc/pam.d/sudo_local"

# --- A6: provision does the admin steps first, then forgets the password -------
admin_manifest() {   # admin_manifest FILE [packageManager]
  printf '%s\n' "{\"name\":\"t\",\"config\":{\"packageManager\":\"${2:-brew}\"},\"steps\":[
 {\"id\":\"xcode-clt\",\"title\":\"CLT\",\"run\":\"steps/xcode-clt.sh\",\"validation\":\"/bin/bash \\\"\$MIGRATE_ROOT/steps/xcode-clt.sh\\\" --check\",\"required\":true},
 {\"id\":\"package-manager\",\"title\":\"PM\",\"run\":\"steps/package-manager.sh\",\"validation\":\"/bin/bash \\\"\$MIGRATE_ROOT/steps/package-manager.sh\\\" --check\",\"required\":true},
 {\"id\":\"probe\",\"title\":\"Probe\",\"run\":\"tests/fixtures/steps/sudo_probe.sh\",\"validation\":\"/bin/bash \\\"\$MIGRATE_ROOT/tests/fixtures/steps/sudo_probe.sh\\\" --check\",\"required\":false},
 {\"id\":\"touchid-sudo\",\"title\":\"Touch ID\",\"run\":\"steps/touchid-sudo.sh\",\"validation\":\"/bin/bash \\\"\$MIGRATE_ROOT/steps/touchid-sudo.sh\\\" --check\",\"required\":false},
 {\"id\":\"hosts\",\"title\":\"Hosts\",\"run\":\"steps/hosts.sh\",\"validation\":\"/bin/bash \\\"\$MIGRATE_ROOT/steps/hosts.sh\\\" --check\",\"required\":false}]}" > "$1"
}
sandbox a6; mkdir -p "$D/manifest" "$SB/markers" "$SB/sudo"
printf '10.0.0.5 build.internal\n' > "$D/manifest/hosts.txt"
admin_manifest "$D/prov.json"
: > "$SB/sudo/cached"
XENV=(MARKER_DIR="$SB/markers")
run "" provision -m "$D/prov.json" --ui cli --skip-verify
check "A6 provision finishes (exit 0)" rc_is 0
check "A6 it asks for the password once" test "$(asked)" = 1
check "A6 the admin steps come before every other step" bash -c 'printf "%s\n" "$1" | awk "/==== Admin steps ====/ { a = NR } /^\\[1\\/5\\]/ { s = NR } END { exit !(a && s && a < s) }"' _ "$OUT"
check "A6 the Command Line Tools are installed" exists "$SYS/Library/Developer/CommandLineTools"
check "A6 Homebrew's installer ran while sudo remembered the password" file_has "$FL" "brew-installer: sudo remembered"
check "A6 Homebrew is installed" exists "$SYS/opt/homebrew/bin/brew"
check "A6 Touch ID and hosts are done too" bash -c 'grep -q pam_tid "$1/etc/pam.d/sudo_local" && grep -q build.internal "$1/etc/hosts"' _ "$SYS"
check "A6 an ordinary step and its checks never see a remembered password" bash -c 'grep -q forgotten "$1" && ! grep -q remembered "$1"' _ "$SB/markers/sudo"
check "A6 not even one remembered from before the run" test "$(grep -c forgotten "$SB/markers/sudo")" -ge 2
check "A6 steps are told the admin steps already ran" file_has "$SB/markers/admin_batch" "1"
check "A6 the admin steps are then reported as already set" test "$(printf '%s\n' "$OUT" | grep -c 'Already set')" = 4
rm -f "$SB/markers/ran"
run "" provision -m "$D/prov.json" --ui cli --skip-verify
check "A6 a second provision asks for nothing" test "$(asked)" = 1

# --- A7: dry run, --no-admin, a refused password, no terminal ----------------
sandbox a7; mkdir -p "$D/manifest" "$SB/markers" "$SB/sudo"
printf '10.0.0.5 build.internal\n' > "$D/manifest/hosts.txt"
admin_manifest "$D/prov.json"
: > "$SB/sudo/cached"
before="$(snap "$SYS")"
XENV=(MARKER_DIR="$SB/markers")
run "" provision -m "$D/prov.json" --ui cli --skip-verify --dry-run
check "A7 a dry run lists the admin steps" out_has "4 step(s) need your password"
check "A7 and asks for nothing" test "$(asked)" = 0
check "A7 it still makes sudo forget a remembered password" absent "$SB/sudo/cached"
check "A7 so its checks run without it" bash -c '! grep -q remembered "$1"' _ "$SB/markers/sudo"
check "A7 and nothing is changed" test "$before" = "$(snap "$SYS")"
run "" provision -m "$D/prov.json" --ui cli --skip-verify --no-admin
check "A7 --no-admin stops at a required step that needs it (exit 1)" rc_is 1
check "A7 and says it was skipped" out_has "was skipped (--no-admin)"
check "A7 --no-admin asks for nothing" test "$(asked)" = 0
printf '%s\n' '{"name":"t","config":{},"steps":[{"id":"tid","title":"Touch ID","run":"steps//touchid-sudo.sh","validation":"","required":false}]}' > "$D/odd.json"
run "" provision -m "$D/odd.json" --ui cli --skip-verify --no-admin
check "A7 --no-admin holds however a step's path is written" test "$(asked)" = 0
check "A7 so Touch ID is not turned on" absent "$SYS/etc/pam.d/sudo_local"
printf '%s\n' '{"name":"t","config":{},"steps":[{"id":"custom","title":"Custom","run":"tests/fixtures/steps/admin_hosts.sh","validation":"","required":false}]}' > "$D/custom.json"
run "" provision -m "$D/custom.json" --ui cli --skip-verify
check "A7 a step never asks for the password in the middle of a run" test "$(asked)" = 0
check "A7 it says how to do it instead" out_has "To try again: migrate admin hosts"
check "A7 and /etc/hosts is not changed" test "$before" = "$(snap "$SYS")"
printf '%s\n' '{"name":"t","config":{},"steps":[{"id":"touchid-sudo","title":"Touch ID","run":"steps/touchid-sudo.sh","validation":"true","required":false}]}' > "$D/valid.json"
run "" provision -m "$D/valid.json" --ui cli --skip-verify
check "A7 a step whose validation already passes asks for no password" test "$(asked)" = 0
check "A7 and its admin step is not done" test "$before" = "$(snap "$SYS")"
check "A7 it is reported as already set" out_has "Already set"
XENV=(MARKER_DIR="$SB/markers" FAKE_SUDO_DENY=1)
run "" provision -m "$D/prov.json" --ui cli --skip-verify
check "A7 a refused password stops provision (exit 1)" rc_is 1
check "A7 before any other step runs" absent "$SB/markers/ran"
check "A7 and says so" out_has "No other step was run"
check "A7 nothing is changed" test "$before" = "$(snap "$SYS")"
XENV=(MARKER_DIR="$SB/markers" MIGRATE_TEST_NO_TTY=1)
run "" admin hosts
check "A7 with no terminal to ask in, it says so (exit 1)" rc_is 1
check "A7 the reason is given" out_has "there is no terminal to ask for it"

# --- A8: a required admin step that cannot be done stops before the password ----
sandbox a8; mkdir -p "$D/manifest" "$SB/markers"
admin_manifest "$D/prov.json" port
XENV=(MARKER_DIR="$SB/markers")
run "" provision -m "$D/prov.json" --ui cli --skip-verify --dry-run
check "A8 a dry run warns that a real run would stop (exit 3)" rc_is 3
check "A8 and why" out_has "there is no MacPorts installer URL"
run "" provision -m "$D/prov.json" --ui cli --skip-verify
check "A8 a real run stops before anything (exit 1)" rc_is 1
check "A8 and says nothing was changed" out_has "Nothing was changed"
check "A8 no password was asked" test "$(asked)" = 0
check "A8 no step ran" absent "$SB/markers/ran"
run "" bootstrap -m "$D/prov.json" --ui cli --skip-verify --dry-run
check "A8 bootstrap adds the Command Line Tools to the admin steps" out_has "Command Line Tools"

# --- A9: installer packages run as root only when Apple confirms the signer ----
sandbox a9; mkdir -p "$D/manifest"
printf 'git +doc\nripgrep\n' > "$D/manifest/portfile.txt"
XENV=(FAKE_PKG_TEAM=ABCDE12345)
run "" admin --macports-pkg "$MPKG" macports
check "A9 a MacPorts package signed by someone else is refused (exit 1)" rc_is 1
check "A9 and says why" out_has "refused the MacPorts installer"
check "A9 the installer never ran" bash -c '! grep -q "^root-installer" "$1"' _ "$FL"
check "A9 and no password was asked: the check comes first" test "$(asked)" = 0
XENV=(FAKE_SPCTL_REJECT=1)
run "" admin --macports-pkg "$MPKG" macports
check "A9 a package Gatekeeper rejects is refused too" out_has "refused the MacPorts installer"
check "A9 still nothing is installed" absent "$SYS/opt/local/bin/port"
run "" admin --macports-pkg "$MPKG" macports ports
check "A9 ports that need the refused MacPorts are skipped (exit 1)" rc_is 1
check "A9 and say so" out_has "MacPorts is not installed, so no port was installed"
check "A9 still without asking for a password" test "$(asked)" = 0
XENV=()
run "" admin --macports-pkg "$MPKG" macports ports
check "A9 a properly signed package installs (exit 0)" rc_is 0
check "A9 MacPorts is there" exists "$SYS/opt/local/bin/port"
check "A9 each listed port is installed on its own" bash -c 'grep -qx "port -N install git +doc" "$1" && grep -qx "port -N install ripgrep" "$1"' _ "$FL"
check "A9 MacPorts and the ports share one password" test "$(asked)" = 1
PDB="$SYS/opt/local/var/installed.txt"
awk '$1 == "git" { $3 = "inactive" } { print }' "$PDB" > "$PDB.t" && mv "$PDB.t" "$PDB"
run "" admin --plan ports
check "A9 a port that is installed but not active still needs installing" out_has "install 1 port(s) with MacPorts: git"
printf 'git - active\nripgrep - active\n' > "$PDB"
run "" admin --plan ports
check "A9 so does one active without the variant the list asks for" out_has "install 1 port(s) with MacPorts: git"
run "" admin ports
check "A9 installing it again fixes that (exit 0)" rc_is 0
check "A9 with the variant, active" file_has "$PDB" "git +doc active"
XENV=(FAKE_SPCTL_REJECT=1)
run "" admin swiftdialog
check "A9 swiftDialog is checked the same way" out_has "refused the swiftDialog installer"
XENV=()
run "" admin swiftdialog
check "A9 and installs when it passes" exists "$SYS/usr/local/bin/dialog"

# --- A10: the fake sudo and the test root cannot reach the real system --------
sandbox a10; mkdir -p "$SB/sudo"; : > "$SB/sudo/cached"
FAKE_SUDO_STATE="$SB/sudo" FAKE_SUDO_JAIL="$SB" FAKE_LOG="$FL" "$FAKEBIN/sudo" -n -- /bin/rm -f /etc/hosts; rc=$?
check "A10 the fake sudo refuses a path outside the sandbox" test "$rc" = 97
env -u FAKE_SUDO_STATE "$FAKEBIN/sudo" -n -- /bin/true; rc=$?
check "A10 and refuses everything when not set up" test "$rc" = 97
out="$(env -i PATH=/usr/bin:/bin HOME="$H" MIGRATE_TEST_SYSTEM_ROOT="$SYS" MIGRATE_TEST_SUDO=/usr/bin/sudo "$BASH" "$REPO/lib/admin.sh" --list 2>&1)"; rc=$?
check "A10 admin.sh will not use the real sudo with a test root (exit 2)" test "$rc" = 2

# --- A11: capture takes the old Mac's own /etc/hosts entries; doctor checks them -
sandbox a11; seed_home; XENV=(CAPTURE_SECRETS=0)
printf '10.9.8.7 nas.home  # my nas\n127.0.0.1 localhost devbox\nfe80::1%%lo0 localhost\n' >> "$SYS/etc/hosts"
run "" capture
check "A11 capture keeps the entries this Mac added" file_has "$D/manifest/hosts.txt" "10.9.8.7 nas.home"
check "A11 including a name added to a default address" file_has "$D/manifest/hosts.txt" "127.0.0.1 devbox"
check "A11 but not the macOS defaults" bash -c '! grep -qE "localhost|broadcasthost" "$1"' _ "$D/manifest/hosts.txt"
check "A11 and says how many" out_has "2 /etc/hosts entries of its own captured"
newhome_for_restore; printf '%b' "$HOSTS_DEFAULT" > "$SYS/etc/hosts"
run "" doctor
check "A11 doctor warns about missing entries" out_has "/etc/hosts is missing entries from the old Mac"
check "A11 and says how to add them" out_has "migrate admin hosts"
run "" admin hosts
run "" doctor
check "A11 once added, doctor passes them" out_has "/etc/hosts: all 2 entries from the old Mac are there"

# --- A12: undoing several runs never touches a file a newer run could not put back
sandbox a12; mkdir -p "$D/manifest"
printf '10.0.0.5 one.internal\n' > "$D/manifest/hosts.txt"
run "" admin hosts
printf '10.0.0.6 two.internal\n' >> "$D/manifest/hosts.txt"
run "" admin hosts
n=0; for d in "$S"/admin/admin-*; do [ -d "$d" ] && n=$((n+1)); done
check "A12 (two admin runs changed /etc/hosts)" test "$n" = 2
echo '10.1.1.1 mine.internal' >> "$SYS/etc/hosts"
: > "$S/admin/$(ls "$S/admin" | sort | tail -n 1)/undo-overwritten"
run "" undo --yes --force --all
check "A12 undo reports the failure (exit 1)" rc_is 1
check "A12 it could not save your version first" out_has "could not save the current /etc/hosts first"
check "A12 so the older run leaves the file alone too" out_has "/etc/hosts is not as expected"
check "A12 your edit is still there" file_has "$SYS/etc/hosts" "mine.internal"
sandbox a12b; mkdir -p "$D/manifest" "$S/restores/restore-20000101-000000"
: > "$S/restores/restore-20000101-000000/journal.tsv"
printf '10.0.0.5 one.internal\n' > "$D/manifest/hosts.txt"
run "" admin hosts
run "" undo --dry-run
check "A12 plain undo picks the newest run, an admin run after an older restore" out_has "Would remove 0 file(s) and restore 1"

# --- A13: a change undo could not know about does not stay ----------------------
sandbox a13; mkdir -p "$D/manifest"
printf '10.0.0.5 one.internal\n' > "$D/manifest/hosts.txt"
before="$(snap "$SYS")"
XENV=(FAKE_SUDO_LOCK_RUN="$S/admin")
run "" admin hosts
chmod -R u+w "$S/admin"
check "A13 when the undo journal cannot be written, the step fails (exit 1)" rc_is 1
check "A13 and says so" out_has "could not record the change to /etc/hosts for undo"
check "A13 /etc/hosts is put back as it was" test "$before" = "$(snap "$SYS")"

# --- A14: a warning in the admin batch reaches provision's result ----------------
sandbox a14; mkdir -p "$D/manifest"
printf '%s\n' "{\"name\":\"t\",\"config\":{\"packageManager\":\"port\",\"macportsPkgUrl\":\"$MPKG\"},\"steps\":[
 {\"id\":\"package-manager\",\"title\":\"PM\",\"run\":\"steps/package-manager.sh\",\"validation\":\"/bin/bash \\\"\$MIGRATE_ROOT/steps/package-manager.sh\\\" --check\",\"required\":true}]}" > "$D/prov.json"
XENV=(FAKE_PORT_SELFUPDATE_FAILS=1)
run "" provision -m "$D/prov.json" --ui cli --skip-verify
check "A14 MacPorts is installed" exists "$SYS/opt/local/bin/port"
check "A14 its selfupdate warning ends the run with exit 3" rc_is 3
check "A14 and the summary lists it" out_has "to review: admin"

# --- A15: a run whose only change failed does not stand in the way of undo -------
sandbox a15; mkdir -p "$D/manifest"
printf '10.0.0.5 one.internal\n' > "$D/manifest/hosts.txt"
run "" admin touchid-sudo
chmod u-w "$SYS/etc"
run "" admin hosts
chmod u+w "$SYS/etc"
check "A15 a hosts change that cannot be written fails (exit 1)" rc_is 1
check "A15 and says so" out_has "could not write /etc/hosts"
n=0; for d in "$S"/admin/admin-*; do [ -d "$d" ] && n=$((n+1)); done
check "A15 the failed run leaves no run folder behind" test "$n" = 1
run "" undo --dry-run
check "A15 plain undo still picks the Touch ID run" out_has "REMOVE   /etc/pam.d/sudo_local"
mkdir -p "$S/admin/admin-29991231-235959/backup"
run "" undo --list
check "A15 a leftover run with no journal is listed as nothing to undo" out_has "nothing to undo (no change was recorded)"
run "" undo --dry-run
check "A15 and plain undo passes over it" out_has "REMOVE   /etc/pam.d/sudo_local"
check "A15 without failing (exit 0)" rc_is 0

# --- A16: a chmod since an admin step set a file is an edit undo keeps ----------
perm_of() { case "$(uname)" in Darwin|*BSD) stat -f %Lp "$1" ;; *) stat -c %a "$1" ;; esac; }
sandbox a16
run "" admin touchid-sudo
check "A16 (sudo_local is made read-only)" test "$(perm_of "$SYS/etc/pam.d/sudo_local")" = 444
chmod 600 "$SYS/etc/pam.d/sudo_local"
run "" undo --dry-run
check "A16 a file whose permissions changed since is kept" out_has "KEEP     /etc/pam.d/sudo_local"
run "" undo --yes
check "A16 undo leaves it alone (exit 3)" rc_is 3
check "A16 with your permissions" test "$(perm_of "$SYS/etc/pam.d/sudo_local")" = 600
run "" undo --yes --force "$(ls "$S/admin")"
check "A16 --force removes it (exit 0)" rc_is 0
check "A16 and it is gone" absent "$SYS/etc/pam.d/sudo_local"
check "A16 after saving your version" exists "$S/admin/$(ls "$S/admin")/undo-overwritten/etc/pam.d/sudo_local"
sandbox a16b; mkdir -p "$D/manifest"
cp "$SYS/etc/hosts" "$SB/hosts.orig"
check "A16 (/etc/hosts starts at 644)" test "$(perm_of "$SYS/etc/hosts")" = 644
printf '10.0.0.5 one.internal\n' > "$D/manifest/hosts.txt"
run "" admin hosts
chmod 600 "$SYS/etc/hosts"
printf '10.0.0.6 two.internal\n' >> "$D/manifest/hosts.txt"
run "" admin hosts
run "" undo --yes --all
check "A16 undoing two runs, a chmod between them is kept (exit 3)" rc_is 3
check "A16 the newer run puts back the file with your permissions" test "$(perm_of "$SYS/etc/hosts")" = 600
check "A16 and the older run leaves it alone" file_has "$SYS/etc/hosts" "one.internal"
run "" undo --yes --force "$(ls "$S/admin" | sort | head -n 1)"
check "A16 --force puts the original back" cmp -s "$SB/hosts.orig" "$SYS/etc/hosts"
check "A16 with its permissions" test "$(perm_of "$SYS/etc/hosts")" = 644

printf '\n== finish (the steps only you can do) ==\n'

# fake_app FOLDER NAME BUNDLE_ID: an app whose Info.plist names its bundle id.
fake_app() {
  mkdir -p "$1/$2.app/Contents"
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0">\n<dict>\n\t<key>CFBundleName</key>\n\t<string>%s</string>\n\t<key>CFBundleIdentifier</key>\n\t<string>%s</string>\n</dict>\n</plist>\n' "$2" "$3" > "$1/$2.app/Contents/Info.plist"
}
# tcc DB ROW...: a fake permission database; the fake sqlite3 prints its rows.
tcc() {
  local db="$1" r; shift
  mkdir -p "$(dirname "$db")"; : > "$db"; : > "$db.rows"
  for r in "$@"; do printf '%b\n' "$r" >> "$db.rows"; done
}
TCCDB='Library/Application Support/com.apple.TCC/TCC.db'
opens() { grep -c '^open ' "$FL"; }

# The old Mac: four apps and programs with permissions, three command-line sign-ins.
sandbox f1; seed_home
fake_app "$SYS/Applications" Rectangle com.knollsoft.Rectangle
fake_app "$SYS/System/Applications/Utilities" Terminal com.apple.Terminal
fake_app "$SYS/Applications/Setapp" CleanShot com.getcleanshot.app-setapp
mkdir -p "$H/bin"; printf '#!/bin/sh\n' > "$H/bin/tool"; chmod 755 "$H/bin/tool"
tcc "$H/$TCCDB" 'kTCCServiceScreenCapture\t0\tcom.getcleanshot.app-setapp' "kTCCServiceSystemPolicyAllFiles\t1\t$H/bin/tool" \
  'kTCCServiceAccessibility\t0\tcom.apple.sharingd' 'kTCCServiceCamera\t0\tcom.knollsoft.Rectangle'
tcc "$SYS/$TCCDB" 'kTCCServiceSystemPolicyAllFiles\t0\tcom.apple.Terminal' 'kTCCServiceAccessibility\t0\tcom.knollsoft.Rectangle' \
  'kTCCServiceSystemPolicyAllFiles\t1\t/usr/sbin/cron' 'kTCCServiceAccessibility\t0\tcom.knollsoft.Rectangle'
: > "$SYS/$TCCDB.old"
mkdir -p "$H/.config/gh" "$H/.aws" "$H/.docker"
printf 'github.com:\n    users:\n        octocat:\n            oauth_token: %s\n    git_protocol: https\n    oauth_token: %s\n    user: octocat\nghe.example.com:\n    user: mona\n' \
  "$FAKE_TOKEN" "$FAKE_TOKEN" > "$H/.config/gh/hosts.yml"
printf '[default]\nregion = us-east-1\n\n[profile dev]\nsso_session = corp\nsso_account_id = 111122223333\n\n[sso-session corp]\nsso_start_url = https://corp.awsapps.com/start\nsso_region = us-east-1\n\n[profile legacy]\nsso_start_url = https://legacy.awsapps.com/start#/\nsso_region = eu-west-1\n' > "$H/.aws/config"
printf '{\n  "auths": {\n    "https://index.docker.io/v1/": {},\n    "ghcr.io": {}\n  },\n  "credsStore": "desktop",\n  "currentContext": "desktop-linux"\n}\n' > "$H/.docker/config.json"
XENV=(CAPTURE_SECRETS=0 FAKE_BREW_DUMP_MAS=1)
run "" capture
FLIST="$D/manifest/finish-list.tsv"
check "F1 capture finishes" test "$RC" -ne 1
check "F1 the finish list is written" test -f "$FLIST"
check "F1 and sealed in SHA256SUMS" grep -qF 'manifest/finish-list.tsv' "$D/SHA256SUMS"
check "F1 Full Disk Access for Terminal is listed" file_has "$FLIST" "$(printf 'perm\tkTCCServiceSystemPolicyAllFiles\t0\tcom.apple.Terminal\tTerminal')"
check "F1 (read from a database older than macOS 11 too)" grep -q 'allowed = 1' "$FL"
check "F1 an app one folder down in /Applications is found" file_has "$FLIST" "$(printf 'perm\tkTCCServiceScreenCapture\t0\tcom.getcleanshot.app-setapp\tCleanShot')"
check "F1 a program in the home folder is kept relative to it" file_has "$FLIST" "$(printf 'perm\tkTCCServiceSystemPolicyAllFiles\t1\t~/bin/tool\ttool')"
check "F1 a permission found twice is listed once" test "$(grep -c 'com.knollsoft.Rectangle' "$FLIST")" = 1
check "F1 a macOS helper without an app is left out" bash -c '! grep -q sharingd "$1"' _ "$FLIST"
check "F1 a macOS program is left out" bash -c '! grep -q /usr/sbin/cron "$1"' _ "$FLIST"
check "F1 permissions finish does not handle are left out" bash -c '! grep -q kTCCServiceCamera "$1"' _ "$FLIST"
check "F1 the permission databases are only opened read-only" bash -c '! grep "^sqlite3 " "$1" | grep -qv -- -readonly' _ "$FL"
check "F1 each GitHub CLI host is listed with its user" file_has "$FLIST" "$(printf 'signin\tgh\tgithub.com\toctocat')"
check "F1 (every host)" file_has "$FLIST" "$(printf 'signin\tgh\tghe.example.com\tmona')"
check "F1 no token ever reaches the list" bash -c '! grep -qF "$2" "$1"' _ "$FLIST" "$FAKE_TOKEN"
check "F1 the AWS SSO session is listed" file_has "$FLIST" "$(printf 'signin\taws\tsso-session:corp\thttps://corp.awsapps.com/start')"
check "F1 a profile with its own SSO start URL is listed" file_has "$FLIST" "$(printf 'signin\taws\tprofile:legacy\thttps://legacy.awsapps.com/start#/')"
check "F1 a profile that uses the session is not listed again" bash -c '! grep -q "profile:dev" "$1"' _ "$FLIST"
check "F1 Docker logins kept in the Keychain are listed" file_has "$FLIST" "$(printf 'signin\tdocker\tghcr.io')"
check "F1 (Docker Hub too)" file_has "$FLIST" "$(printf 'signin\tdocker\thttps://index.docker.io/v1/')"
check "F1 capture says what finish will cover" out_has "4 app permission(s) to turn on again"
check "F1 (and the sign-ins)" out_has "6 sign-in(s)"

# Without Full Disk Access the old Mac's permission list cannot be read: noted, not a warning.
sandbox f2; seed_home
tcc "$H/$TCCDB" 'kTCCServiceAccessibility\t0\tcom.knollsoft.Rectangle'
mkdir -p "$H/.docker"; printf '{"auths": {"ghcr.io": {"auth": "Zm9vOmJhcg=="}}}\n' > "$H/.docker/config.json"
XENV=(CAPTURE_SECRETS=0 FAKE_TCC_DENY=1)
run "" capture
check "F2 an unreadable permission list is noted in the finish list" file_has "$D/manifest/finish-list.tsv" "$(printf 'note\tpermissions-unread')"
check "F2 and explained" out_has "the list could not be read (that needs Full Disk Access for this terminal)"
check "F2 it is not a warning" bash -c '! printf "%s\n" "$1" | grep -q "^WARN: .*finish list"' _ "$OUT"
check "F2 Docker logins kept in config.json move with it, so they are not listed" bash -c '! grep -q docker "$1"' _ "$D/manifest/finish-list.tsv"

# The new Mac: Terminal is allowed already, Rectangle is installed but not allowed,
# CleanShot is not installed yet, and the program is in the new home folder.
sandbox f3; seed_home
cp -R "$T/f1/sys/." "$SYS/"; rm -rf "$D"; cp -R "$T/f1/data" "$D"
newhome_for_restore
rm -rf "$SYS/Applications/Setapp"; rm -f "$SYS/$TCCDB.old"
tcc "$SYS/$TCCDB" 'kTCCServiceSystemPolicyAllFiles\t0\tcom.apple.Terminal'
tcc "$H/$TCCDB"
mkdir -p "$H/bin"; printf '#!/bin/sh\n' > "$H/bin/tool"
XENV=(FAKE_GH_STATE="$SB/gh")
before_s="$(snap "$S")"; n_open="$(opens)"
run "" finish --list
check "F3 --list exits 3 while items are open" rc_is 3
check "F3 a permission that is on is confirmed" out_has "[ ok ] Full Disk Access for Terminal"
check "F3 one that is not on yet is to do" out_has "[todo] Accessibility for Rectangle"
check "F3 an app that is not installed yet waits for it" out_has "[wait] Screen Recording for CleanShot"
check "F3 (and says how to get it)" out_has "CleanShot is not installed on this Mac yet"
check "F3 a program in the old home folder is found in the new one" out_has "[todo] Full Disk Access for tool"
check "F3 iCloud is always on the list" out_has "[todo] iCloud: sign in with your Apple Account"
check "F3 the App Store is listed for the Brewfile's App Store app" out_has "App Store: sign in (1 app(s) in your Brewfile come from it)"
check "F3 a GitHub CLI host that is not signed in is to do" out_has "[todo] GitHub CLI: sign in to github.com as octocat"
check "F3 AWS and Docker are listed" bash -c 'printf "%s" "$1" | grep -qF "AWS: sign in to SSO session corp" && printf "%s" "$1" | grep -qF "Docker: sign in to Docker Hub"' _ "$OUT"
check "F3 --list changes nothing" test "$before_s" = "$(snap "$S")"
check "F3 --list opens and runs nothing" bash -c '[ "$(grep -c "^open " "$1")" = "$2" ] && ! grep -q "auth login" "$1"' _ "$FL" "$n_open"

# Enter opens the page, Enter again checks it: still off, so it is not ticked.
run "\n\nq\n" finish
check "F4 the first open item comes first, numbered" out_has "1 of 10: Full Disk Access for tool"
check "F4 the command is shown before it runs" out_has "Command: open 'x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles'"
check "F4 it opens the Full Disk Access page" grep -qF "open x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles" "$FL"
check "F4 it checks, and says it is not on yet" out_has "Not done yet: finish checked"
check "F4 q stops, and says how to go on" out_has "Stopped. Run migrate finish again"
check "F4 items are still open (exit 3)" rc_is 3
check "F4 the report is saved" test -f "$S/finish-report.txt"
check "F4 it names the old Mac" file_has "$S/finish-report.txt" "Old Mac:"
check "F4 it lists what moved" file_has "$S/finish-report.txt" "files stored:"
check "F4 and what still needs you" file_has "$S/finish-report.txt" "Full Disk Access for tool: run migrate finish"
check "F4 the report is private" mode_is "$S/finish-report.txt" -rw-------

# Once it is on, finish sees it. s skips; a sign-in command runs, then is checked.
printf 'kTCCServiceSystemPolicyAllFiles\t1\t%s/bin/tool\n' "$H" >> "$SYS/$TCCDB.rows"
run "s\ns\ns\n\nq\n" finish
check "F5 a permission turned on since is not asked again" out_lacks "Full Disk Access for tool ----"
check "F5 the sign-in runs gh's own login" grep -qF "gh auth login --hostname github.com" "$FL"
check "F5 then checks it worked" out_has "[ ok ] GitHub CLI: sign in to github.com as octocat"
check "F5 the token gh prints is never shown" out_lacks "gho_faketoken"
check "F5 a skip is remembered" file_has "$S/finish.tsv" "$(printf 'perm:kTCCServiceAccessibility:com.knollsoft.Rectangle\tskipped')"
run "" finish --list
check "F5 --list shows what was skipped" out_has "[skip] Accessibility for Rectangle"
check "F5 and what is done" out_has "[ ok ] GitHub CLI: sign in to github.com as octocat"
check "F5 (checked on this Mac)" out_has "[ ok ] Full Disk Access for tool"

XENV=(FAKE_GH_STATE="$SB/gh" FAKE_GH_LOGIN_FAIL=1)
run "\nq\n" finish
check "F6 a sign-in that fails says so" out_has "That did not work (exit 1)"
check "F6 and is not ticked" bash -c '! grep -qF "$2" "$1"' _ "$S/finish.tsv" "$(printf 'gh:ghe.example.com\tdone')"

XENV=(FAKE_GH_STATE="$SB/gh")
run "s\n\n\n\n\n" finish
check "F7 the AWS session signs in by its name" grep -qxF "aws sso login --sso-session corp" "$FL"
check "F7 an SSO profile by its profile" grep -qxF "aws sso login --profile legacy" "$FL"
check "F7 Docker Hub with a plain docker login" grep -qxF "docker login" "$FL"
check "F7 another registry by its name" grep -qxF "docker login ghcr.io" "$FL"
check "F7 what waits for an app is shown, not asked" out_has "[wait] Screen Recording for CleanShot"
check "F7 it still counts as open (exit 3)" rc_is 3

# The app arrives and is allowed: every item is done or skipped.
fake_app "$SYS/Applications" CleanShot com.getcleanshot.app-setapp
printf 'kTCCServiceScreenCapture\t0\tcom.getcleanshot.app-setapp\n' >> "$H/$TCCDB.rows"
run "" finish --list
check "F8 when everything is done or skipped, --list exits 0" rc_is 0
check "F8 and counts it" out_has "8 of 12 done, 4 skipped, 0 still to do."
run "" finish
check "F8 finish says so" out_has "Everything on the list is done."
check "F8 exit 0" rc_is 0
check "F8 the report lists what was skipped" file_has "$S/finish-report.txt" "  - Accessibility for Rectangle"
check "F8 and its result" file_has "$S/finish-report.txt" "Result: 8 of 12 item(s) done, 4 skipped, 0 still to do."

# doctor shows the same items, and only reads.
before_s="$(snap "$S")"
run "" doctor
check "F9 doctor confirms a finished item" out_has "[ ok ] Screen Recording for CleanShot"
check "F9 doctor counts the skipped ones" out_has "4 item(s) you marked as not needed"
check "F9 doctor changes no state" test "$before_s" = "$(snap "$S")"
run "" finish --reset
check "F9 --reset forgets the marks" absent "$S/finish.tsv"
run "" doctor
check "F9 an item finish can check and that is not done is a warning in doctor" out_has "[warn] Accessibility for Rectangle: not done yet. Run: migrate finish"
check "F9 one it cannot check is a note" out_has "iCloud: sign in with your Apple Account: finish cannot check this one"
XENV=(FAKE_GH_STATE="$SB/gh" MIGRATE_NO_FINISH=1)
run "" doctor
check "F9 finish's own doctor run leaves that section out" out_lacks "Only you can do these"

# Without Full Disk Access here, Enter is your word; once finish can check, the check wins.
XENV=(FAKE_GH_STATE="$SB/gh" FAKE_TCC_DENY=1)
run "s\ns\n\n\nq\n" finish
check "F10 finish says it cannot read the permissions yet" out_has "finish cannot read this Mac's permission list yet"
check "F10 and takes your word" out_has "[ ok ] Accessibility for Rectangle (marked as done: finish cannot check this one itself)"
XENV=(FAKE_GH_STATE="$SB/gh")
run "" finish --list
check "F10 once it can check, what it finds wins" out_has "[todo] Accessibility for Rectangle"

# A list changed after the capture is refused: nothing in it is opened or run.
FLIST="$D/manifest/finish-list.tsv"
cp "$FLIST" "$SB/finish-list.orig"
printf 'signin\tdocker\tevil.example\n' >> "$FLIST"
n_open="$(opens)"
run "\n\n\n" finish
check "F11 a list changed after the capture is refused (exit 1)" rc_is 1
check "F11 and says why" out_has "manifest/finish-list.tsv changed after the capture"
check "F11 nothing was opened or run" bash -c '[ "$(grep -c "^open " "$1")" = "$2" ] && ! grep -q evil "$1"' _ "$FL" "$n_open"
run "" doctor
check "F11 doctor reports it as a failure" out_has "[FAIL] manifest/finish-list.tsv changed after the capture"
# A sealed line that is not in the expected form is left out, never run.
printf 'signin\tdocker\t--password=hunter2\n' >> "$SB/finish-list.orig"; cp "$SB/finish-list.orig" "$FLIST"; reseal
run "" finish --list
check "F11 a line in the wrong form is left out, with a warning" out_has "left out 1 line(s) of the finish list"
check "F11 (it is not listed)" out_lacks "hunter2"

# The other ways in.
run "" restore --yes --skip-verify --only dotfiles
check "F12 restore points to finish" out_has "Next: migrate finish"
XENV=(MIGRATION_DATA="$SB/nodata")
run "" finish
check "F12 no data folder is an error that names --data" bash -c '[ "$1" = 1 ] && printf "%s" "$2" | grep -qF "migrate --data PATH finish"' _ "$RC" "$OUT"
check "F12 finish does not create the data folder" absent "$SB/nodata"
XENV=()
run "" finish --bogus
check "F12 an unknown flag is a usage error (exit 2)" rc_is 2

# A saved GitHub sign-in is not proof that it works: finish asks GitHub. Here
# github.com's token works and GitHub rejects ghe.example.com's.
mkdir -p "$SB/gh" "$SB/bin"; printf 'revoked\n' > "$SB/gh/ghe.example.com"
XENV=(FAKE_GH_STATE="$SB/gh")
run "" finish --list
check "F13 a sign-in GitHub accepts is done" out_has "[ ok ] GitHub CLI: sign in to github.com as octocat"
check "F13 one it rejects is to do, though gh has a token for it" out_has "[todo] GitHub CLI: sign in to ghe.example.com as mona"
check "F13 (and says why)" out_has "gh has a saved sign-in, but GitHub did not accept it (or could not be reached)"
check "F13 it asks each host for its user" grep -qxF "gh api --hostname ghe.example.com user --silent" "$FL"
n_api="$(grep -c '^gh api' "$FL")"
run "" finish --list --offline
check "F13 --offline does not ask GitHub" test "$(grep -c '^gh api' "$FL")" = "$n_api"
check "F13 and does not say a saved sign-in works" out_has "gh has a saved sign-in, not checked with GitHub. To check it: migrate finish"
check "F13 (none is ticked)" out_lacks "[ ok ] GitHub CLI"
run "" doctor
check "F13 doctor stays offline" test "$(grep -c '^gh api' "$FL")" = "$n_api"
check "F13 (and says how to check)" out_has "gh has a saved sign-in, not checked with GitHub. To check it: migrate doctor --online"
printf '#!/bin/sh\necho "Hi octocat! You have successfully authenticated, but GitHub does not provide shell access."\n' > "$SB/bin/ssh"; chmod 755 "$SB/bin/ssh"
XENV=(FAKE_GH_STATE="$SB/gh" PATH="$SB/bin:$FAKEBIN:$T/bin:/usr/bin:/bin:/usr/sbin:/sbin")
run "" doctor --online
check "F13 doctor --online asks GitHub" test "$(grep -c '^gh api' "$FL")" -gt "$n_api"
check "F13 and warns about the sign-in it rejects" out_has "[warn] GitHub CLI: sign in to ghe.example.com as mona: not done yet (gh has a saved sign-in, but GitHub did not accept it (or could not be reached)). Run: migrate finish"
XENV=()

# Capture reads each app's Info.plist once, however many permissions point at apps.
sandbox f14; seed_home; mkdir -p "$SB/bin"
for n in 1 2 3 4 5; do
  mkdir -p "$SYS/Applications/Bin$n.app/Contents"
  printf 'bplist00 com.example.bin%s\n' "$n" > "$SYS/Applications/Bin$n.app/Contents/Info.plist"
done
rows=""; for n in 1 2 3 4 5; do rows="$rows kTCCServiceAccessibility\\t0\\tcom.example.bin$n"; done
# shellcheck disable=SC2086  # one row per word
tcc "$H/$TCCDB" $rows
printf '%s\n' '#!/bin/sh' 'echo "plutil $*" >> "$FAKE_LOG"' \
  'case "$1 $2" in "-extract CFBundleIdentifier") for f; do :; done; sed -n "s/^bplist00 //p" "$f"; exit 0 ;; esac' \
  'if [ -x /usr/bin/plutil ]; then exec /usr/bin/plutil "$@"; fi' 'exit 1' > "$SB/bin/plutil"
chmod 755 "$SB/bin/plutil"
XENV=(CAPTURE_SECRETS=0 PATH="$SB/bin:$FAKEBIN:$T/bin:/usr/bin:/bin:/usr/sbin:/sbin")
run "" capture
check "F14 an app with a binary Info.plist is found" file_has "$D/manifest/finish-list.tsv" "$(printf 'perm\tkTCCServiceAccessibility\t0\tcom.example.bin5\tBin5')"
check "F14 each app's Info.plist is read once" test "$(grep -c '^plutil -extract CFBundleIdentifier' "$FL")" = 5
XENV=()

printf '\n== manifests ==\n'
check "M1 the secrets check reads the receipt from the state folder" grep -qF '.migration-machine-state}/receipts/secrets' "$REPO/steps/secrets.sh"
for m in example-homebrew example-macports; do
  check "M1 $m validates secrets against the bundle it restored" grep -qF 'steps/secrets.sh\" --check' "$REPO/manifests/$m.json"
  check "M1 $m does not validate secrets by ~/.ssh/id_*" bash -c '! grep -qF ".ssh/id_" "$1"' _ "$REPO/manifests/$m.json"
  check "M1 $m lists the toolchains step" grep -qF '"steps/toolchains.sh"' "$REPO/manifests/$m.json"
  check "M1 $m lists the repos step, validated by its receipt" grep -qF 'steps/repos.sh\" --check' "$REPO/manifests/$m.json"
  check "M1 $m checks Touch ID through the admin steps" grep -qF 'steps/touchid-sudo.sh\" --check' "$REPO/manifests/$m.json"
  check "M1 $m lists the hosts step" grep -qF 'steps/hosts.sh\" --check' "$REPO/manifests/$m.json"
done
check "M1 the repos check reads the receipt from the state folder" grep -qF '.migration-machine-state}/receipts/repos' "$REPO/steps/repos.sh"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
