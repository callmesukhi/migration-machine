#!/usr/bin/env bash
#
# capture.sh - Export Mac configuration for migration to a new machine.
#
# RUN THIS ON YOUR OLD MAC.
#
# It reads your Mac and writes a "data folder" (payload/, manifest/, secrets/,
# logs/) that you carry to the new Mac. It never changes your old Mac.
#
# How it keeps things safe and honest:
#   - Everything is staged in a private temp folder first. Nothing is written to
#     the data folder (which may sync to the cloud) until the whole run is done.
#   - Every text file is scanned for credentials. A file that looks like it holds
#     a token, password or private key is NOT stored in plaintext: it is moved
#     into the AES-256 encrypted bundle instead (or left behind with a warning).
#   - The encrypted bundle is re-opened and compared with what went in before the
#     run is allowed to say it worked.
#   - Ctrl-C, kill, or any error removes the staging folder and detaches mounts.
#   - It reports what it skipped (coverage) so nothing is silently forgotten.
#   - The exit code tells the truth: 0 ok, 1 failed, 3 finished with warnings.
#
# macOS bash 3.2 compatible (no associative arrays, no mapfile).
#
# Usage:
#   migrate capture                       # usual backup plus saved scan choices
#   migrate capture --home                # also include supported local home files
#   migrate --data NEW_DIR capture --selected  # encrypt chosen files, developer settings and skills
#   CAPTURE_SECRETS=0 migrate capture     # skip the encrypted secrets bundle (and your repositories' work)
#   CAPTURE_SCAN=0 migrate capture        # skip the credential scan (not advised)
#   CAPTURE_REPOS=0 migrate capture       # do not carry your git repositories
#   CAPTURE_REPOS_FULL=1 migrate capture  # carry their whole history, not only what their remote lacks
#
# Git repositories in the usual code folders (~/code, ~/src, ~/Developer, ... as listed
# by 'migrate audit --help') are cloned again on the new Mac, and what only this Mac has
# (unpushed commits, local branches, stashes, uncommitted changes, git-ignored .env
# files) travels in the encrypted bundle.
#
# Extra paths to capture (one per line, ~ allowed, must be inside your home):
#   $MIGRATION_DATA/capture-extra-paths.txt    plain files and folders
#   $MIGRATION_DATA/secrets-extra-paths.txt    goes into the encrypted bundle
#   $MIGRATION_DATA/repo-roots.txt             more folders to look for git repositories in
#
# shellcheck disable=SC2088  # '~' in strings is display text or a user-supplied path prefix
set -o pipefail
umask 077

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ----------------------------------------------------------------------------
# Config toggles (override by exporting before running, e.g. CAPTURE_BROWSER=0)
# ----------------------------------------------------------------------------
: "${CAPTURE_DEV:=1}"        # shell, git, homebrew, editors, language tools
: "${CAPTURE_APPS:=1}"       # third-party app preferences
: "${CAPTURE_MACOS:=1}"      # macOS system defaults
: "${CAPTURE_BROWSER:=1}"    # browser bookmarks + extension inventory
: "${CAPTURE_SECRETS:=1}"    # encrypted secrets bundle
: "${CAPTURE_SCAN:=1}"       # credential scan of everything stored in plaintext
: "${CAPTURE_REPOS:=1}"      # git repositories (needs the encrypted bundle)
: "${CAPTURE_REPOS_DEPTH:=5}" # how deep to look for repositories in each folder

: "${MIGRATION_DATA:=$HOME/migration-data}"
BASE="$MIGRATION_DATA"
SELECTED=0
WHOLE=0
case "${1:-}" in
  --selected) SELECTED=1; shift ;;
  --home) WHOLE=1; shift ;;
  --help|-h) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
esac
if [ "$#" -ne 0 ]; then echo "Unknown capture argument: $1" >&2; exit 2; fi
if [ "$WHOLE" = 1 ] && { [ "$CAPTURE_SECRETS" != 1 ] || ! command -v hdiutil >/dev/null; }; then
  echo "Home capture requires macOS and an encrypted bundle (CAPTURE_SECRETS=1)." >&2; exit 2
fi
if [ "$SELECTED" = 1 ]; then
  if [ "$CAPTURE_SECRETS" != 1 ] || ! command -v hdiutil >/dev/null; then
    echo "Selected capture requires macOS and an encrypted bundle (CAPTURE_SECRETS=1)." >&2; exit 2
  fi
  if ! mkdir -m 700 "$BASE" 2>/dev/null; then
    echo "Use --data with a new folder for selected files, separate from your usual capture." >&2; exit 2
  fi
elif [ -f "$BASE/manifest/selected-files" ]; then
  echo "This folder holds selected files. Use send --skip-capture or choose another --data folder." >&2; exit 2
fi
SECRETS_DIR="$BASE/secrets"
LOGS="$BASE/logs"
STAMP="$(date +%Y%m%d-%H%M%S)"
LOG="$LOGS/capture-$STAMP.log"

mkdir -p "$BASE" "$LOGS" || { echo "ERROR: cannot create $BASE" >&2; exit 1; }

# shellcheck source=common.sh
. "$LIB_DIR/common.sh"
# shellcheck source=scan.sh
. "$LIB_DIR/scan.sh"
# shellcheck source=integrity.sh
. "$LIB_DIR/integrity.sh"
# shellcheck source=repos.sh
. "$LIB_DIR/repos.sh"
# shellcheck source=checklist.sh
. "$LIB_DIR/checklist.sh"

install_traps

case "$CAPTURE_REPOS_DEPTH" in ''|*[!0-9]*) fail "CAPTURE_REPOS_DEPTH must be a number"; exit "$EXIT_USAGE" ;; esac

# Quiet, predictable Homebrew: no surprise self-update in the middle of a capture.
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_ENV_HINTS=1

# Everything is built in a private staging folder, then published at the end.
STAGE=""
make_private_tmp STAGE migcap || { echo "ERROR: cannot create a private staging folder" >&2; exit 1; }
S_PAYLOAD="$STAGE/payload"
S_MANIFEST="$STAGE/manifest"
S_SECRETS="$STAGE/secrets-in"
MAP="$STAGE/map.tsv"          # staged path -> original path, to place withheld files
WITHHELD="$STAGE/withheld.txt"
mkdir -p "$S_PAYLOAD" "$S_MANIFEST/macos-defaults" "$S_MANIFEST/toolchains" "$S_SECRETS"
: > "$MAP"
: > "$WITHHELD"

N_FILES=0
N_SECRET_ITEMS=0
N_WITHHELD=0
N_REPOS=0                  # repositories the bundle rebuilds
N_REPOS_WORK=0             # ...of which hold work their remote does not have
REPO_STAGE="$S_SECRETS/.migration-machine/repos"
BUNDLE_STATE="none"        # none | ok | failed
CAPTURED_TOP=" "           # top-level dotfiles we capture (for the coverage report)

# Paths that go straight into the encrypted bundle (relative to $HOME).
SECRET_PATHS=".ssh .gnupg .aws .config/gh/hosts.yml .npmrc .netrc .git-credentials .docker/config.json .kube/config .pypirc .config/gcloud .terraformrc"

# ----------------------------------------------------------------------------
# Copy helpers (everything lands in the staging folder, never in the data folder)
# ----------------------------------------------------------------------------
note_map() { printf '%s\t%s\n' "$1" "$2" >> "$MAP"; }

# A move owns its entire subtree just like a skip. Nested exceptions are
# handled by stage-selected, never by a second plaintext or secrets copy.
CHOICE_PATHS=()
chosen_path() {
  local p parent
  for p in "${CHOICE_PATHS[@]}"; do
    case "$1/" in "$p/"*) return 0 ;; esac
    # On case-insensitive volumes a typed path can have a different spelling.
    if [ -e "$p" ]; then
      parent="$1"
      while [ "$parent" != "$HOME" ] && [ "$parent" != "${parent%/*}" ]; do
        if [ "$parent" -ef "$p" ]; then return 0; fi
        parent="${parent%/*}"
      done
    fi
  done
  return 1
}

