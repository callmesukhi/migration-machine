#!/usr/bin/env bash
#
# doctor.sh - check this Mac against what was captured. RUN THIS ON THE NEW MAC.
#
# After a restore, "it finished" is not the same as "it works". doctor compares
# the machine with the capture and says, for each area, whether you are done:
# packages, dotfiles, editor extensions, language toolchains, keys and their
# permissions, your git repositories, your shell, and the steps only you can do
# (app permissions and sign-ins, see migrate finish). It changes nothing.
#
# Usage:
#   migrate doctor              # everything that can be checked offline
#   migrate doctor --online     # also test your SSH login to GitHub, and that GitHub still
#                               # accepts the GitHub CLI sign-ins (uses the network)
#
# Exit codes: 0 all good | 1 something is wrong | 3 works, but review the warnings
#
# shellcheck disable=SC2088  # "~" in messages is display text
set -o pipefail

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ONLINE=0
usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --online) ONLINE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

: "${MIGRATION_DATA:=$HOME/migration-data}"
BASE="$MIGRATION_DATA"
MANIFEST="$BASE/manifest"
SECRETS_DIR="$BASE/secrets"

# shellcheck source=common.sh
. "$LIB_DIR/common.sh"
# shellcheck source=integrity.sh
. "$LIB_DIR/integrity.sh"
# shellcheck source=repos.sh
. "$LIB_DIR/repos.sh"

install_traps

HAVE_DATA=0
if [ -d "$MANIFEST" ] || [ -d "$BASE/payload" ]; then HAVE_DATA=1; fi

# perm_of PATH -> permission string such as -rw------- (via ls, no stat flags). A link
# is followed: what protects ~/.ssh or a key is the mode of what it points to, and that
# is also what the suggested chmod changes.
perm_of() { ls -ldL "$1" 2>/dev/null | cut -c1-10; }

# ----------------------------------------------------------------------------
# Machine basics
# ----------------------------------------------------------------------------
doctor_basics() {
  section "This Mac"
  if [ "$(uname)" = "Darwin" ]; then
    if /usr/bin/xcode-select -p >/dev/null 2>&1; then check_pass "Xcode Command Line Tools are installed"
    else check_fail "Xcode Command Line Tools are missing (git and compilers will not work). Run: xcode-select --install"; fi
  fi
  if has_cmd git; then check_pass "git works ($(git --version 2>/dev/null | sed 's/git version //'))"
  else check_fail "git is not available"; fi
  if [ -n "$(git config --global user.name 2>/dev/null)" ] && [ -n "$(git config --global user.email 2>/dev/null)" ]; then
    check_pass "git identity is set ($(git config --global user.email))"
  else
    check_warn "git user.name / user.email are not set: commits will fail or carry the wrong identity. Restore dotfiles (.gitconfig) or run git config --global"
  fi

  local want have
  want="$(sed -n 's/^shell=//p' "$MANIFEST/machine.txt" 2>/dev/null | head -1)"
  have="$(basename "${SHELL:-unknown}")"
  if [ -n "$want" ] && [ "$want" != "unknown" ]; then
    if [ "$want" = "$have" ]; then check_pass "login shell matches the old Mac ($have)"
    else check_warn "login shell is $have; the old Mac used $want. To switch: chsh -s \$(command -v $want)"; fi
  fi
}

