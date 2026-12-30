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
    [ -x /opt/homebrew/bin/brew ] && eval "$(/opt/homebrew/bin/brew shellenv)"
    [ -x /usr/local/bin/brew ]    && eval "$(/usr/local/bin/brew shellenv)"
    command -v brew >/dev/null 2>&1 || { echo "brew not on PATH; run the package-manager step first."; exit 1; }
    echo "Running brew bundle (this can take a while) ..."
    brew bundle install --file="$bf"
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