choice_excludes() {
  local p suffix parent
  CHOICE_ARGS=()
  for p in "${CHOICE_PATHS[@]}"; do
    case "$p" in "$1"/*) ;; *)
      parent="${p%/*}"
      while [ "$parent" != "$HOME" ] && [ "$parent" != "${parent%/*}" ]; do
        if [ "$parent" -ef "$1" ]; then
          fail "scan choice $(tilde "$p") uses a different spelling or link for $(tilde "$1"); reset it and use the exact path"
          exit "$EXIT_USAGE"
        fi
        parent="${parent%/*}"
      done
      continue ;;
    esac
    suffix="${p#"$1"/}"
    case "$suffix" in
      *'*'*|*'?'*|*'['*|*'\'*) fail "cannot safely filter the literal path $(tilde "$p"); choose its parent instead"; exit "$EXIT_USAGE" ;;
    esac
    CHOICE_ARGS+=(--exclude "/$suffix")
  done
}

# Check the result too: rsync's pattern matching can be case-sensitive even
# when the underlying volume is not.
check_excludes() {
  local arg parent
  for arg in "${CHOICE_ARGS[@]}"; do
    [ "$arg" = --exclude ] && continue
    if [ -e "$1$arg" ] || [ -L "$1$arg" ]; then
      fail "a scan exclusion was not applied; check the exact spelling of $arg"
      exit "$EXIT_FAIL"
    fi
    # Ordinary copies can include repositories outside the Git search roots.
    # Check the staged ancestors so an explicitly excluded .git stays allowed.
    parent="$1$arg"
    while [ "$parent" != "$1" ]; do
      parent="${parent%/*}"
      if [ -e "$parent/.git" ] || [ -L "$parent/.git" ]; then
        fail "git history in $(tilde "$2${parent#"$1"}") may contain excluded files; skip the entire repository or its .git directory"
        exit "$EXIT_USAGE"
      fi
    done
  done
}

# Copy one file into payload/<rel>/. Skips if missing.
copy_file() {
  local src="$1" rel="$2"
  chosen_path "$src" && return 0
  [ -e "$src" ] || return 0
  local destdir="$S_PAYLOAD/$rel"
  mkdir -p "$destdir"
  if cp -p "$src" "$destdir"/ 2>>"$LOG"; then
    note_map "payload/$rel/$(basename "$src")" "$src"
    N_FILES=$((N_FILES + 1))
    log "  + $(tilde "$src")"
  else
    warn "could not copy $(tilde "$src")"
  fi
}

# Copy a directory into payload/<rel>/<name>/. Extra args are rsync excludes.
copy_dir() {
  local src="$1" rel="$2"; shift 2
  chosen_path "$src" && return 0
  [ -d "$src" ] || return 0
  choice_excludes "$src"
  local base destdir ex n ok=0
  base="$(basename "$src")"
  destdir="$S_PAYLOAD/$rel/$base"
  mkdir -p "$destdir"
  if has_cmd rsync; then
    local exargs=()
    for ex in "$@"; do exargs+=( --exclude "$ex" ); done
    if rsync -a "${CHOICE_ARGS[@]}" ${exargs[@]+"${exargs[@]}"} "$src"/ "$destdir"/ 2>>"$LOG"; then ok=1; fi
  fi
  if [ "$ok" -eq 0 ]; then
    if [ "${#CHOICE_ARGS[@]}" -gt 0 ]; then
      fail "cannot apply scan choices under $(tilde "$src"); refusing an unfiltered copy"
      exit "$EXIT_FAIL"
    fi
    cp -pR "$src"/. "$destdir"/ 2>>"$LOG" && ok=1
  fi
  if [ "$ok" -eq 1 ]; then
    check_excludes "$destdir" "$src"
    note_map "payload/$rel/$base" "$src"
    n="$(find "$destdir" -type f 2>/dev/null | wc -l | tr -d ' ')"
    N_FILES=$((N_FILES + n))
    log "  + $(tilde "$src")/  ($n files)"
  else
    warn "could not copy $(tilde "$src")/"
  fi
}

# Resolve a user-supplied path: expand ~, require it to be inside $HOME and free
# of "..". Prints the absolute path, or returns 1 (with a warning).
resolve_home_path() {
  local p="$1"
  case "$p" in "~") p="$HOME" ;; "~/"*) p="$HOME/${p#\~/}" ;; esac
  case "$p" in
    *"/../"*|*"/..") warn "ignoring '$1': '..' is not allowed"; return 1 ;;
    "$HOME"/*) printf '%s\n' "$p" ;;
    *) warn "ignoring '$1': it must be inside your home folder ($HOME)"; return 1 ;;
  esac
}

# Capture a path (inside $HOME) as an "extra": it is restored to the same place.
capture_extra() {
  local src="$1" rel dir
  [ -e "$src" ] || return 0
  rel="$(home_rel "$src")"
  dir="$(dirname "$rel")"
  [ "$dir" = "." ] && dir=""
  if [ -d "$src" ]; then
    copy_dir "$src" "extra${dir:+/$dir}" "*cache*" "*Cache*" "*.log" "*.sock"
  else
    copy_file "$src" "extra${dir:+/$dir}"
  fi
}

# Paths are staged parents first (stage_all_secrets sorts them), so a path inside one
# already staged is either in that copy already, or a link there, which is replaced
# by what it points to.
stage_secret() {
  local src="$1" rel dest err other lnk
  chosen_path "$src" && return 0
  [ -e "$src" ] || [ -L "$src" ] || return 0
  rel="$(home_rel "$src")"
  dest="$S_SECRETS/$rel"
  if lnk="$(link_above "$S_SECRETS" "$dest")"; then
    warn "~/$rel was not staged: ~/$lnk is a link and stays one in the bundle. To carry it, list ~/$lnk in secrets-extra-paths.txt."
    return 0
  fi
  if [ -L "$dest" ]; then
    rm -f "$dest"
  elif [ -e "$dest" ]; then
    log "  ~/$rel is already staged with its folder"
    return 0
  fi
  mkdir -p "$(dirname "$dest")"
  err="$STAGE/cp.err"
  choice_excludes "$src"
  if [ "${#CHOICE_ARGS[@]}" -gt 0 ] && [ -d "$src" ]; then
    if ! rsync -a "${CHOICE_ARGS[@]}" "$src/" "$dest/" 2>>"$LOG"; then
      fail "cannot apply scan choices to encrypted files under ~/$rel"
      exit "$EXIT_FAIL"
    fi
    check_excludes "$dest" "$src"
    return 0
  fi
  # -H follows the path itself when it is a link (a ~/.ssh kept in a dotfiles folder),
  # as the plaintext copy does: the keys are staged, not a link back into this Mac's
  # live folder, which a later write into the staging copy would go through.
  if cp -pRH "$src" "$dest" 2>"$err"; then
    log "  staged ~/$rel$([ -L "$src" ] && echo ' (from where its link points)')"
  else
    # Sockets (ssh ControlMaster, agent) cannot be copied and do not need to be.
    other="$(grep -viE 'socket|named pipe|fifo' "$err" 2>/dev/null | head -3)"
    if [ -n "$other" ]; then
      warn "could not fully stage ~/$rel: $other"
    else
      log "  staged ~/$rel (sockets skipped)"
    fi
  fi
}

# ----------------------------------------------------------------------------
# DEV TOOLCHAIN
# ----------------------------------------------------------------------------
DOTFILES=".zshrc .zprofile .zshenv .zlogin .bashrc .bash_profile .profile .inputrc
  .aliases .functions .exports .path .extra
  .gitconfig .gitignore_global .gitattributes .git-commit-template
  .vimrc .ideavimrc .tmux.conf .curlrc .wgetrc .editorconfig
  .tool-versions .asdfrc .nvmrc .ruby-version .python-version
  .digrc .screenrc .hushlogin .p10k.zsh .zpreztorc"

CONFIG_ALLOW="nvim karabiner alacritty kitty wezterm starship.toml tmux
  bat ripgrep gh lazygit lsd btop neofetch fastfetch zellij
  helix atuin direnv k9s warp espanso raycast
  git zed ghostty fish mise yazi aerospace zsh nushell lazydocker skhd yabai sketchybar iterm2"

# Write stdin to a file only when it has content (sorted, de-duplicated).
write_list() {
  local out="$1" tmp
  tmp="$(LC_ALL=C sort -u | sed '/^[[:space:]]*$/d')"
  if [ -n "$tmp" ]; then
    printf '%s\n' "$tmp" > "$out"
    return 0
  fi
  return 1
}

capture_brewfile() {
  local out="$S_MANIFEST/Brewfile" parts rc=0
  if ! has_cmd brew; then
    log "  Homebrew not found; no package list captured (nothing to capture)"
    return 0
  fi
  # No --describe: Homebrew 4.x+ rejects that flag outright, which used to leave
  # the Brewfile missing while the run still said "Done".
  if brew bundle dump --force --file="$out" >>"$LOG" 2>&1 && [ -f "$out" ]; then
    log "  + Brewfile ($(grep -cE '^(tap|brew|cask|mas|vscode|whalebrew) ' "$out") entries)"
  else
    warn "brew bundle dump failed; building a fallback Brewfile from brew tap / leaves / casks"
    rm -f "$out"
    parts="$STAGE/brew-parts"
    : > "$parts"
    brew tap 2>>"$LOG" | awk 'NF {printf "tap \"%s\"\n", $1}' >> "$parts" || rc=1
    brew leaves 2>>"$LOG" | awk 'NF {printf "brew \"%s\"\n", $1}' >> "$parts" || rc=1
    brew list --cask 2>>"$LOG" | awk 'NF {printf "cask \"%s\"\n", $1}' >> "$parts" || rc=1
    if [ "$rc" -eq 0 ]; then
      mv "$parts" "$out"
      log "  + fallback Brewfile ($(grep -c . "$out") entries; Mac App Store apps are not in it)"
    else
      rm -f "$parts"
      fail "package list NOT captured: brew bundle dump failed and the fallback failed too (see $LOG)"
    fi
  fi
  # shellcheck source=brew-apps.sh
  . "$LIB_DIR/brew-apps.sh"
  record_brew_apps "$out" || exit "$EXIT_FAIL"
  brew list --versions > "$S_MANIFEST/brew-list-versions.txt" 2>>"$LOG"
  brew --version > "$S_MANIFEST/brew-version.txt" 2>>"$LOG"
}

# Machine-readable lists the restore reads back to reinstall language tooling.
capture_toolchains() {
  local t="$S_MANIFEST/toolchains" nvmdir v
  log "Language toolchains (read back by restore)"

  # nvm is a shell function, not a command, so look at its folder instead.
  nvmdir="${NVM_DIR:-$HOME/.nvm}"
  if [ -d "$nvmdir/versions/node" ]; then
    for v in "$nvmdir"/versions/node/v*; do
      [ -d "$v" ] && basename "$v" | sed 's/^v//'
    done | write_list "$t/nvm-node.txt" && log "  + nvm node versions"
    if [ -f "$nvmdir/alias/default" ]; then
      tr -d '[:space:]' < "$nvmdir/alias/default" | sed 's/^v//' > "$t/nvm-default.txt"
    fi
  fi
  if has_cmd pyenv; then
    pyenv versions --bare 2>>"$LOG" | grep -v '/' | grep -vx 'system' | write_list "$t/pyenv.txt" \
      && log "  + pyenv versions"
  fi
  if has_cmd rbenv; then
    rbenv versions --bare 2>>"$LOG" | grep -vx 'system' | write_list "$t/rbenv.txt" \
      && log "  + rbenv versions"
  fi
  if has_cmd npm; then
    npm_read ls -g --depth=0 --parseable 2>>"$LOG" | grep '/node_modules/' \
      | sed 's#.*/node_modules/##' | grep -vE '^(npm|corepack)$' | write_list "$t/npm-global.txt" \
      && log "  + npm global packages"
  fi
  if has_cmd pipx; then
    pipx list --short 2>>"$LOG" | awk 'NF {print $1}' | write_list "$t/pipx.txt" && log "  + pipx packages"
  fi
  if has_cmd cargo; then
    cargo install --list 2>>"$LOG" | awk '/^[^ ]/ {print $1}' | write_list "$t/cargo.txt" \
      && log "  + cargo installs"
  fi
  if has_cmd asdf; then
    asdf plugin list 2>>"$LOG" | write_list "$t/asdf-plugins.txt" && log "  + asdf plugins"
  fi
  rmdir "$t" 2>/dev/null
  return 0
}

