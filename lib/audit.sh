#!/usr/bin/env bash
#
# audit.sh - find what a plain capture would NOT save. RUN THIS ON THE OLD MAC.
#
# Capture moves your settings, packages and keys. It cannot move work that lives
# only on this Mac: commits you never pushed, a repo with no remote, a .env file
# that git ignores, an app you installed by hand. This looks for those and tells
# you what to do before you wipe or sell the machine. It changes nothing: it only
# reads, and it never prints the contents of a file.
#
# Usage:
#   migrate audit                      # look in the usual code folders
#   migrate audit --root ~/clients     # also look in another folder (repeatable)
#   migrate audit --depth 6            # how deep to look for repositories (default 5)
#
# Usual code folders: ~/code ~/src ~/dev ~/projects ~/work ~/Developer ~/repos
#   ~/git ~/GitHub ~/workspace ~/Documents/GitHub. If none exist, it searches ~
#   (skipping Library, caches and dependency folders).
#
# Exit codes: 0 nothing at risk | 1 could not run, or could not search everywhere | 3 findings to review
#
# shellcheck disable=SC2088  # "~" in messages is display text
set -o pipefail

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

DEPTH=5
ROOTS=()
usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --root)  shift; [ -n "${1:-}" ] && ROOTS+=("$1") ;;
    --depth) shift; DEPTH="${1:-5}" ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
case "$DEPTH" in ''|*[!0-9]*) echo "--depth needs a number" >&2; exit 2 ;; esac

# shellcheck source=common.sh
. "$LIB_DIR/common.sh"

install_traps

# Never take a lock or refresh the index: this must not change a repository.
export GIT_OPTIONAL_LOCKS=0

SECRET_NAMES='(^|/)(\.env(\.[A-Za-z0-9_.-]+)?|\.envrc|\.npmrc|\.pypirc|\.netrc|local\.properties|terraform\.tfvars|[A-Za-z0-9_.-]+\.tfvars|[A-Za-z0-9_.-]+\.(pem|p12|pfx|key|jks|keystore)|id_(rsa|dsa|ecdsa|ed25519)|credentials(\.json)?|service-account[A-Za-z0-9_.-]*\.json|secrets?\.(json|ya?ml|toml))$'

# Folders of third-party code inside a repository. Their files are not yours, so they
# are not reported as local-only credentials.
DEPENDENCY_DIRS='(^|/)(node_modules|vendor|Pods|bower_components|site-packages|venv|\.venv|\.tox|\.terraform|\.cache|\.gradle)/'

# ----------------------------------------------------------------------------
# Git work that exists only here
# ----------------------------------------------------------------------------
default_roots() {
  local d found=0
  for d in "$HOME/code" "$HOME/src" "$HOME/dev" "$HOME/projects" "$HOME/work" "$HOME/Developer" \
           "$HOME/repos" "$HOME/git" "$HOME/GitHub" "$HOME/workspace" "$HOME/Documents/GitHub"; do
    [ -d "$d" ] && { printf '%s\n' "$d"; found=1; }
  done
  [ "$found" = "1" ] || printf '%s\n' "$HOME"
}

# find_repos ERRFILE ROOT... -> one repository folder per line, unique. What find could
# not read is appended to ERRFILE: after an error its results are not complete, and a
# repository in a folder it could not enter is simply missing from them.
find_repos() {
  local err="$1" r; shift
  for r in "$@"; do
    [ -d "$r" ] || continue
    # -H: a root that is a link (~/code kept on another disk) is searched where it
    # points; links inside it are still not followed.
    find -H "$r" -maxdepth "$DEPTH" \
      \( -name node_modules -o -name Library -o -name .Trash -o -name .cache -o -name .cargo \
         -o -name .rustup -o -name .nvm -o -name .pyenv -o -name .rbenv -o -name .npm -o -name .gem \
         -o -name .oh-my-zsh -o -name Pods -o -name vendor -o -name .terraform -o -name venv -o -name .venv \) -prune \
      -o -name .git \( -type d -o -type f \) -print 2>>"$err" \
      || printf 'find: %s: the search did not finish\n' "$r" >> "$err"
  done | sed 's#/\.git$##' | LC_ALL=C sort -u
}

