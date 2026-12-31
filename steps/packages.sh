#!/usr/bin/env bash
# Step: install packages/apps from the captured list.
#   brew -> Brewfile (formulae, casks, mas apps)
#   port -> a plain port list, one port per line (see lib/admin.sh)
set -o pipefail

case "${CFG_PACKAGEMANAGER:-brew}" in
  brew)
    bf="$BASE/${CFG_BREWFILE:-manifest/Brewfile}"
    if [ ! -f "$bf" ]; then
      if [ -f "$BASE/manifest/brew-version.txt" ]; then
        echo "ERROR: the old Mac had Homebrew but there is no Brewfile at $bf."
        echo "Run 'migrate capture' again on the old Mac; packages were NOT installed."
        exit 1
      fi
      echo "No Brewfile at $bf; nothing to install. (Run 'migrate capture' on the old Mac first.)"
      exit 0
    fi
    LIB_DIR="$(cd "$(dirname "$0")/../lib" && pwd)"
    # shellcheck source=../lib/common.sh
    . "$LIB_DIR/common.sh"
    # shellcheck source=../lib/brew-apps.sh
    . "$LIB_DIR/brew-apps.sh"
    install_traps
    brew_env
    command -v brew >/dev/null 2>&1 || { echo "brew not on PATH; run the package-manager step first."; exit 1; }
    prepare_brewfile "$bf" || exit 1
    if brewfile_empty; then
      echo "No Brewfile entries left to install."
      exit 0
    fi
    echo "Running brew bundle (this can take a while) ..."
    brew bundle install --file="$BREW_FILE" --no-upgrade
    ;;

  port)
    # Ports install as root, so this is a fixed admin step in lib/admin.sh: it
    # checks every name in the list (one port per line, optional +/-variants)
    # before installing any of them.
    exec /bin/bash "$(dirname "$0")/../lib/admin.sh" --step ports
    ;;

  *)
    echo "Unknown packageManager: ${CFG_PACKAGEMANAGER:-}"
    exit 1
    ;;
esac