# Capture a VS Code-family editor's user settings + extension list.
capture_editor() {
  local cli="$1" appdir="$2"
  local userdir="$HOME/Library/Application Support/$appdir/User"
  if [ -d "$userdir" ]; then
    copy_file "$userdir/settings.json"    "editors/$appdir"
    copy_file "$userdir/keybindings.json" "editors/$appdir"
    copy_dir  "$userdir/snippets"         "editors/$appdir"
  fi
  if has_cmd "$cli"; then
    if "$cli" --list-extensions > "$S_MANIFEST/$cli-extensions.txt" 2>>"$LOG"; then
      log "  + $cli extension list ($(grep -c . "$S_MANIFEST/$cli-extensions.txt") extensions)"
    else
      rm -f "$S_MANIFEST/$cli-extensions.txt"
      warn "$cli --list-extensions failed; extensions not captured"
    fi
  fi
}

# Editor and IDE settings that are plain files and safe to carry.
capture_builtin_extras() {
  local p jb prod d
  log "Editor and tool settings"
  d="$HOME/Library/Developer/Xcode/UserData"
  for p in KeyBindings CodeSnippets FontAndColorThemes IDETemplateMacros.plist; do
    capture_extra "$d/$p"
  done
  jb="$HOME/Library/Application Support/JetBrains"
  if [ -d "$jb" ]; then
    for prod in "$jb"/*/; do
      [ -d "$prod" ] || continue
      prod="${prod%/}"
      for p in options keymaps codestyles templates fileTemplates colors inspection; do
        capture_extra "$prod/$p"
      done
    done
  fi
  capture_extra "$HOME/.cargo/config.toml"
  capture_extra "$HOME/.gradle/gradle.properties"
  capture_extra "$HOME/.m2/settings.xml"
  CAPTURED_TOP="$CAPTURED_TOP.cargo .gradle .m2 "

  if [ -f "$BASE/capture-extra-paths.txt" ]; then
    local line abs
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in ""|\#*) continue ;; esac
      abs="$(resolve_home_path "$line")" || continue
      if [ -e "$abs" ]; then capture_extra "$abs"; else warn "capture-extra-paths.txt: $line does not exist"; fi
    done < "$BASE/capture-extra-paths.txt"
  fi
}

capture_dev() {
  section "Dev toolchain"

  log "Shell + core dotfiles"
  local f c
  for f in $DOTFILES; do
    CAPTURED_TOP="$CAPTURED_TOP$f "
    copy_file "$HOME/$f" "dotfiles"
  done

  log "SSH config (keys go in the encrypted bundle)"
  copy_file "$HOME/.ssh/config" "dotfiles/ssh"
  copy_file "$HOME/.ssh/known_hosts" "dotfiles/ssh"

  log "Config dirs under ~/.config (allowlist of tool configs)"
  for c in $CONFIG_ALLOW; do
    if [ -d "$HOME/.config/$c" ]; then
      copy_dir "$HOME/.config/$c" "config" "*cache*" "*Cache*" "*.log" "*.sock" "hosts.yml"
    elif [ -f "$HOME/.config/$c" ]; then
      copy_file "$HOME/.config/$c" "config"
    fi
  done

  log "Oh-My-Zsh customizations"
  copy_dir "$HOME/.oh-my-zsh/custom" "shell-frameworks" "*cache*"

  log "Homebrew bundle (formulae, casks, taps, Mac App Store apps)"
  capture_brewfile

  log "Editor settings (VS Code / Cursor / VSCodium)"
  capture_editor "code"   "Code"
  capture_editor "cursor" "Cursor"
  capture_editor "codium" "VSCodium"
  copy_dir "$HOME/Library/Application Support/Sublime Text/Packages/User" "editors/sublime" "*cache*"

  capture_builtin_extras
  capture_toolchains

  log "Reference inventories (human-readable, not auto-restored)"
  has_cmd node && node --version > "$S_MANIFEST/node-version.txt" 2>>"$LOG"
  has_cmd pipx && pipx list > "$S_MANIFEST/pipx-list.txt" 2>>"$LOG"
  has_cmd gem  && gem list > "$S_MANIFEST/gem-list.txt" 2>>"$LOG"
  crontab -l > "$S_MANIFEST/crontab.txt" 2>/dev/null && log "  + crontab"
  if [ -d "$HOME/Library/Application Support/JetBrains" ]; then
    ls "$HOME/Library/Application Support/JetBrains" > "$S_MANIFEST/jetbrains-products.txt" 2>>"$LOG"
  fi
  return 0
}

# An empty preferences domain exports as a 42-byte plist with no keys (apps that
# were never opened). plist_is_empty asks plutil whether there are any top-level
# keys; when plutil cannot read the file it falls back to that exact size. A cutoff
# with slack above 42 bytes would drop real settings: a binary plist holding one
# key such as "autohide" is only 56 bytes.
plist_is_empty() {
  local out size
  if has_cmd plutil && out="$(plutil -p "$1" 2>/dev/null)"; then
    ! printf '%s\n' "$out" | grep -qE '^  "'
    return
  fi
  size="$(wc -c < "$1" 2>/dev/null | tr -d ' ')"
  [ "${size:-0}" -le 42 ]
}

# Export a preferences domain; domains with nothing in them are dropped, not counted.
export_domain() {
  local domain="$1" out="$2"
  if [ "$domain" = NSGlobalDomain ]; then
    chosen_path "$HOME/Library/Preferences/.GlobalPreferences.plist" && return 1
  fi
  chosen_path "$HOME/Library/Preferences/$domain.plist" && return 1
  defaults export "$domain" "$out" 2>/dev/null || { rm -f "$out"; return 1; }
  if plist_is_empty "$out"; then rm -f "$out"; return 1; fi
  return 0
}

# ----------------------------------------------------------------------------
# APP PREFERENCES
# ----------------------------------------------------------------------------
capture_apps() {
  section "App preferences"

  # Curated allowlist of preference domains for common power-user apps.
  # Find a bundle id with: osascript -e 'id of app "AppName"'
  local domains="
com.googlecode.iterm2
com.knollsoft.Rectangle
com.knollsoft.Hookshot
com.crowdcafe.windowmagnet
com.runningwithcrayons.Alfred-Preferences
com.raycast.macos
com.surteesstudios.Bartender
com.if.Amphetamine
com.flexibits.fantastical2.mac
com.culturedcode.ThingsMac
net.shinyfrog.bear
com.automattic.simplenote
md.obsidian
com.tinyspeck.slackmacgap
us.zoom.xos
com.hnc.Discord
com.spotify.client
org.hammerspoon.Hammerspoon
org.pqrs.Karabiner-Elements.Settings
com.lwouis.alt-tab-macos
com.mowglii.ItsycalApp
com.apple.Terminal
com.sindresorhus.Velja
com.getcleanshot.app
com.colliderli.iina
"
  local d n=0
  for d in $domains; do
    if export_domain "$d" "$S_MANIFEST/app-prefs-$d.plist"; then
      log "  + prefs $d"
      n=$((n + 1))
    fi
  done
  log "  $n app preference domains captured (apps without saved preferences are skipped)"

  log "Per-app Application Support (config, not caches)"
  copy_dir "$HOME/Library/Application Support/Alfred" "app-support/Alfred" "*cache*" "Databases"
  copy_dir "$HOME/.hammerspoon" "app-support/hammerspoon" "*cache*"
  copy_dir "$HOME/Library/Application Support/espanso" "app-support/espanso" "*cache*"

  log "User fonts"
  copy_dir "$HOME/Library/Fonts" "fonts"

  log "Inventories so you can cherry-pick more later"
  ls -1 /Applications > "$S_MANIFEST/applications.txt" 2>/dev/null
  ls -1 "$HOME/Applications" >> "$S_MANIFEST/applications.txt" 2>/dev/null
  ls -1 "$HOME/Library/Preferences" > "$S_MANIFEST/all-preference-domains.txt" 2>/dev/null
  ls -1 "$HOME/Library/Containers" > "$S_MANIFEST/sandboxed-containers.txt" 2>/dev/null
  return 0
}

# ----------------------------------------------------------------------------
# macOS SYSTEM DEFAULTS
# ----------------------------------------------------------------------------
capture_macos() {
  section "macOS system defaults"

  local sysdomains="
NSGlobalDomain
com.apple.dock
com.apple.finder
com.apple.screencapture
com.apple.screensaver
com.apple.menuextra.clock
com.apple.controlcenter
com.apple.controlstrip
com.apple.HIToolbox
com.apple.symbolichotkeys
com.apple.universalaccess
com.apple.WindowManager
com.apple.spaces
com.apple.AppleMultitouchTrackpad
com.apple.driver.AppleBluetoothMultitouch.trackpad
com.apple.driver.AppleBluetoothMultitouch.mouse
com.apple.AppleMultitouchMouse
com.apple.keyboard
com.apple.print.PrintingPrefs
com.apple.desktopservices
com.apple.TextInputMenu
com.apple.systemuiserver
com.apple.dock.extra
"
  local d n=0
  for d in $sysdomains; do
    if export_domain "$d" "$S_MANIFEST/macos-defaults/$d.plist"; then
      n=$((n + 1))
    fi
  done
  log "  $n system preference domains captured"

  defaults domains 2>/dev/null | tr ',' '\n' | sed 's/^ *//' > "$S_MANIFEST/macos-all-domains.txt"
  {
    echo "# Captured $(date)"
    echo "computer_name: $(scutil --get ComputerName 2>/dev/null)"
    echo "host_name:     $(scutil --get LocalHostName 2>/dev/null)"
    echo "key_repeat:    $(defaults read NSGlobalDomain KeyRepeat 2>/dev/null)"
    echo "initial_repeat:$(defaults read NSGlobalDomain InitialKeyRepeat 2>/dev/null)"
  } > "$S_MANIFEST/macos-summary.txt" 2>/dev/null

  # The old Mac's own /etc/hosts entries (macOS's defaults left out), for the hosts
  # step on the new Mac, which checks each one before it changes anything.
  local hosts="${MIGRATE_TEST_SYSTEM_ROOT:-}/etc/hosts" nh
  if [ -r "$hosts" ]; then
    {
      echo "# Entries this Mac added to /etc/hosts (the macOS defaults are left out). Captured $(date)."
      awk '{ sub(/#.*/, "") }
        NF < 2 { next }
        {
          out = ""
          for (i = 2; i <= NF; i++) {
            if (($1 == "127.0.0.1" || $1 == "::1" || $1 == "fe80::1%lo0") && $i == "localhost") continue
            if ($1 == "255.255.255.255" && $i == "broadcasthost") continue
            out = out " " $i
          }
          if (out != "") print $1 out
        }' "$hosts"
    } > "$S_MANIFEST/hosts.txt"
    nh="$(grep -vc '^#' "$S_MANIFEST/hosts.txt")"
    log "  $nh /etc/hosts entr$([ "$nh" = 1 ] && echo y || echo ies) of its own captured"
  fi
  return 0
}