# audit_repo DIR -> prints findings, one per line (nothing when the repo is safe).
audit_repo() {
  local repo="$1" n b c ref secrets tags st
  # Explicit flags, because the repository's or the user's git config may hide work
  # from plain `git status`: status.showUntrackedFiles=no drops untracked files and
  # submodule.<name>.ignore drops a submodule's changes. A status that fails is
  # reported; it is never counted as "nothing uncommitted".
  if st="$(git -C "$repo" status --porcelain --untracked-files=normal --ignore-submodules=none 2>/dev/null)"; then
    n="$(printf '%s' "$st" | grep -c .)"
    [ "${n:-0}" -gt 0 ] && echo "$n uncommitted file(s)"
  else
    echo "uncommitted changes: could not be checked"
  fi

  if [ -z "$(git -C "$repo" remote 2>/dev/null)" ]; then
    echo "no remote at all: this repository exists only on this Mac"
  fi

  # Commits reachable from a local branch but from no remote branch. Full ref names
  # are used end to end: a short name can be ambiguous (a branch and a tag that are
  # both called "release" shorten to "heads/release"). A check that fails is reported;
  # it is never counted as "nothing to push".
  git -C "$repo" for-each-ref --format='%(refname)' refs/heads 2>/dev/null | while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    b="${ref#refs/heads/}"
    if ! c="$(git -C "$repo" rev-list --count "$ref" --not --remotes 2>/dev/null)"; then
      echo "branch '$b': could not be checked"
      continue
    fi
    [ "${c:-0}" -gt 0 ] && echo "branch '$b': $c commit(s) that are on no remote"
  done

  # Commits made on a detached HEAD belong to no branch, so the loop above misses them.
  if ! git -C "$repo" symbolic-ref -q HEAD >/dev/null 2>&1; then
    if c="$(git -C "$repo" rev-list --count HEAD --not --remotes --branches 2>/dev/null)"; then
      [ "${c:-0}" -gt 0 ] && echo "detached HEAD: $c commit(s) that are on no remote and on no branch"
    else
      echo "detached HEAD: could not be checked"
    fi
  fi

  # Commits that only a local tag keeps (work tagged, then left behind on a detached
  # HEAD). Tags have no remote-tracking copy, so a tag pushed with `git push --tags`
  # looks the same from here; the finding says so. One rev-list covers every tag, and
  # tags are only named one by one when something was found.
  if c="$(git -C "$repo" rev-list --count --tags --not --remotes --branches 2>/dev/null)"; then
    if [ "${c:-0}" -gt 0 ]; then
      tags="$(git -C "$repo" for-each-ref --format='%(refname)' refs/tags 2>/dev/null | while IFS= read -r ref; do
          n="$(git -C "$repo" rev-list --count "$ref" --not --remotes --branches 2>/dev/null)" || continue
          [ "${n:-0}" -gt 0 ] && printf '%s\n' "${ref#refs/tags/}"
        done | head -5 | paste -sd, - | sed 's/,/, /g')"
      echo "$c commit(s) that only a tag keeps (on no remote branch and no local branch): ${tags:-?}; safe only if those tags were pushed"
    fi
  else
    echo "tags: could not be checked"
  fi

  n="$(git -C "$repo" stash list 2>/dev/null | wc -l | tr -d ' ')"
  [ "${n:-0}" -gt 0 ] && echo "$n stash(es) (stashes are never pushed)"

  # Every ignored file is listed (no --directory), so a credential inside an ignored
  # folder such as private/.env is seen. Dependency folders are skipped: they hold
  # thousands of files with names like .env.example that are not yours. -z gives the
  # raw path: without it git quotes and escapes non-ASCII names ("\351\205\215/.env"),
  # and the trailing quote would hide the file name from the pattern.
  secrets="$(git -C "$repo" ls-files -z --others --ignored --exclude-standard 2>/dev/null | tr '\0' '\n' \
    | grep -vE "$DEPENDENCY_DIRS" | grep -E "$SECRET_NAMES" | head -6 | paste -sd, - | sed 's/,/, /g')"
  [ -n "$secrets" ] && echo "git-ignored files that look like secrets (so on no remote): $secrets"
  return 0
}

