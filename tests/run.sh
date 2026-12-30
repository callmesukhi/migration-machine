#!/usr/bin/env bash
#
# tests/run.sh - engine behavior tests for migration-machine.
#
# Validates the orchestrator's control flow with fake step scripts. No real
# macOS commands are exercised, so this runs anywhere (Linux CI or macOS).
# Exits non-zero if any assertion fails.
#
set -u

SOURCE="${BASH_SOURCE[0]}"
TESTS_DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"
REPO="$(cd -P "$TESTS_DIR/.." && pwd)"
FIX="tests/fixtures"

pass=0
fail=0
ok() { printf 'PASS  %s\n' "$1"; pass=$((pass + 1)); }
no() { printf 'FAIL  %s\n' "$1"; fail=$((fail + 1)); }

newtmp() {
  DATA="$(mktemp -d)"
  MARKER_DIR="$(mktemp -d)"
  export MARKER_DIR
}

# provision always runs lib/admin.sh (at least `sudo -k`). Point it at a fake system
# folder and the fake sudo, so no test reaches the real one.
FAKESYS="$(mktemp -d)"
run_provision() {
  MIGRATE_UI=cli MIGRATE_TEST_SYSTEM_ROOT="$FAKESYS" MIGRATE_TEST_SUDO="$REPO/$FIX/fakebin/sudo" \
    FAKE_SUDO_STATE="$FAKESYS/.sudo" FAKE_SUDO_JAIL="$FAKESYS" \
    bash "$REPO/migrate" --data "$DATA" provision "$@"
}

# --- parser: empty fields preserved (6 \x1f-separated columns) ---
# shellcheck disable=SC1091
. "$REPO/lib/core.sh"
nfields="$(emit_steps "$REPO/$FIX/test-ok.json" | head -1 | awk -F'\037' '{print NF}')"
[ "$nfields" = "6" ] && ok "parser preserves 6 fields (got $nfields)" || no "parser fields=$nfields, want 6"

# --- Scenario 1: normal run ---
newtmp
run_provision -m "$REPO/$FIX/test-ok.json" >/tmp/_mm_s1 2>&1
rc=$?
[ $rc -eq 3 ] && ok "S1 exit 3 (finished, optional step failed)" || no "S1 exit $rc (want 3)"
[ -f "$MARKER_DIR/ran_stepA" ] && ok "S1 stepA ran" || no "S1 stepA did not run"
[ ! -f "$MARKER_DIR/ran_stepB" ] && ok "S1 stepB skipped by validation" || no "S1 stepB ran (should skip)"
[ -f "$MARKER_DIR/cmarker" ] && ok "S1 stepC ran and validated" || no "S1 stepC failed"
[ -f "$MARKER_DIR/ran_stepD" ] && ok "S1 stepD ran then failed (optional)" || no "S1 stepD did not run"