# ----------------------------------------------------------------------------
# BROWSERS
# ----------------------------------------------------------------------------
capture_browser() {
  section "Browser setup"
  if [ "$WHOLE" = 1 ]; then
    log "Home mode encrypts profile bookmarks and portable settings, not browser sessions."
    return 0
  fi
  log "NOTE: signing into Chrome/Arc/Firefox on the new Mac restores bookmarks,"
  log "      history and extensions more reliably than copying files. This step keeps"
  log "      bookmarks and an extension inventory as a safety net."

  local chrome="$HOME/Library/Application Support/Google/Chrome"
  if [ -d "$chrome" ]; then
    copy_file "$chrome/Default/Bookmarks" "browser/chrome/Default"
    [ -d "$chrome/Default/Extensions" ] && \
      ls -1 "$chrome/Default/Extensions" > "$S_MANIFEST/chrome-extension-ids.txt" 2>/dev/null
  fi
  copy_file "$HOME/Library/Application Support/BraveSoftware/Brave-Browser/Default/Bookmarks" "browser/brave/Default"
  copy_file "$HOME/Library/Application Support/Microsoft Edge/Default/Bookmarks" "browser/edge/Default"
  [ -d "$HOME/Library/Application Support/Arc" ] && log "  Arc detected: use your Arc account to sync; spaces and tabs are account-bound."

  local ff="$HOME/Library/Application Support/Firefox" prof
  if [ -d "$ff" ]; then
    copy_file "$ff/profiles.ini" "browser/firefox"
    for prof in "$ff"/Profiles/*; do
      [ -d "$prof/bookmarkbackups" ] && copy_dir "$prof/bookmarkbackups" "browser/firefox/$(basename "$prof")"
    done
  fi
  # Safari bookmarks need Full Disk Access for Terminal; skipped silently without it.
  copy_file "$HOME/Library/Safari/Bookmarks.plist" "browser/safari"
  return 0
}

# ----------------------------------------------------------------------------
# WHAT ONLY YOU CAN DO ON THE NEW MAC (app permissions, Keychain sign-ins)
# ----------------------------------------------------------------------------
capture_finish_list() {
  section "What only you can do on the new Mac"
  local f="$S_MANIFEST/finish-list.tsv" np ns
  if ! cl_write_list "$f"; then
    warn "could not write the finish list; on the new Mac, migrate finish will only cover iCloud and the App Store"
    rm -f "$f"
    return 0
  fi
  np="$(grep -c '^perm' "$f")"; ns="$(grep -c '^signin' "$f")"
  if grep -q "^note${TAB}permissions-unread" "$f"; then
    log "  app permissions: the list could not be read (that needs Full Disk Access for this terminal)."
    log "  On the new Mac, finish sends you to Privacy & Security to check them yourself."
  else
    log "  $np app permission(s) to turn on again$( [ "$np" -gt 0 ] && printf ': %s' "$(awk -F'\t' '$1 == "perm" { print $5 }' "$f" | LC_ALL=C sort -u | head -8 | paste -sd, - | sed 's/,/, /g')")"
  fi
  log "  $ns sign-in(s) kept in the Keychain or to renew$( [ "$ns" -gt 0 ] && printf ': %s' "$(awk -F'\t' '$1 == "signin" { print $2 " " $3 }' "$f" | head -8 | paste -sd, - | sed 's/,/, /g')")"
  log "  On the new Mac, migrate finish walks you through each one and checks it."
  return 0
}

# ----------------------------------------------------------------------------
# CREDENTIAL SCAN: nothing that looks like a secret stays in plaintext
# ----------------------------------------------------------------------------

# origin_of STAGED_REL -> the original absolute path (longest staged-prefix match).
origin_of() {
  P="$1" awk -F'\t' '
    BEGIN { p = ENVIRON["P"] }
    { k = $1
      if (p == k || index(p, k "/") == 1) {
        if (length(k) > best) { best = length(k); bk = k; bo = $2 }
      } }
    END { if (best > 0) print bo substr(p, length(bk) + 1) }' "$MAP"
}

# is_exempt STAGED_REL -> files that are never withheld (a flagged package list is
# almost certainly a false positive, and withholding it would break the install).
is_exempt() {
  case "$1" in
    manifest/Brewfile|manifest/*-extensions.txt|manifest/toolchains/*) return 0 ;;
  esac
  return 1
}

# take_out FILE [DEST] -> move FILE to DEST, or delete it, even inside a read-only
# folder: copy_dir and publish keep folder modes, so a read-only config folder is
# read-only in staging and in the data folder too. The folder's mode is put back
# afterwards, and a locked file (cp -p copies the flag) is unlocked first.
# Returns 0 only when FILE is really gone.
take_out() {
  local f="$1" dest="${2:-}" dir mode=""
  dir="$(dirname "$f")"
  if [ -d "$dir" ] && [ ! -w "$dir" ]; then mode="$(mode_of "$dir")"; chmod u+w "$dir" 2>>"$LOG"; fi
  chflags nouchg "$f" 2>/dev/null
  if [ -n "$dest" ]; then
    mkdir -p "$(dirname "$dest")" && mv -f "$f" "$dest" 2>>"$LOG"
  else
    rm -f "$f" 2>>"$LOG"
  fi
  [ -n "$mode" ] && chmod "$mode" "$dir" 2>>"$LOG"
  ! { [ -e "$f" ] || [ -L "$f" ]; }
}

withhold_file() {
  local f="$1" rel origin dest target="" lnk
  rel="${f#"$STAGE"/}"
  if [ ! -e "$f" ] && [ ! -L "$f" ]; then
    fail "the credential scan flagged $rel, which is not in the plaintext copy, so the file it means cannot be taken out; nothing will be published"
    return 1
  fi
  if is_exempt "$rel"; then
    warn "$rel looks like it contains a credential, but it is a package list so it was kept. Please review it."
    return 0
  fi
  origin="$(origin_of "$rel")"
  case "$origin" in
    "$HOME"/*) dest="$S_SECRETS/${origin#"$HOME"/}"; origin="~/${origin#"$HOME"/}" ;;
    *)         dest="$S_SECRETS/.migration-machine/withheld/$rel"; origin="$rel" ;;
  esac
  # copy_dir keeps a folder's modes, so the staged copy of a read-only folder is
  # read-only too; take_out opens it for the move.
  if [ "$CAPTURE_SECRETS" = "1" ]; then
    if lnk="$(link_above "$S_SECRETS" "$dest")"; then
      warn "$origin holds a credential, but ~/$lnk is a link to a folder elsewhere on this Mac and stays a link in the bundle, so $origin is left out of the plaintext copy and the bundle (it stays on this Mac). To carry it, list ~/$lnk in secrets-extra-paths.txt."
    elif [ -d "$dest" ]; then
      warn "$origin holds a credential, but the bundle already has a folder in its place, so it is left out of the plaintext copy and the bundle (it stays on this Mac)."
    else
      target="$dest"
    fi
  fi
  if ! take_out "$f" "$target"; then
    fail "could not take $origin out of the plaintext copy (see $LOG); it holds a credential, so nothing will be published"
    return 1
  fi
  printf '%s\t%s\n' "$rel" "$origin" >> "$WITHHELD"
  N_WITHHELD=$((N_WITHHELD + 1))
  N_FILES=$((N_FILES - 1))
}

# drop_odd_names DIR... -> remove every file or folder whose name has a line break or a
# tab. The credential scan reads paths one per line, so such a file could be split
# into names that do not exist and published unscanned; restore cannot place one
# either. Prints how many files went and up to five of the names, escaped.
drop_odd_names() {
  local f n=0 shown=""
  while IFS= read -r -d '' f; do
    n=$((n + $(find "$f" \( -type f -o -type l \) -print0 2>/dev/null | tr -cd '\000' | wc -c)))
    [ "$(printf '%s' "$shown" | grep -c .)" -lt 5 ] && shown="$shown$(printf '%q' "${f##*/}")$NL"
    rm -rf "$f" 2>>"$LOG"
  done < <(find "$@" \( -name "*$NL*" -o -name "*$TAB*" \) -prune -print0 2>/dev/null)
  [ "$n" -gt 0 ] || return 0
  printf '%s\n%s' "$n" "$shown"
}