# ----------------------------------------------------------------------------
# Packages
# ----------------------------------------------------------------------------
doctor_brew() {
  section "Packages (Homebrew)"
  if [ ! -f "$MANIFEST/Brewfile" ]; then
    check_info "no Brewfile in the data folder; nothing to compare"
    return
  fi
  if ! has_cmd brew; then
    local b
    for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do
      [ -x "$b" ] && eval "$("$b" shellenv)"
    done
  fi
  if ! has_cmd brew; then
    check_fail "Homebrew is not installed. Run: migrate restore --only brew"
    return
  fi
  local out rc=0 n
  # shellcheck source=brew-apps.sh
  . "$LIB_DIR/brew-apps.sh"
  if ! prepare_brewfile "$MANIFEST/Brewfile"; then check_fail "could not check installed apps"; return 1; fi
  if brewfile_empty; then check_pass "no Brewfile entries left to install"; return 0; fi
  out="$(brew bundle check --file="$BREW_FILE" --no-upgrade --verbose 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ]; then
    check_pass "every package in the Brewfile is installed"
  else
    n="$(printf '%s\n' "$out" | grep -c 'needs to be installed')"
    check_warn "$n package(s) from the Brewfile are missing. Run: migrate restore --only brew"
    printf '%s\n' "$out" | grep 'needs to be installed' | head -8 | while IFS= read -r l; do check_info "$l"; done
  fi
}

# ----------------------------------------------------------------------------
# Files, editors and toolchains: a restore plan for each phase must come out empty
# ----------------------------------------------------------------------------
# phase_status PHASE LABEL
phase_status() {
  local ph="$1" label="$2" out new chg same pend warns
  out="$(MIGRATE_VERIFIED=1 MIGRATE_NO_LOG=1 /bin/bash "$LIB_DIR/restore.sh" --plan --only "$ph" 2>&1)"
  new="$(printf '%s\n' "$out" | grep -c '^  NEW ')"
  chg="$(printf '%s\n' "$out" | grep -Ec '^  (KEEP|CHG) ')"
  same="$(printf '%s\n' "$out" | sed -n 's/^Plan: .* changed, \([0-9]*\) already identical.*/\1/p' | head -1)"
  pend="$(printf '%s\n' "$out" | grep -E '^  (EXT|NODE|py|rb|NPM|PIPX|CARGO|ASDF) ' | grep -vc '^$')"
  warns="$(printf '%s\n' "$out" | grep '^WARN: ')"

  if [ "$new" -eq 0 ] && [ "$chg" -eq 0 ] && [ "$pend" -eq 0 ] && [ -z "$warns" ]; then
    if printf '%s\n' "$out" | grep -qE 'skipping|No .* captured'; then
      check_info "$label: nothing was captured"
    elif [ "${same:-0}" -gt 0 ]; then
      check_pass "$label: all in place ($same identical to the capture)"
    else
      check_pass "$label: nothing left to restore"
    fi
    return
  fi
  [ "$new" -gt 0 ] && check_warn "$label: $new missing. Run: migrate restore --only $ph"
  [ "$chg" -gt 0 ] && check_warn "$label: $chg differ from the capture and will be kept. Compare with: migrate restore --plan --diff --only $ph"
  [ "$pend" -gt 0 ] && check_warn "$label: $pend item(s) still to install. Run: migrate restore --only $ph"
  if [ -n "$warns" ]; then
    # A here-document, not a pipe: bash 3.2 would run a piped loop in a subshell and lose the warning count.
    while IFS= read -r w; do check_warn "$label: ${w#WARN: }"; done <<EOF
$warns
EOF
  fi
  printf '%s\n' "$out" | grep -E '^  (NEW|CHG|EXT|NODE|py|rb|NPM|PIPX|CARGO|ASDF) ' | head -5 | while IFS= read -r l; do check_info "$l"; done
}

doctor_files() {
  section "Restored files and tools"
  phase_status dotfiles   "dotfiles"
  phase_status config     "~/.config tool settings"
  phase_status editors    "editors and extensions"
  phase_status apps       "app support files"
  phase_status fonts      "fonts"
  phase_status extras     "IDE and build-tool settings"
  phase_status toolchains "language toolchains"
}

