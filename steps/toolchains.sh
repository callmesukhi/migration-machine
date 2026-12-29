#!/usr/bin/env bash
# Step: reinstall the language toolchains captured on the old Mac
# (node versions via nvm, pyenv/rbenv versions, global npm packages, pipx and
# cargo tools, asdf plugins). Delegates to the verified restore command.
# Exit codes: 0 ok, 3 some tools could not be installed, anything else failed.
set -o pipefail

if [ ! -x "$MIGRATE_ROOT/migrate" ]; then
  echo "ERROR: migrate entrypoint not found at $MIGRATE_ROOT; cannot restore toolchains."
  exit 1
fi

echo "Reinstalling captured language toolchains ..."
"$MIGRATE_ROOT/migrate" restore --yes --only toolchains
exit $?