# scan_and_withhold -> 1 when a flagged file is still in the plaintext staging copy;
# the caller must not publish it.
scan_and_withhold() {
  local f flagged="$STAGE/flagged.txt" stuck=0 odd
  odd="$(drop_odd_names "$S_PAYLOAD" "$S_MANIFEST")"
  if [ -n "$odd" ]; then
    N_FILES=$((N_FILES - ${odd%%"$NL"*}))
    warn "left out ${odd%%"$NL"*} file(s) whose name contains a line break or a tab (not supported, and restore could not place them): $(printf '%s' "${odd#*"$NL"}" | tr '\n' ' ')"
  fi
  [ "$CAPTURE_SCAN" = "1" ] || { log "Credential scan disabled (CAPTURE_SCAN=0)"; return 0; }
  section "Credential scan"
  list_credential_files "$S_PAYLOAD" "$S_MANIFEST" > "$flagged"

  if [ ! -s "$flagged" ]; then
    log "  no credentials found in the plaintext files"
    return 0
  fi
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    withhold_file "$f" || stuck=$((stuck + 1))
  done < "$flagged"
  if [ "$N_WITHHELD" -gt 0 ]; then
    if [ "$CAPTURE_SECRETS" = "1" ]; then
      warn "$N_WITHHELD file(s) looked like they contain credentials and were moved into the encrypted bundle instead of plaintext:"
    else
      warn "$N_WITHHELD file(s) looked like they contain credentials and were LEFT OUT (the encrypted bundle is off):"
    fi
    while IFS="$(printf '\t')" read -r _ origin; do
      printf '         %s\n' "$origin" | tee -a "$LOG" >&2
    done < "$WITHHELD"
    hint "         (restore puts them back from the bundle; with the bundle off they stay on this Mac)"
  fi
  [ "$stuck" -eq 0 ]
}

# ----------------------------------------------------------------------------
# SECRETS -> AES-256 encrypted DMG, verified by re-opening it
# ----------------------------------------------------------------------------
stage_all_secrets() {
  local p line abs list=""
  for p in $SECRET_PATHS; do list="$list$HOME/$p$NL"; done
  if [ -f "$BASE/secrets-extra-paths.txt" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in ""|\#*) continue ;; esac
      abs="$(resolve_home_path "$line")" || continue
      list="$list$abs$NL"
    done < "$BASE/secrets-extra-paths.txt"
  fi
  # A folder sorts before the paths inside it.
  while IFS= read -r abs; do
    [ -n "$abs" ] && stage_secret "$abs"
  done <<EOF
$(printf '%s' "$list" | LC_ALL=C sort -u)
EOF
}

# verify_bundle DMG STAGE_DIR PASSPHRASE -> re-open the bundle and compare.
verify_bundle() {
  local dmg="$1" src="$2" pass="$3" mnt out rc=0
  make_private_mountpoint mnt || { fail "could not create a mount point to verify the bundle"; return 1; }
  cleanup_image "$dmg"
  if ! mount_bundle "$dmg" "$mnt" "$pass"; then
    eject_image "$dmg"
    fail "the encrypted bundle was created but could not be re-opened to verify it"
    return 1
  fi
  cleanup_forget_image "$dmg"
  out="$(diff -rq -x .fseventsd -x .Spotlight-V100 -x .Trashes -x .DS_Store -x .TemporaryItems \
           -x .DocumentRevisions-V100 -x .VolumeIcon.icns "$src" "$mnt" 2>&1)" || rc=$?
  detach_bundle "$mnt" || warn "could not detach the bundle after checking it; it will be retried on exit"
  if [ "$rc" -ne 0 ]; then
    fail "the encrypted bundle does not match what went into it:"
    printf '%s\n' "$out" | head -5 | tee -a "$LOG" >&2
    return 1
  fi
  return 0
}

capture_secrets() {
  section "Secrets (encrypted)"
  if ! has_cmd hdiutil; then
    fail "hdiutil is not available (this needs macOS); the secrets bundle was NOT created"
    BUNDLE_STATE="failed"
    return 1
  fi
  log "Staging secret material in a private temp folder (removed when this finishes)"
  stage_all_secrets
}

# bundle_is_encrypted DMG -> 0 when hdiutil confirms the image is encrypted.
# When the Mac is busy, `hdiutil create` can return while its helper still holds the
# new image attached, and then the question fails. That is not "not encrypted": the
# image is detached (nothing else may have it open, it sits in the private staging
# folder) and the question asked again, and the message says which of the two it was.
bundle_is_encrypted() {
  local out="" i
  for i in 1 2 3; do
    out="$(hdiutil isencrypted "$1" 2>>"$LOG")"
    case "$out" in *"encrypted: YES"*|*"encrypted: NO"*) break ;; esac
    eject_image "$1"
    [ "$i" -lt 3 ] && sleep 1
  done
  case "$out" in
    *"encrypted: YES"*) return 0 ;;
    *"encrypted: NO"*)  fail "the bundle was created but is NOT encrypted; discarding it" ;;
    *)                  fail "could not confirm that the bundle is encrypted (hdiutil isencrypted failed 3 times, see $LOG); discarding it. Re-run capture." ;;
  esac
  return 1
}