doctor_prefs() {
  section "macOS preferences"
  local plists key want have
  plists="$(find "$MANIFEST/macos-defaults" "$MANIFEST" -maxdepth 1 -name '*.plist' 2>/dev/null | wc -l | tr -d ' ')"
  if [ "${plists:-0}" -eq 0 ]; then check_info "no preference domains were captured"; return; fi
  check_info "$plists preference domain(s) were captured; they merge into existing settings, so they are spot-checked, not diffed"
  key="$(sed -n 's/^key_repeat: *//p' "$MANIFEST/macos-summary.txt" 2>/dev/null | head -1)"
  if [ -n "$key" ]; then
    have="$(defaults read NSGlobalDomain KeyRepeat 2>/dev/null)"
    want="$key"
    if [ "$have" = "$want" ]; then check_pass "keyboard repeat rate matches ($have)"
    else check_warn "keyboard repeat rate is '${have:-unset}'; the old Mac had $want. Run: migrate restore --only macos (then log out and in)"; fi
  fi
}

# /etc/hosts: the old Mac's own entries (admin.sh checks them; it only reads, never asks)
doctor_hosts() {
  [ -f "$MANIFEST/hosts.txt" ] || return 0
  section "/etc/hosts"
  local line st detail
  line="$(/bin/bash "$LIB_DIR/admin.sh" --status hosts 2>/dev/null)"
  st="${line%%"$TAB"*}"; detail="${line#*"$TAB"}"
  case "$st" in
    done)   check_pass "/etc/hosts: $detail" ;;
    needed) check_warn "/etc/hosts is missing entries from the old Mac (to do: $detail). Run: migrate admin hosts" ;;
    *)      check_fail "the captured /etc/hosts entries cannot be used: ${detail:-admin.sh did not answer}" ;;
  esac
}

# ----------------------------------------------------------------------------
# Secrets: restored, usable, and not readable by other users
# ----------------------------------------------------------------------------
doctor_home() {
  grep -qx 'home_coverage=1' "$MANIFEST/machine.txt" 2>/dev/null || return 0
  local fp report
  if ! fp="$(integrity_fingerprint "$BASE")" || ! [[ "$fp" =~ ^[0-9a-f]{64}$ ]]; then
    check_fail "cannot identify the home capture"; return
  fi
  report="$(state_dir)/home-$fp.txt"
  if [ ! -f "$report" ] || [ -L "$report" ]; then
    check_warn "no home report for this capture. Run: migrate restore --only secrets"; return
  fi
  # shellcheck source=helper.sh
  . "$LIB_DIR/helper.sh"
  local result rc=0 count=0
  if [ -f "$MANIFEST/included-files" ]; then count="$(cat "$MANIFEST/included-files")"; fi
  if ! find_link; then check_fail "cannot check home files without the helper"; return; fi
  result="$("$LINK_BIN" check-home "$report" "$count" 2>&1)" || rc=$?
  case "$rc" in
    0) check_pass "$result" ;;
    3) check_warn "$result" ;;
    *) check_fail "cannot check restored home files: $result" ;;
  esac
  check_info "Home report: $report"
}