audit_git() {
  section "Git work that exists only on this Mac"
  local roots=() r repos repo findings total=0 risky=0 line first tmp err n
  if [ "${#ROOTS[@]}" -gt 0 ]; then
    for r in "${ROOTS[@]}"; do
      if [ -d "$r" ]; then roots+=("$r")
      else check_fail "--root $r is not a folder, so nothing there was checked"; fi
    done
  fi
  while IFS= read -r r; do [ -n "$r" ] && roots+=("$r"); done < <(default_roots)
  if ! has_cmd git; then
    check_warn "git is not installed, so repositories could not be checked"
    return
  fi
  if ! make_private_tmp tmp audit; then
    check_fail "could not create a temporary folder, so repositories were not checked"
    return
  fi
  err="$tmp/find-errors"; : > "$err"
  repos="$(find_repos "$err" "${roots[@]}")"
  if [ -s "$err" ]; then
    check_fail "could not search everywhere for repositories, so some may not have been checked:"
    while IFS= read -r line; do check_info "- ${line#find: }"; done < <(LC_ALL=C sort -u "$err" | head -n 5)
    n="$(LC_ALL=C sort -u "$err" | wc -l | tr -d ' ')"
    [ "$n" -gt 5 ] && check_info "- and $((n - 5)) more"
    check_info "Fix those folders' permissions (or give your terminal Full Disk Access in"
    check_info "System Settings > Privacy & Security), then run audit again before you wipe this Mac."
  fi
  if [ -z "$repos" ]; then
    check_info "no git repositories found under: ${roots[*]}"
    check_info "if your code lives elsewhere: migrate audit --root /path/to/it"
    return
  fi
  while IFS= read -r repo; do
    [ -n "$repo" ] || continue
    total=$((total + 1))
    findings="$(audit_repo "$repo")"
    if [ -n "$findings" ]; then
      risky=$((risky + 1))
      first=1
      while IFS= read -r line; do
        if [ "$first" = "1" ]; then check_warn "$(tilde "$repo")"; first=0; fi
        check_info "- $line"
      done <<EOF
$findings
EOF
    fi
  done <<EOF
$repos
EOF
  if [ "$risky" -eq 0 ]; then
    check_pass "all $total repositories are fully pushed, with nothing ignored that looks secret"
  else
    check_info ""
    check_info "$risky of $total repositories have work that exists only on this Mac."
    check_info "Before you wipe it: commit and push (or 'git bundle' repos with no remote), and"
    check_info "copy each secret-looking file to your password manager or the encrypted bundle"
    check_info "(list them in \$MIGRATION_DATA/secrets-extra-paths.txt and run capture)."
  fi
}

# ----------------------------------------------------------------------------
# Apps that Homebrew does not own
# ----------------------------------------------------------------------------
app_bundle_id() {
  local plist="$1/Contents/Info.plist"
  [ -f "$plist" ] || return 0
  if has_cmd plutil; then
    plutil -extract CFBundleIdentifier raw -o - "$plist" 2>/dev/null
  else
    grep -A1 '<key>CFBundleIdentifier</key>' "$plist" 2>/dev/null | sed -n 's#.*<string>\(.*\)</string>.*#\1#p' | head -1
  fi
}