build_bundle() {
  local count dmg="$STAGE/secrets.dmg"
  count="$(find "$S_SECRETS" -path "$REPO_STAGE" -prune -o -type f -print 2>/dev/null | wc -l | tr -d ' ')"
  N_SECRET_ITEMS="$count"
  if [ "$count" -eq 0 ] && [ "$N_REPOS" -eq 0 ]; then
    log "No secret files found to bundle."
    BUNDLE_STATE="none"
    return 0
  fi
  if [ "$N_REPOS" -gt 0 ]; then
    log "Bundling $count secret file(s) and $N_REPOS repositor$([ "$N_REPOS" -eq 1 ] && echo y || echo ies) (AES-256)"
  else
    log "Bundling $count secret file(s) (AES-256)"
  fi
  if ! prompt_new_passphrase; then
    fail "the encrypted secrets bundle was NOT created (no usable passphrase). Re-run capture to try again."
    BUNDLE_STATE="failed"
    return 1
  fi
  # Whatever happens next, the exit cleanup detaches this image if it is still
  # attached: an attached image is unlocked, even with no mount point.
  cleanup_image "$dmg"
  if ! printf '%s' "$PASSPHRASE" | hdiutil create -srcfolder "$S_SECRETS" -encryption AES-256 \
        -stdinpass -volname "MigrationSecrets" -format UDZO "$dmg" >>"$LOG" 2>&1; then
    fail "hdiutil could not create the encrypted bundle (see $LOG)"
    eject_image "$dmg"; rm -f "$dmg"
    PASSPHRASE=""
    BUNDLE_STATE="failed"
    return 1
  fi
  eject_image "$dmg"
  if ! bundle_is_encrypted "$dmg"; then
    eject_image "$dmg"; rm -f "$dmg"; PASSPHRASE=""; BUNDLE_STATE="failed"
    return 1
  fi
  if verify_bundle "$dmg" "$S_SECRETS" "$PASSPHRASE"; then
    BUNDLE_STATE="ok"
    log "  + encrypted bundle created and verified ($(human_size "$dmg"))"
  else
    eject_image "$dmg"; rm -f "$dmg"
    BUNDLE_STATE="failed"
  fi
  PASSPHRASE=""
  [ "$BUNDLE_STATE" = "ok" ]
}

# ----------------------------------------------------------------------------
# REPOSITORIES -> cloned again on the new Mac; only what their remote lacks travels
# ----------------------------------------------------------------------------
# repo_search_roots -> sets REPO_ROOTS: the usual code folders and repo-roots.txt.
repo_search_roots() {
  local line abs
  REPO_ROOTS=()
  while IFS= read -r abs; do [ -n "$abs" ] && REPO_ROOTS+=("$abs"); done < <(default_roots)
  [ -f "$BASE/repo-roots.txt" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ""|\#*) continue ;; esac
    abs="$(resolve_home_path "$line")" || { N_WARN=$((N_WARN + 1)); continue; }
    if [ -d "$abs" ]; then REPO_ROOTS+=("$abs")
    else warn "repo-roots.txt lists $line, which is not a folder, so no repositories were looked for there"; fi
  done < "$BASE/repo-roots.txt"
}

# repo_list LISTFILE ERRFILE -> the repositories to carry, one per line.
repo_list() {
  local root repo state
  state="$(state_dir)"
  for root in "${REPO_ROOTS[@]}"; do
    find_repos "$2" "$CAPTURE_REPOS_DEPTH" "$root" | while IFS= read -r repo; do
      case "$repo/" in "$BASE/"*|"$state/"*) continue ;; esac
      # With no code folder, the whole home folder is searched, and repositories in
      # hidden folders there belong to tools (editor plugins, oh-my-zsh), not to you.
      if [ "$root" = "$HOME" ]; then case "/${repo#"$HOME"/}" in */.*) continue ;; esac; fi
      printf '%s\n' "$repo"
    done
  done | LC_ALL=C sort -u > "$1"
}

capture_repos() {
  section "Your code (git repositories)"
  local tmp err list repo rel id n=0 rc line size
  if ! has_cmd git; then log "git is not installed, so there are no repositories to carry."; return 0; fi
  repo_search_roots
  make_private_tmp tmp migrepo || { fail "could not create a temporary folder, so no repositories were carried"; return 1; }
  err="$tmp/find-errors"; list="$tmp/repos"; : > "$err"
  repo_list "$list" "$err"
  if [ -s "$STAGE/selected.repos" ]; then
    # Prefer the scan's spelling. ~/projects and ~/Projects can be the same
    # directory on macOS, and a textual sort would schedule that repo twice.
    local identity
    mkdir "$tmp/seen" || exit "$EXIT_FAIL"
    while IFS= read -r rel; do
      [ -n "$rel" ] || continue
      repo="$HOME/$rel"
      identity="$(stat -f '%d-%i' "$repo")" || { fail "repository changed during capture: $rel"; exit "$EXIT_FAIL"; }
      : > "$tmp/seen/$identity" || exit "$EXIT_FAIL"
      printf '%s\n' "$repo" >> "$tmp/combined" || exit "$EXIT_FAIL"
    done < "$STAGE/selected.repos"
    while IFS= read -r repo; do
      [ -n "$repo" ] || continue
      identity="$(stat -f '%d-%i' "$repo")" || { fail "repository changed during capture: $repo"; exit "$EXIT_FAIL"; }
      [ -f "$tmp/seen/$identity" ] || printf '%s\n' "$repo" >> "$tmp/combined" || exit "$EXIT_FAIL"
    done < "$list"
    list="$tmp/combined"
  fi
  if [ -s "$err" ]; then
    warn "could not search everywhere for repositories, so some may be missing from this capture:"
    while IFS= read -r line; do log "     - ${line#find: }"; done < <(LC_ALL=C sort -u "$err" | head -n 5)
    log "     Fix those folders' permissions (or give your terminal Full Disk Access in System Settings), then run capture again."
  fi
  if [ ! -s "$list" ]; then
    log "No git repositories found in: $(for line in "${REPO_ROOTS[@]}"; do printf '%s ' "$(tilde "$line")"; done)"
    log "If your code lives somewhere else, list that folder in $BASE/repo-roots.txt."
    return 0
  fi
  if [ "$CAPTURE_SECRETS" != "1" ]; then
    n="$(grep -c . "$list")"
    if [ "$n" -eq 1 ]; then line="1 git repository"; else line="$n git repositories"; fi
    log "Found $line. The work in them that exists only on this Mac is NOT carried: it travels in the encrypted bundle, which CAPTURE_SECRETS=0 turns off."
    log "Push it, or run 'migrate audit' to see what exists only on this Mac."
    return 0
  fi
  log "Each one is cloned again on the new Mac, so only what its remote does not have is carried, encrypted."
  log "Asking each remote what it has can take a moment (your repositories are not changed)."
  mkdir -p "$REPO_STAGE" && : > "$REPO_STAGE/index.tsv" || { fail "could not stage the repositories"; return 1; }
  while IFS= read -r repo; do
    [ -n "$repo" ] || continue
    if [ "$repo" = "$HOME" ]; then
      log "  - ~: your home folder is itself a repository; it is not carried as one (your dotfiles are captured on their own)"
      continue
    fi
    rel="${repo#"$HOME"/}"
    if chosen_path "$repo"; then continue; fi
    choice_excludes "$repo"
    if [ "${#CHOICE_ARGS[@]}" -gt 0 ]; then
      fail "scan choices inside ~/$rel would also travel in git history; skip the entire repository or reset those choices"
      exit "$EXIT_USAGE"
    fi
    case "$rel" in *"$TAB"*) warn "$(tilde "$repo") has a tab in its path, so it was not carried"; continue ;; esac
    n=$((n + 1)); id="$(printf 'r%04d' "$n")"
    rm -rf "$tmp/scratch" && mkdir "$tmp/scratch"
    repo_capture "$repo" "$REPO_STAGE/$id" "$tmp/scratch"; rc=$?
    case "$rc" in
      0)
        printf '%s\t%s\n' "$id" "$rel" >> "$REPO_STAGE/index.tsv"
        printf '%s\t%s\t%s\t%s\n' "$rel" "${REPO_FROM:--}" "$REPO_SUMMARY" "$REPO_DIGEST" >> "$S_MANIFEST/repos.tsv"
        N_REPOS=$((N_REPOS + 1)); size=""
        if [ "$REPO_ONLY" = "1" ]; then
          N_REPOS_WORK=$((N_REPOS_WORK + 1)); size=" ($(human_size "$REPO_STAGE/$id"))"
        fi
        log "  + $(tilde "$repo"): $REPO_MSG$size"
        while IFS= read -r line; do [ -n "$line" ] && log "      note: $line"; done <<EOF
$REPO_NOTES
EOF
        ;;
      2)
        rm -rf "${REPO_STAGE:?}/$id"
        log "  - $(tilde "$repo"): not carried: $REPO_MSG"
        if [ -n "$(rgit "$repo" status --porcelain --ignore-submodules=all 2>/dev/null | head -n 1)" ]; then
          warn "$(tilde "$repo") has uncommitted changes that are not carried: commit and push them, or copy them by hand"
        fi
        ;;
      *)
        rm -rf "${REPO_STAGE:?}/$id"
        fail "$(tilde "$repo") could not be captured: $REPO_MSG. Push its work (or fix the repository) and run capture again."
        ;;
    esac
  done < "$list"
  if [ "$N_REPOS" -eq 0 ]; then rm -rf "$REPO_STAGE"; rmdir "$S_SECRETS/.migration-machine" 2>/dev/null; fi
  return 0
}