doctor_secrets() {
  section "Keys and credentials"
  local dmg="$SECRETS_DIR/secrets.dmg" f p bad=0 n=0

  if [ "$(bundle_state "$MANIFEST")" = "failed" ]; then
    check_fail "$(bundle_failed_reason "$MANIFEST" "$dmg")"
  elif [ -f "$dmg" ]; then
    if secrets_receipt_matches "$dmg"; then check_pass "the encrypted bundle was restored on this Mac ($(cut -d' ' -f1 "$(receipt_dir)/secrets"))"
    elif receipt_has secrets; then check_warn "this Mac's secrets receipt ($(cut -d' ' -f1 "$(receipt_dir)/secrets")) is for a different encrypted bundle than the one in this data folder, so this one has not been restored. Run: migrate restore --only secrets"
    else check_warn "an encrypted secrets bundle was captured but has not been restored. Run: migrate restore --only secrets"; fi
  else
    if [ "$(bundle_state "$MANIFEST")" = "ok" ]; then
      check_fail "the capture made an encrypted bundle but secrets/secrets.dmg is not in the data folder: copy the whole folder, including secrets/"
    else
      check_info "no encrypted secrets bundle in the data folder"
    fi
  fi

  if [ -d "$HOME/.ssh" ]; then
    p="$(perm_of "$HOME/.ssh")"
    if [ "$p" = "drwx------" ]; then check_pass "~/.ssh is private (700)"
    else check_fail "~/.ssh is $p: other users could read your keys. Run: chmod 700 ~/.ssh"; fi
    for f in "$HOME"/.ssh/id_* ; do
      [ -f "$f" ] || continue
      case "$f" in *.pub) continue ;; esac
      n=$((n + 1))
      p="$(perm_of "$f")"
      if [ "$p" != "-rw-------" ] && [ "$p" != "-r--------" ]; then
        bad=$((bad + 1)); check_fail "private key $(tilde "$f") is $p. ssh will refuse it. Run: chmod 600 $(tilde "$f")"
      fi
    done
    if [ "$n" -eq 0 ]; then check_warn "no SSH private keys in ~/.ssh"
    elif [ "$bad" -eq 0 ]; then check_pass "$n SSH private key(s), all mode 600"; fi
  else
    check_warn "no ~/.ssh folder"
  fi

  if [ -d "$HOME/.gnupg" ]; then
    p="$(perm_of "$HOME/.gnupg")"
    if [ "$p" = "drwx------" ]; then check_pass "~/.gnupg is private (700)"
    else check_fail "~/.gnupg is $p. Run: chmod 700 ~/.gnupg"; fi
    if has_cmd gpg; then
      n="$(gpg --list-secret-keys --with-colons 2>/dev/null | grep -c '^sec:')"
      [ "${n:-0}" -gt 0 ] && check_pass "$n GPG secret key(s) available" || check_warn "gpg sees no secret keys"
    fi
  fi

  for f in .netrc .git-credentials .npmrc .pypirc; do
    [ -f "$HOME/$f" ] || continue
    p="$(perm_of "$HOME/$f")"
    case "$p" in
      -rw-------|-r--------) ;;
      *) check_warn "~/$f holds credentials but is $p. Run: chmod 600 ~/$f" ;;
    esac
  done

  if [ "$ONLINE" = "1" ]; then
    local out
    out="$(ssh -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new -T git@github.com 2>&1)"
    if printf '%s' "$out" | grep -qi 'successfully authenticated'; then
      check_pass "GitHub accepts your SSH key"
    else
      check_warn "GitHub did not accept your SSH key: $(printf '%s' "$out" | head -1). Add the key to the agent (ssh-add) and your GitHub account"
    fi
  else
    check_info "to test your GitHub login: migrate doctor --online"
  fi
}

# ----------------------------------------------------------------------------
# Git repositories: each one the capture listed is here, as it was on the old Mac
# ----------------------------------------------------------------------------
# say_some LABEL LIST -> LABEL followed by the first few names in LIST (one per line).
say_some() {
  local n more
  n="$(printf '%s' "$2" | grep -c .)"
  more=""; [ "$n" -gt 5 ] && more=", and $((n - 5)) more"
  printf '%s %s%s' "$1" "$(printf '%s' "$2" | head -n 5 | paste -sd, - | sed 's/,/, /g')" "$more"
}

