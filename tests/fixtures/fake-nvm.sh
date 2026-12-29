# shellcheck shell=bash
# Fake nvm for the lifecycle tests: nvm is a shell function, so a script that
# defines one and records its calls stands in for the real nvm.sh.
# `nvm which VERSION` prints the node of the first installed match (20 -> v20.1.0)
# that has a bin/node, like the real one, and fails when there is none.
nvm() {
  echo "nvm $*" >> "${FAKE_LOG:-/dev/null}"
  if [ "$1" = "which" ]; then
    local d
    for d in "${NVM_DIR:-$HOME/.nvm}/versions/node/v$2" "${NVM_DIR:-$HOME/.nvm}/versions/node/v$2".*; do
      [ -x "$d/bin/node" ] && { echo "$d/bin/node"; return 0; }
    done
    echo "N/A: version \"$2\" is not yet installed." >&2
    return 1
  fi
}

# Loading nvm without --no-use first switches to a version; the real nvm.sh returns 3
# when a .nvmrc names one that is not installed. FAKE_NVM_USE_RC stands in for that.
if [ "${1:-}" != "--no-use" ] && [ -n "${FAKE_NVM_USE_RC:-}" ]; then
  return "$FAKE_NVM_USE_RC"
fi
