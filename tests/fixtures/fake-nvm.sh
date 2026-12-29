# shellcheck shell=bash
# Fake nvm for the lifecycle tests: nvm is a shell function, so a script that
# defines one and records its calls stands in for the real nvm.sh.
# Like the real nvm.sh, it keeps its versions and aliases in $NVM_DIR, and when that
# is not set, in the folder this file is in (with Homebrew's nvm, the formula's folder).
# `nvm install V` makes the version's folder, `nvm alias default V` writes the alias.
# `nvm which VERSION` prints the node of the first installed match (20 -> v20.1.0)
# that has a bin/node, like the real one, and fails when there is none.
if [ -z "${NVM_DIR:-}" ]; then
  NVM_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  export NVM_DIR
fi
nvm() {
  echo "nvm $*" >> "${FAKE_LOG:-/dev/null}"
  case "$1" in
    install) mkdir -p "$NVM_DIR/versions/node/v$2" ;;
    alias) mkdir -p "$NVM_DIR/alias" && echo "$3" > "$NVM_DIR/alias/$2" ;;
    which)
      local d
      for d in "$NVM_DIR/versions/node/v$2" "$NVM_DIR/versions/node/v$2".*; do
        [ -x "$d/bin/node" ] && { echo "$d/bin/node"; return 0; }
      done
      echo "N/A: version \"$2\" is not yet installed." >&2
      return 1 ;;
  esac
}

# Loading nvm without --no-use first switches to a version; the real nvm.sh returns 3
# when a .nvmrc names one that is not installed. FAKE_NVM_USE_RC stands in for that.
if [ "${1:-}" != "--no-use" ] && [ -n "${FAKE_NVM_USE_RC:-}" ]; then
  return "$FAKE_NVM_USE_RC"
fi