# ----------------------------------------------------------------------------
# COVERAGE: what exists on this Mac but was NOT captured
# ----------------------------------------------------------------------------
report_coverage() {
  section "Coverage (what was not captured)"
  local e name hits="" many=0 cred_re noise
  cred_re='gcloud|^op$|1password|stripe|vercel|azure|netlify|heroku|doctl|digitalocean|firebase|supabase|railway|^fly$|wrangler|cloudflare|ngrok|pulumi|helm|vault|oci|yarnrc|bundle|^gem$|credentials|token'
  noise=" .DS_Store .Trash .CFUserTextEncoding .zsh_history .bash_history .zsh_sessions .bash_sessions .viminfo .lesshst .node_repl_history .python_history .sqlite_history .psql_history .mysql_history .wget-hsts .cache .local .npm .rustup .nvm .pyenv .rbenv .oh-my-zsh .cups .Spotlight-V100 .fseventsd .Trashes .vscode .vscode-oss .cursor .gem .bundle .cocoapods .swiftpm "

  # ~/.config
  if [ -d "$HOME/.config" ]; then
    for e in "$HOME"/.config/*; do
      [ -e "$e" ] || continue
      name="$(basename "$e")"
      case " $CONFIG_ALLOW gh gcloud " in *" $name "*) continue ;; esac
      hits="$hits $name"
    done
    if [ -n "$hits" ]; then
      local plain="" cred=""
      for name in $hits; do
        if printf '%s' "$name" | grep -qiE "$cred_re"; then cred="$cred $name"; else plain="$plain $name"; fi
      done
      many="$(printf '%s\n' $hits | wc -l | tr -d ' ')"
      log "~/.config entries not captured ($many):"
      [ -n "$plain" ] && log "   $(printf '%s' "$plain" | tr ' ' '\n' | sed '/^$/d' | head -40 | tr '\n' ' ')"
      if [ -n "$cred" ]; then
        log "   may hold credentials (not captured; add to secrets-extra-paths.txt for the encrypted bundle):"
        log "   $cred"
      fi
    fi
  fi

  # Top-level dotfiles
  hits=""
  for e in "$HOME"/.[!.]*; do
    [ -e "$e" ] || continue
    name="$(basename "$e")"
    case "$noise" in *" $name "*) continue ;; esac
    case "$name" in .zcompdump*|.bash_history*|.zsh_history*|.*_history) continue ;; esac
    case "$CAPTURED_TOP" in *" $name "*) continue ;; esac
    case " $SECRET_PATHS " in *" $name "*) continue ;; esac
    case "$name" in .config|.ssh|.gnupg|.aws|.kube|.docker|.terraformrc) continue ;; esac
    hits="$hits $name"
  done
  if [ -n "$hits" ]; then
    many="$(printf '%s\n' $hits | wc -l | tr -d ' ')"
    log "Home dotfiles and folders not captured ($many):"
    log "   $(printf '%s\n' $hits | head -40 | tr '\n' ' ')"
    [ "$many" -gt 40 ] && log "   ...and $((many - 40)) more"
    log "To include one, list it in $BASE/capture-extra-paths.txt (or secrets-extra-paths.txt if it holds credentials)."
  fi
  return 0
}

# ----------------------------------------------------------------------------
# PUBLISH: staging -> data folder, only after everything above is done
# ----------------------------------------------------------------------------
# A data folder holds one capture. When this capture made no bundle (it failed, there
# were no secret files, or the bundle was turned off), a bundle an earlier capture left
# must not stay behind: it would be checksummed and restored as if it were this one's,
# with older keys and preferences. It is moved to this Mac's state folder, not deleted.
retire_earlier_bundle() {
  local d to
  d="$(state_dir)/earlier-bundles"
  if ! { ensure_private_state && mkdir -p "$d" && chmod 700 "$d"; }; then
    fail "could not create $d to move an earlier capture's secrets bundle out of the data folder"
    return 1
  fi
  to="$d/secrets-$(date '+%Y%m%d-%H%M%S').dmg"
  [ -e "$to" ] && to="${to%.dmg}-$$.dmg"
  if mv -f "$SECRETS_DIR/secrets.dmg" "$to" 2>>"$LOG"; then
    warn "this capture made no secrets bundle, so the one an earlier capture left in the data folder was moved out of it, to $to. Restoring from this folder will not bring back keys or credentials."
    return 0
  fi
  fail "could not move an earlier capture's secrets bundle out of $SECRETS_DIR; it would be restored as if it were this capture's"
  return 1
}

# clear_tree PATH -> remove PATH (a folder, file or link) without following any link in
# it, even when it holds read-only folders or locked files (copy_dir keeps modes).
clear_tree() {
  [ -e "$1" ] || [ -L "$1" ] || return 0
  if [ -d "$1" ] && [ ! -L "$1" ]; then
    chflags -R nouchg "$1" 2>/dev/null
    find "$1" -type d -exec chmod u+rwx {} \; 2>/dev/null
  fi
  rm -rf "$1" 2>>"$LOG"
  ! { [ -e "$1" ] || [ -L "$1" ]; }
}

# replace_tree STAGED DEST -> DEST becomes a copy of STAGED and nothing else. payload/
# and manifest/ describe this Mac as it is now, so an earlier capture's copy is not
# merged into: that kept files and tool lists removed since (restore would bring them
# back), and copying or deleting through a link it had published changed files on this
# Mac. The copy is made beside DEST and swapped in; the earlier one is then deleted
# without following its links.
replace_tree() {
  local src="$1" dst="$2" new="$2.new" old="$2.old"
  clear_tree "$new" && clear_tree "$old" || return 1
  if ! { mkdir "$new" 2>>"$LOG" && cp -pR "$src"/. "$new"/ 2>>"$LOG"; }; then
    clear_tree "$new"; return 1
  fi
  if [ -e "$dst" ] || [ -L "$dst" ]; then
    mv "$dst" "$old" 2>>"$LOG" || { clear_tree "$new"; return 1; }
  fi
  if ! mv "$new" "$dst" 2>>"$LOG"; then
    if [ -e "$old" ] || [ -L "$old" ]; then mv "$old" "$dst" 2>>"$LOG"; fi
    clear_tree "$new"; return 1
  fi
  if ! clear_tree "$old"; then
    fail "could not delete the earlier capture's copy at $old (see $LOG). It may hold files removed since, or a credential an earlier capture stored in plaintext: delete it."
    return 1
  fi
}

publish() {
  section "Publishing to the data folder"
  local marker="$BASE/.capture-in-progress" rc=0

  mkdir -p "$BASE" "$SECRETS_DIR" || { fail "cannot write to $BASE"; return 1; }
  date '+%Y-%m-%dT%H:%M:%S' > "$marker"

  if [ ! -f "$STAGE/secrets.dmg" ] && { [ -e "$SECRETS_DIR/secrets.dmg" ] || [ -L "$SECRETS_DIR/secrets.dmg" ]; }; then
    retire_earlier_bundle || rc=1
  fi
  # Replacing them also drops a plaintext file an earlier capture published that this
  # one withheld, and any file with a name the scan cannot read.
  replace_tree "$S_PAYLOAD" "$BASE/payload" || rc=1
  replace_tree "$S_MANIFEST" "$BASE/manifest" || rc=1
  if [ -f "$STAGE/secrets.dmg" ]; then
    if cp -p "$STAGE/secrets.dmg" "$SECRETS_DIR/secrets.dmg.new" 2>>"$LOG" \
       && mv -f "$SECRETS_DIR/secrets.dmg.new" "$SECRETS_DIR/secrets.dmg"; then
      log "  + secrets/secrets.dmg"
    else
      rm -f "$SECRETS_DIR/secrets.dmg.new"
      rc=1
    fi
  fi
  if [ "$rc" -ne 0 ]; then
    fail "could not copy everything into $BASE (see $LOG). The folder is incomplete; fix the problem and re-run capture."
    return 1   # the marker stays on purpose: it flags an incomplete folder
  fi
  if ! integrity_write "$BASE"; then
    fail "could not write $BASE/SHA256SUMS, so the folder cannot be verified later. Re-run capture."
    return 1
  fi
  rm -f "$marker"
  log "  + payload/ and manifest/ published"
  log "  + SHA256SUMS written ($(wc -l < "$BASE/SHA256SUMS" | tr -d ' ') files)"
  return 0
}

write_reports() {
  {
    echo "captured_at=$(date '+%Y-%m-%dT%H:%M:%S')"
    echo "macos=$(sw_vers -productVersion 2>/dev/null)"
    echo "arch=$(uname -m)"
    echo "shell=$(basename "${SHELL:-unknown}")"
    echo "host=$(hostname -s 2>/dev/null)"
    echo "tool_version=${MIGRATE_VERSION:-dev}"
    if [ "$WHOLE" = 1 ]; then echo 'scope=home'; fi
    if [ "$WHOLE" = 1 ]; then echo 'home_coverage=1'; fi
  } > "$S_MANIFEST/machine.txt"
  {
    echo "Capture report"
    echo "  when:            $(date)"
    echo "  files stored:    $N_FILES"
    echo "  secret files:    $N_SECRET_ITEMS (encrypted bundle: $BUNDLE_STATE)"
    echo "  repositories:    $N_REPOS ($N_REPOS_WORK with work that exists only on this Mac)"
    if [ -s "$STAGE/upload-check" ]; then cat "$STAGE/upload-check"; fi
    echo "  withheld files:  $N_WITHHELD"
    if [ -s "$WITHHELD" ]; then
      while IFS="$(printf '\t')" read -r _ origin; do echo "    $origin"; done < "$WITHHELD"
    fi
    echo "  warnings:        $N_WARN"
    echo "  errors:          $N_ERROR"
    echo "  result:          $(result_word)"
  } > "$S_MANIFEST/capture-report.txt"
}

# ----------------------------------------------------------------------------
# MAIN
# ----------------------------------------------------------------------------
main() {
  local fp
  log "Migration capture started $(date)"
  log "Data folder: $BASE"
  log "macOS: $(sw_vers -productVersion 2>/dev/null)  Host: $(hostname 2>/dev/null)"

  if [ -e "$HOME/Library/Mobile Documents" ] || [ -e "$HOME/Library/CloudStorage" ] ||
     [ -e "$HOME/.dropbox/info.json" ] || [ -e "$HOME/Library/Preferences/com.apple.finder.plist" ]; then
    # shellcheck source=helper.sh
    . "$LIB_DIR/helper.sh"
    local upload_rc=0
    (find_link >&2 && "$LINK_BIN" check-uploads) > "$STAGE/upload-check" 2>>"$LOG" || upload_rc=$?
    if [ "$upload_rc" = 0 ] || [ "$upload_rc" = 3 ]; then
      tee -a "$LOG" < "$STAGE/upload-check"
    fi
    case "$upload_rc" in
      0) ;;
      3) warn "Cloud uploads need review. This capture is not a backup of cloud folders." ;;
      *) echo "  Cloud uploads could not be checked. Confirm sync before erasing the old Mac." > "$STAGE/upload-check"
         warn "Could not check cloud uploads. Confirm sync before erasing the old Mac." ;;
    esac
  fi

  if [ "$SELECTED" = 1 ]; then
    # shellcheck source=helper.sh
    . "$LIB_DIR/helper.sh"
    find_link || exit "$EXIT_FAIL"
    "$LINK_BIN" stage-selected --home "$HOME" --state "$(state_dir)" --data "$BASE" \
      --install "$MIGRATE_ROOT" --dest "$STAGE/selected" || exit $?
    mv "$STAGE/selected" "$S_SECRETS/selected" || exit "$EXIT_FAIL"
    build_bundle && [ "$BUNDLE_STATE" = ok ] || exit "$EXIT_FAIL"
    echo "$N_SECRET_ITEMS" > "$S_MANIFEST/selected-files" || exit "$EXIT_FAIL"
    write_reports || exit "$EXIT_FAIL"
    publish || exit "$EXIT_FAIL"
    log "Encrypted $N_SECRET_ITEMS selected file(s). Fingerprint: $(integrity_fingerprint "$BASE" | cut -c1-16)"
    log "Send this folder with migrate --data $(printf '%q' "$BASE") send --skip-capture"
    finish_code
    exit $?
  fi

  local choices p extra=()
  choices="$(state_dir)/scan/choices.txt"
  if [ -L "$choices" ] || { [ -e "$choices" ] && [ ! -f "$choices" ]; } ||
     { [ -d "${choices%/*}" ] && [ ! -x "${choices%/*}" ]; }; then
    fail "cannot safely read scan choices at $choices; nothing was published"
    exit "$EXIT_FAIL"
  fi
  if [ -f "$choices" ] || [ "$WHOLE" = 1 ]; then
    # shellcheck source=helper.sh
    . "$LIB_DIR/helper.sh"
    find_link || exit "$EXIT_FAIL"
    [ "$CAPTURE_SECRETS" = 1 ] || extra+=(--no-encryption)
    [ "$WHOLE" = 0 ] || extra+=(--whole-home)
    "$LINK_BIN" stage-selected --combined "${extra[@]}" --home "$HOME" --state "$(state_dir)" \
      --data "$BASE" --install "$MIGRATE_ROOT" --dest "$STAGE/selected" || exit $?
    [ -f "$STAGE/selected.exclude" ] || { fail "could not load scan choices"; exit "$EXIT_FAIL"; }
    if [ "$WHOLE" = 1 ]; then
      log "Home mode: supported local files only. Check migrate scan --preview --home for exclusions."
    fi
    if [ -f "$STAGE/selected.incomplete" ]; then
      warn "The home scan was incomplete. Run migrate scan to check unreadable locations before retiring this Mac."
    fi
    while IFS= read -r p; do CHOICE_PATHS+=("$HOME/$p"); done < "$STAGE/selected.exclude" || exit "$EXIT_FAIL"
    log "Applying ${#CHOICE_PATHS[@]} scan choice(s) to this capture."
  fi

  [ "$CAPTURE_DEV" = "1" ]     && capture_dev
  [ "$CAPTURE_APPS" = "1" ]    && capture_apps
  [ "$CAPTURE_MACOS" = "1" ]   && capture_macos
  [ "$CAPTURE_BROWSER" = "1" ] && capture_browser
  capture_finish_list
  [ "$CAPTURE_SECRETS" = "1" ] && capture_secrets
  [ "$CAPTURE_REPOS" = "1" ]   && capture_repos

  if ! scan_and_withhold; then
    section "Summary"
    log "Nothing was published to $BASE: a file that holds a credential could not be kept out of the plaintext copy. Fix the cause above and run capture again."
    log "Full log:    $LOG"
    finish_code
    exit $?
  fi
  if [ "$WHOLE" = 1 ]; then
    local coverage_dir="$S_SECRETS/.migration-machine"
    if [ -L "$coverage_dir" ] || [ -e "$coverage_dir/home-coverage.txt" ] || [ -L "$coverage_dir/home-coverage.txt" ] ||
       ! mkdir -p "$coverage_dir" || ! mv "$STAGE/selected.coverage" "$coverage_dir/home-coverage.txt"; then
      fail "could not include the encrypted home coverage report"; exit "$EXIT_FAIL"
    fi
  fi
  if [ -d "$STAGE/selected" ]; then
    local meta="$S_SECRETS/.migration-machine"
    if [ -L "$meta" ] || [ -e "$meta/selected" ] || [ -L "$meta/selected" ] ||
       ! mkdir -p "$meta" || ! mv "$STAGE/selected" "$meta/selected" ||
       ! find "$meta/selected" -type f -print | wc -l | tr -d ' ' > "$S_MANIFEST/included-files"; then
      fail "could not stage the selected files safely"; exit "$EXIT_FAIL"
    fi
    build_bundle && [ "$BUNDLE_STATE" = ok ] || exit "$EXIT_FAIL"
  elif [ "$WHOLE" = 1 ]; then
    build_bundle || exit "$EXIT_FAIL"
  elif [ "$CAPTURE_SECRETS" = "1" ]; then
    build_bundle
  fi
  report_coverage

  write_reports
  publish

  section "Summary"
  log "Stored $N_FILES file(s) in plaintext. Encrypted bundle: $BUNDLE_STATE ($N_SECRET_ITEMS file(s))."
  if [ "$N_REPOS" -gt 0 ]; then
    if [ "$BUNDLE_STATE" = "ok" ]; then
      log "Repositories: $N_REPOS, to be cloned again on the new Mac; $N_REPOS_WORK carry work that exists only here."
    else
      log "Repositories: $N_REPOS found, but NOT carried, because the encrypted bundle was not created."
    fi
  fi
  [ "$N_WITHHELD" -gt 0 ] && log "$N_WITHHELD file(s) with credentials were kept out of plaintext."
  log "Result: $(result_word)  ($N_WARN warning(s), $N_ERROR error(s))"
  log "Data folder: $BASE"
  log "Full log:    $LOG"
  if [ "$N_ERROR" -gt 0 ]; then
    log "Something important failed. Fix it and run capture again before you wipe or sell the old Mac."
  else
    fp="$(integrity_fingerprint "$BASE" 2>/dev/null | cut -c1-16)"
    if [ "${MIGRATE_NO_NEXT:-0}" = "1" ]; then
      # `migrate send` runs capture and says what comes next itself.
      [ -n "$fp" ] && log "Fingerprint: $fp"
    else
      [ -n "$fp" ] && log "Fingerprint: $fp  (to check on the new Mac that the folder is the one captured here: migrate verify --fingerprint $fp)"
      log "Next: send it with migrate send (run migrate receive on the new Mac first),"
      log "      or move or sync the data folder yourself and check it there with: migrate verify"
      log "      then preview with: migrate restore --plan"
    fi
  fi
  finish_code
  exit $?
}

main "$@"