doctor_repos() {
  local list="$MANIFEST/repos.tsv" rel want dest cur was n=0 same=0 since=0 missing="" other="" inexact=""
  [ -s "$list" ] || return 0
  section "Your code (git repositories)"
  if ! git --version >/dev/null 2>&1; then
    check_fail "git does not work on this Mac, so the $(grep -c . "$list") captured repositories could not be checked. Run: xcode-select --install"
    return
  fi
  while IFS="$TAB" read -r rel _ _ _ _ want; do
    repo_rel_ok "$rel" || continue
    dest="$HOME/$rel"; n=$((n + 1))
    if [ ! -e "$dest" ] && [ ! -L "$dest" ]; then missing="$missing$(tilde "$dest")$NL"; continue; fi
    if [ ! -d "$dest/.git" ]; then other="$other$(tilde "$dest")$NL"; continue; fi
    cur="$(repo_digest "$dest")"
    if [ "$cur" = "$want" ]; then same=$((same + 1))
    elif ! was="$(repo_restored_as "$dest" "$want")"; then other="$other$(tilde "$dest")$NL"
    elif [ "$was" != "$want" ]; then inexact="$inexact$(tilde "$dest")$NL"
    else since=$((since + 1)); fi
  done < "$list"
  if [ -z "$missing" ] && [ -z "$other" ] && [ -z "$inexact" ]; then
    if [ "$since" -gt 0 ]; then check_pass "all $n captured repositories are here ($since changed since they were restored, which is fine)"
    else check_pass "all $n captured repositories are here, exactly as on the old Mac"; fi
  fi
  [ -n "$missing" ] && check_warn "$(say_some "not restored yet:" "$missing"). Run: migrate restore --only repos"
  if [ -n "$inexact" ]; then
    check_warn "$(say_some "restored, but not exactly as on the old Mac:" "$inexact")"
    check_info "restore said what differed when it rebuilt them (see its log); the old Mac's work for them is in the encrypted bundle"
  fi
  if [ -n "$other" ]; then
    check_warn "$(say_some "something else is in the place of:" "$other")"
    check_info "the old Mac's work for them is in the encrypted bundle: move each one aside, then run: migrate restore --only repos"
  fi
}

doctor_finish() {
  local out st label note skipped=0 net=--offline
  section "Only you can do these (migrate finish)"
  if [ "$HAVE_DATA" = "1" ]; then
    # finish.sh --status only reads: this Mac's permissions, gh's sign-in, its own marks.
    # With --online it also asks GitHub whether a saved gh sign-in still works.
    [ "$ONLINE" = "1" ] && net=--online
    out="$(/bin/bash "$LIB_DIR/finish.sh" --status "$net" 2>/dev/null)"
    while IFS="$TAB" read -r st label note; do
      case "$st" in
        done)    check_pass "$label${note:+ ($note)}" ;;
        todo)    check_warn "$label: not done yet${note:+ ($note)}. Run: migrate finish" ;;
        ask)     if [ -n "$note" ]; then check_info "$label: $note"
                 else check_info "$label: finish cannot check this one; it asks you. Run: migrate finish"; fi ;;
        wait)    check_info "$label: $note" ;;
        skipped) skipped=$((skipped + 1)) ;;
        error)   check_fail "$label" ;;
      esac
    done <<EOF
$out
EOF
    [ "$skipped" -gt 0 ] && check_info "$skipped item(s) you marked as not needed (migrate finish --reset brings them back)"
  fi
  check_info "Open a new terminal window so shell and PATH changes take effect"
}

main() {
  doctor_basics
  if [ "$HAVE_DATA" = "1" ]; then
    doctor_brew
    doctor_files
    doctor_prefs
    doctor_hosts
    doctor_home
  else
    section "Captured data"
    check_warn "no data folder at $BASE: only the checks that do not need it ran. To compare with a capture: migrate --data PATH doctor"
  fi
  doctor_secrets
  [ "$HAVE_DATA" = "1" ] && doctor_repos
  # finish runs doctor for its report, without this section.
  [ "${MIGRATE_NO_FINISH:-0}" = "1" ] || doctor_finish

  section "Result"
  log "  $CHK_PASS ok, $CHK_WARN warning(s), $CHK_FAIL failure(s)"
  if [ "$CHK_FAIL" -gt 0 ]; then log "Fix the failures above first."
  elif [ "$CHK_WARN" -gt 0 ]; then log "Works, but see the warnings above."
  else log "This Mac matches the capture."; fi
  checks_code
  exit $?
}

main