# --- Scenario 2: dry-run changes nothing ---
newtmp
run_provision -m "$REPO/$FIX/test-ok.json" --dry-run >/tmp/_mm_s2 2>&1
rc=$?
[ $rc -eq 0 ] && ok "S2 dry-run exit 0" || no "S2 dry-run exit $rc"
if ls "$MARKER_DIR"/* >/dev/null 2>&1; then no "S2 dry-run created files"; else ok "S2 dry-run inert"; fi

# --- Scenario 3: --only runs a single step ---
newtmp
run_provision -m "$REPO/$FIX/test-ok.json" --only stepC >/tmp/_mm_s3 2>&1
{ [ -f "$MARKER_DIR/cmarker" ] && [ ! -f "$MARKER_DIR/ran_stepA" ]; } \
  && ok "S3 --only ran just stepC" || no "S3 --only did not isolate stepC"

# --- Scenario 4: required failure aborts the run ---
newtmp
run_provision -m "$REPO/$FIX/test-req.json" >/tmp/_mm_s4 2>&1
rc=$?
[ $rc -eq 1 ] && ok "S4 exit 1 on required failure" || no "S4 exit $rc (want 1)"
[ -f "$MARKER_DIR/ran_stepA2" ] && ok "S4 stepA2 ran" || no "S4 stepA2 did not run"
[ -f "$MARKER_DIR/ran_stepE" ] && ok "S4 stepE ran" || no "S4 stepE did not run"
[ ! -f "$MARKER_DIR/ran_stepF" ] && ok "S4 stepF skipped (aborted)" || no "S4 stepF ran after abort"
grep -q 'Stopped at required step' /tmp/_mm_s4 && ok "S4 abort message shown" || no "S4 no abort message"

# --- Scenario 5: wizard manifest builder (--build-only, headless) ---
newtmp
MM_PKG_MGR=brew MM_DOTFILES_REPO='git@github.com:example/dotfiles.git' \
MM_STEPS='secrets,packages,dotfiles,touchid-sudo' MIGRATION_DATA="$DATA" \
  bash "$REPO/lib/wizard.sh" --build-only >/tmp/_mm_w1 2>&1
if python3 - "$DATA/local-wizard.json" <<'PY' 2>/tmp/_mm_w1e
import json, sys
d = json.load(open(sys.argv[1]))
ids = [s["id"] for s in d["steps"]]
assert d["config"]["packageManager"] == "brew", "packageManager"
assert d["config"].get("dotfilesRepo") == "git@github.com:example/dotfiles.git", "repo"
assert ids[:2] == ["xcode-clt", "package-manager"], "infra first: %s" % ids
for want in ("secrets", "packages", "dotfiles", "touchid-sudo"):
    assert want in ids, "missing %s in %s" % (want, ids)
for nope in ("macos-defaults", "restore-config", "repos"):
    assert nope not in ids, "unticked %s present in %s" % (nope, ids)
PY
then ok "S5 wizard build: config + selected steps correct"
else no "S5 wizard build: $(cat /tmp/_mm_w1e)"; fi

# --- Scenario 6: no repo => dotfiles step AND placeholder repo are dropped ---
newtmp
MM_PKG_MGR=brew MM_DOTFILES_REPO='' MM_STEPS='dotfiles,packages' MIGRATION_DATA="$DATA" \
  bash "$REPO/lib/wizard.sh" --build-only >/tmp/_mm_w2 2>&1
if python3 - "$DATA/local-wizard.json" <<'PY' 2>/tmp/_mm_w2e
import json, sys
d = json.load(open(sys.argv[1]))
ids = [s["id"] for s in d["steps"]]
assert "dotfiles" not in ids, "dotfiles should be dropped: %s" % ids
assert "dotfilesRepo" not in d["config"], "placeholder repo should be cleared"
PY
then ok "S6 wizard build: dotfiles + placeholder dropped when no repo"
else no "S6 wizard build: $(cat /tmp/_mm_w2e)"; fi

# --- Scenario 7: MM_STEPS tolerates whitespace around step ids ---
newtmp
MM_PKG_MGR=brew MM_DOTFILES_REPO='git@github.com:example/dotfiles.git' \
MM_STEPS=' packages , dotfiles ' MIGRATION_DATA="$DATA" \
  bash "$REPO/lib/wizard.sh" --build-only >/tmp/_mm_w3 2>&1
if python3 - "$DATA/local-wizard.json" <<'PY' 2>/tmp/_mm_w3e
import json, sys
ids = [s["id"] for s in json.load(open(sys.argv[1]))["steps"]]
assert "packages" in ids, "packages missing with spaced input: %s" % ids
assert "dotfiles" in ids, "dotfiles missing with spaced input: %s" % ids
PY
then ok "S7 wizard build: MM_STEPS tolerates surrounding spaces"
else no "S7 wizard build: $(cat /tmp/_mm_w3e)"; fi

# --- Scenario 8: MacPorts manifest carries the provided installer URL ---
newtmp
MM_PKG_MGR=port MM_MACPORTS_URL='https://example.com/MacPorts-2.9.0-14-Sonoma.pkg' \
MM_STEPS='packages' MIGRATION_DATA="$DATA" \
  bash "$REPO/lib/wizard.sh" --build-only >/tmp/_mm_w4 2>&1
if python3 - "$DATA/local-wizard.json" <<'PY' 2>/tmp/_mm_w4e
import json, sys
d = json.load(open(sys.argv[1]))
assert d["config"]["packageManager"] == "port", "packageManager: %s" % d["config"].get("packageManager")
assert d["config"].get("macportsPkgUrl") == "https://example.com/MacPorts-2.9.0-14-Sonoma.pkg", "url: %s" % d["config"].get("macportsPkgUrl")
PY
then ok "S8 wizard build: MacPorts installer URL carried into config"
else no "S8 wizard build: $(cat /tmp/_mm_w4e)"; fi

# --- Scenario 9: a step's "run" may not escape the install folder ---
newtmp
printf '%s' '{"name":"t","config":{},"steps":[
 {"id":"good","title":"Good","run":"tests/fixtures/steps/ok.sh","validation":"","required":false},
 {"id":"evil","title":"Evil","run":"../../../bin/echo","validation":"","required":false}]}' > "$DATA/dotdot.json"
run_provision -m "$DATA/dotdot.json" >/tmp/_mm_s9 2>&1
rc=$?
[ $rc -eq 2 ] && ok "S9 '..' in run rejected (exit 2)" || no "S9 exit $rc (want 2)"
[ ! -f "$MARKER_DIR/ran_good" ] && ok "S9 nothing ran (whole manifest checked first)" || no "S9 a step ran before the bad one was caught"
grep -q 'must not contain \.\.' /tmp/_mm_s9 && ok "S9 explains why" || no "S9 no explanation"

newtmp
printf '%s' '{"name":"t","config":{},"steps":[
 {"id":"abs","title":"Abs","run":"/bin/echo","validation":"","required":false}]}' > "$DATA/abs.json"
run_provision -m "$DATA/abs.json" >/tmp/_mm_s10 2>&1
rc=$?
[ $rc -eq 2 ] && grep -q 'not absolute' /tmp/_mm_s10 \
  && ok "S10 absolute run path rejected" || no "S10 absolute path: rc=$rc"

# --- Scenario 11: bad config key names are rejected ---
newtmp
printf '%s' '{"name":"t","config":{"bad-key":"x"},"steps":[
 {"id":"a","title":"A","run":"tests/fixtures/steps/ok.sh","validation":"","required":false}]}' > "$DATA/badkey.json"
run_provision -m "$DATA/badkey.json" >/tmp/_mm_s11 2>&1
rc=$?
[ $rc -eq 2 ] && [ ! -f "$MARKER_DIR/ran_a" ] && grep -q 'Invalid config key' /tmp/_mm_s11 \
  && ok "S11 invalid config key rejected before any step runs" || no "S11 rc=$rc"

# --- Scenario 12: a newline in a config value cannot inject an env var ---
newtmp
printf '%s' '{"name":"t","config":{"note":"hi\nPATH=/evil"},"steps":[
 {"id":"rec","title":"Rec","run":"tests/fixtures/steps/record_env.sh","validation":"","required":false}]}' > "$DATA/inject.json"
run_provision -m "$DATA/inject.json" >/tmp/_mm_s12 2>&1
rc=$?
{ [ $rc -eq 0 ] && ! grep -q '^/evil' "$MARKER_DIR/path" && grep -q 'hi PATH=/evil' "$MARKER_DIR/cfg_note"; } \
  && ok "S12 newline flattened; PATH not overridden" || no "S12 rc=$rc path=$(cat "$MARKER_DIR/path" 2>/dev/null)"

# --- Scenario 13: manifests outside the install/data folders need --trust ---
newtmp
OUT="$(mktemp -d)"
printf '%s' '{"name":"t","config":{},"steps":[
 {"id":"ext","title":"Ext","run":"tests/fixtures/steps/ok.sh","validation":"","required":false}]}' > "$OUT/external.json"
run_provision -m "$OUT/external.json" >/tmp/_mm_s13 2>&1
rc=$?
{ [ $rc -eq 2 ] && [ ! -f "$MARKER_DIR/ran_ext" ] && grep -q -- '--trust' /tmp/_mm_s13; } \
  && ok "S13 outside manifest refused without --trust" || no "S13 rc=$rc"
run_provision -m "$OUT/external.json" --dry-run >/tmp/_mm_s13b 2>&1
[ $? -eq 2 ] && ok "S13 --dry-run is refused too (validation is code)" || no "S13 dry-run was not refused"
run_provision -m "$OUT/external.json" --trust >/tmp/_mm_s13c 2>&1
rc=$?
{ [ $rc -eq 0 ] && [ -f "$MARKER_DIR/ran_ext" ]; } \
  && ok "S13 --trust runs it" || no "S13 --trust rc=$rc"

# --- Scenario 14: path_within resolves symlinks (no escape via a link) ---
T14="$(mktemp -d)"
mkdir -p "$T14/kit/steps" "$T14/outside"
printf '#!/bin/sh\n' > "$T14/outside/x.sh"
ln -s ../../outside/x.sh "$T14/kit/steps/link.sh"
printf '#!/bin/sh\n' > "$T14/kit/steps/real.sh"
{ path_within "$T14/kit/steps/real.sh" "$T14/kit" && ! path_within "$T14/kit/steps/link.sh" "$T14/kit"; } \
  && ok "S14 symlink pointing outside the kit is not 'within' it" || no "S14 symlink escape not detected"
step_run_error "$T14/kit" "steps/link.sh" >/dev/null && no "S14 step_run_error accepted a symlink escape" \
  || ok "S14 step_run_error rejects a symlink escape"

# --- Scenario 14b: a symlink chain longer than the resolver's hop limit is rejected,
# not left half-resolved (the last link reached would sit inside the kit). Paths are
# physical (pwd -P) so each hop costs one link: macOS /var -> /private/var would
# otherwise double the cost and trip the kernel's ELOOP limit before ours. ---
# mkchain <target> <dir> <prefix> <ext> <n>: n links, each pointing at the previous one.
mkchain() {
  local prev="$1" dir="$2" prefix="$3" ext="$4" n="$5" i=0
  while [ "$i" -lt "$n" ]; do
    ln -s "$prev" "$dir/$prefix$i$ext"
    prev="$dir/$prefix$i$ext"
    i=$((i + 1))
  done
}
T14B="$(cd -P "$(mktemp -d)" && pwd -P)"
mkdir -p "$T14B/kit/steps" "$T14B/outside"
printf '#!/bin/sh\n' > "$T14B/outside/x.sh"
mkchain "$T14B/outside/x.sh" "$T14B/kit/steps" l .sh 22
if [ ! -f "$T14B/kit/steps/l21.sh" ]; then
  no "S14b setup: the 22-link chain does not resolve to a file"
else
  path_within "$T14B/kit/steps/l21.sh" "$T14B/kit" && no "S14b long symlink chain counted as within the kit" \
    || ok "S14b long symlink chain is not 'within' the kit"
  step_run_error "$T14B/kit" "steps/l21.sh" >/dev/null && no "S14b step_run_error accepted a long symlink chain" \
    || ok "S14b step_run_error rejects a long symlink chain"
fi
newtmp
DATAP="$(cd -P "$DATA" && pwd -P)"
OUT="$(cd -P "$(mktemp -d)" && pwd -P)"
printf '%s' '{"name":"t","config":{},"steps":[
 {"id":"ext","title":"Ext","run":"tests/fixtures/steps/ok.sh","validation":"","required":false}]}' > "$OUT/external.json"
mkchain "$OUT/external.json" "$DATAP" m .json 22
if [ ! -f "$DATAP/m21.json" ]; then
  no "S14b setup: the manifest symlink chain does not resolve to a file"
else
  run_provision -m "$DATAP/m21.json" >/tmp/_mm_s14b 2>&1
  rc=$?
  { [ $rc -eq 2 ] && [ ! -f "$MARKER_DIR/ran_ext" ] && grep -q -- '--trust' /tmp/_mm_s14b; } \
    && ok "S14b external manifest behind a long symlink chain is refused" || no "S14b rc=$rc (chain escaped the trust check)"
fi

# --- Scenario 15: installer verifies the download (macOS only: install.sh requires Darwin) ---
if [ "$(uname -s)" = "Darwin" ]; then
  T15="$(mktemp -d)"
  tar -czf "$T15/mm.tar.gz" --exclude='.git' --exclude='.playwright-mcp' --exclude='.impeccable' \
    -C "$(dirname "$REPO")" "$(basename "$REPO")"
  GOOD="$(shasum -a 256 "$T15/mm.tar.gz" | awk '{print $1}')"
  inst() { MM_NO_LAUNCH=1 MIGRATION_MACHINE_TARBALL_URL="file://$T15/mm.tar.gz" MIGRATION_MACHINE_HOME="$T15/$1" sh "$REPO/site/install.sh"; }

  MIGRATION_MACHINE_REF=local-ref MIGRATION_MACHINE_SHA256="$GOOD" inst good >/tmp/_mm_i1 2>&1
  rc=$?
  { [ $rc -eq 0 ] && [ -f "$T15/good/migrate" ] && grep -q 'Verified sha256' /tmp/_mm_i1; } \
    && ok "S15 installer accepts a matching checksum" || no "S15 good checksum: rc=$rc"

  MIGRATION_MACHINE_REF=local-ref MIGRATION_MACHINE_SHA256=0000000000000000000000000000000000000000000000000000000000000000 inst bad >/tmp/_mm_i2 2>&1
  rc=$?
  { [ $rc -ne 0 ] && [ ! -e "$T15/bad" ] && grep -q 'checksum mismatch' /tmp/_mm_i2; } \
    && ok "S15 installer refuses a wrong checksum and installs nothing" || no "S15 bad checksum: rc=$rc"

  MIGRATION_MACHINE_REF=local-ref inst unverified >/tmp/_mm_i3 2>&1
  rc=$?
  { [ $rc -eq 0 ] && grep -q 'WITHOUT checksum verification' /tmp/_mm_i3; } \
    && ok "S15 installer warns when a custom ref is unverified" || no "S15 unverified: rc=$rc"
else
  printf 'SKIP  S15 installer checks need macOS (%s)\n' "$(uname -s)"
fi

# --- Scenario 16: the osascript (JavaScriptCore) parser matches the python3 one ---
# A stock Mac has osascript but may have no python3 yet, so this path is what
# runs on a brand-new machine. Only macOS can exercise it.
if [ "$(uname -s)" = "Darwin" ] && has_cmd osascript && has_cmd python3; then
  same=1
  for m in "$REPO/$FIX/test-ok.json" "$REPO/manifests/example-homebrew.json" "$REPO/manifests/example-macports.json"; do
    py_steps="$(emit_steps "$m")"
    py_cfg="$(emit_config "$m")"
    js_steps="$( has_cmd() { [ "$1" != python3 ] && command -v "$1" >/dev/null 2>&1; }; emit_steps "$m" )"
    js_cfg="$( has_cmd() { [ "$1" != python3 ] && command -v "$1" >/dev/null 2>&1; }; emit_config "$m" )"
    if [ -z "$js_steps" ] || [ "$py_steps" != "$js_steps" ] || [ "$py_cfg" != "$js_cfg" ]; then
      same=0; printf '      mismatch in %s\n' "$(basename "$m")"
    fi
  done
  [ "$same" -eq 1 ] && ok "S16 osascript parser output matches python3 parser" || no "S16 osascript and python3 parsers disagree"
else
  printf 'SKIP  S16 osascript parser check needs macOS with osascript and python3\n'
fi

# --- Scenario 16b: without the Command Line Tools, /usr/bin/python3 is not used ---
# It is only a stub that opens Apple's install window, so bootstrap could never
# read the manifest and get to installing the tools.
if [ "$(uname -s)" = "Darwin" ] && [ -x /usr/bin/python3 ]; then
  xs="$(mktemp -d "${TMPDIR:-/tmp}/mm-xsel.XXXXXX")"
  printf '#!/bin/sh\necho "%s"\n' "$xs" > "$xs/ok"; chmod +x "$xs/ok"
  without="$( PATH=/usr/bin:/bin; XCODE_SELECT=/usr/bin/false; have_python3 && echo used || echo skipped )"
  with="$( PATH=/usr/bin:/bin; XCODE_SELECT="$xs/ok"; have_python3 && echo used || echo skipped )"
  steps_n="$( PATH=/usr/bin:/bin; XCODE_SELECT=/usr/bin/false; emit_steps "$REPO/manifests/example-homebrew.json" | grep -c . )"
  rm -rf "$xs"
  [ "$without" = skipped ] && [ "$with" = used ] && [ "$steps_n" -gt 0 ] \
    && ok "S16b a manifest is read without the Command Line Tools (osascript, not the python3 stub)" \
    || no "S16b python3 stub: without=$without with=$with steps=$steps_n"
else
  printf 'SKIP  S16b needs macOS with /usr/bin/python3\n'
fi

# --- Scenario 17: only lib/admin.sh runs anything with sudo ---
# The admin steps are a fixed list in lib/admin.sh, which asks for the password once
# and forgets it. A `sudo` anywhere else would bypass that, so none is allowed.
SUDO_CMD='(^|[;&|(`!]|[[:space:]](then|do|else|exec|command|env|xargs))[[:space:]]*(/usr/bin/)?sudo([[:space:]]|$)'
if [ "$(printf 'x=1; sudo rm -rf /\nif a; then /usr/bin/sudo ls; fi\ny=$(sudo id)\necho "Touch ID for sudo is on"\n' | grep -cE "$SUDO_CMD")" != 3 ]; then
  no "S17 the sudo pattern no longer recognises sudo commands"
else
  stray="$(cd "$REPO" && grep -nE "$SUDO_CMD" migrate lib/*.sh steps/*.sh site/install.sh 2>/dev/null \
    | grep -v '^lib/admin.sh:' | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#')"
  if [ -z "$stray" ]; then ok "S17 no script but lib/admin.sh runs sudo"
  else no "S17 sudo outside lib/admin.sh: $stray"; fi
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