audit_apps() {
  section "Apps Homebrew does not manage"
  local dirs d app name id caskroom casks mas=0 manual=0 cask=0 list=""
  dirs="${MIGRATE_APP_DIRS:-/Applications:$HOME/Applications}"
  casks=""
  if has_cmd brew; then
    caskroom="$(brew --caskroom 2>/dev/null)"
    if [ -n "$caskroom" ] && [ -d "$caskroom" ]; then
      casks="$(find "$caskroom" -maxdepth 3 -name '*.app' 2>/dev/null | sed 's#.*/##')"
    fi
  fi
  local old_ifs="$IFS"; IFS=':'
  # shellcheck disable=SC2086
  set -- $dirs
  IFS="$old_ifs"
  for d in "$@"; do
    [ -d "$d" ] || continue
    for app in "$d"/*.app; do
      [ -d "$app" ] || continue
      name="$(basename "$app")"
      id="$(app_bundle_id "$app")"
      case "$id" in com.apple.*) continue ;; esac
      if [ -d "$app/Contents/_MASReceipt" ]; then mas=$((mas + 1)); continue; fi
      if printf '%s\n' "$casks" | grep -qxF "$name"; then cask=$((cask + 1)); continue; fi
      manual=$((manual + 1))
      list="$list${list:+, }${name%.app}"
    done
  done
  check_info "$cask app(s) are Homebrew casks: the Brewfile reinstalls them"
  check_info "$mas app(s) came from the Mac App Store: sign in to the App Store on the new Mac and re-download (or use mas)"
  if [ "$manual" -gt 0 ]; then
    check_warn "$manual app(s) were installed by hand and are in no Brewfile: $list"
    check_info "- check 'brew search <name>' for a cask; otherwise download them again, and keep their license keys"
  else
    check_pass "no hand-installed apps"
  fi
}

# ----------------------------------------------------------------------------
# Things that run or live on this Mac outside the capture
# ----------------------------------------------------------------------------
audit_background() {
  section "Background jobs, containers and history"
  local f n label labels="" cnt=0 sock

  for f in "$HOME"/Library/LaunchAgents/*.plist; do
    [ -f "$f" ] || continue
    label="$(basename "$f" .plist)"
    case "$label" in com.apple.*) continue ;; esac
    cnt=$((cnt + 1)); labels="$labels${labels:+, }$label"
  done
  if [ "$cnt" -gt 0 ]; then
    check_warn "$cnt personal launch agent(s) that capture does not move: $labels"
    check_info "- copy the .plist files from ~/Library/LaunchAgents, or list them in capture-extra-paths.txt"
  else
    check_pass "no personal launch agents"
  fi

  if has_cmd crontab && n="$(crontab -l 2>/dev/null | grep -cvE '^[[:space:]]*(#|$)')" && [ "${n:-0}" -gt 0 ]; then
    check_warn "$n crontab line(s). Capture saves them as a reference (manifest/crontab.txt) but does not reinstall them"
  else
    check_pass "no crontab entries"
  fi

  for sock in "$HOME/.docker/run/docker.sock" /var/run/docker.sock; do
    if [ -S "$sock" ] && has_cmd docker; then
      n="$(docker volume ls -q 2>/dev/null | wc -l | tr -d ' ')"
      if [ "${n:-0}" -gt 0 ]; then
        check_warn "$n Docker volume(s) (databases and data stay on this Mac): export them with 'docker run --rm -v VOL:/d -v \$PWD:/o alpine tar czf /o/VOL.tgz -C /d .'"
      else
        check_pass "no Docker volumes"
      fi
      break
    fi
  done

  for f in .zsh_history .bash_history; do
    [ -s "$HOME/$f" ] && { check_info "~/$f is not migrated on purpose (it often contains pasted secrets). Copy it by hand if you want it."; }
  done
}

# ----------------------------------------------------------------------------
# What no tool can move
# ----------------------------------------------------------------------------
audit_manual() {
  section "Only you can move these"
  check_info "- Keychain passwords and passkeys: turn on iCloud Keychain, or use a password manager"
  check_info "- Authenticator apps and hardware keys: add the new Mac as a second factor before wiping"
  check_info "- Licenses and activation keys for hand-installed apps"
  check_info "- VPN profiles and certificates installed through Settings"
  check_info "- Files outside your code folders (Documents, Desktop, Downloads): iCloud Drive, rsync, or Migration Assistant"
  check_info "- Local databases (Postgres, MySQL, SQLite files) and anything in Docker volumes"
}

main() {
  section "Auditing this Mac (read-only)"
  check_info "Looking for work and settings that a plain capture would not save."
  audit_git
  audit_apps
  audit_background
  audit_manual

  section "Result"
  log "  $CHK_WARN thing(s) to deal with before you wipe this Mac"
  if [ "$CHK_FAIL" -gt 0 ]; then
    log "The audit could not check everything (see [FAIL] above). Fix that and run 'migrate audit' again before you wipe this Mac."
  elif [ "$CHK_WARN" -gt 0 ]; then
    log "Fix what you can, run 'migrate audit' again, then 'migrate capture'."
  else
    log "Nothing at risk was found. Next: migrate capture"
  fi
  checks_code
  exit $?
}

main
