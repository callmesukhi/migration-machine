#!/usr/bin/env bash
# Step: restore SSH/GPG keys and credentials from the encrypted bundle.
# Delegates to the verified restore command (single source of truth).
# You will be prompted for the bundle passphrase, so run from a terminal.
# Exit codes: 0 ok, 3 ok with warnings, anything else failed (for example a
# wrong passphrase).
set -o pipefail

if [ ! -x "$MIGRATE_ROOT/migrate" ]; then
  echo "ERROR: migrate entrypoint not found at $MIGRATE_ROOT; cannot restore secrets."
  exit 1
fi

dmg="$MIGRATION_DATA/${CFG_SECRETSDMG:-secrets/secrets.dmg}"
if [ ! -f "$dmg" ]; then
  if grep -q 'encrypted bundle: ok' "$MIGRATION_DATA/manifest/capture-report.txt" 2>/dev/null; then
    echo "ERROR: the capture made an encrypted bundle but $dmg is missing."
    echo "Copy the whole data folder (including secrets/) to this Mac and try again."
    exit 1
  fi
  echo "No secrets bundle at $dmg."
  echo "Either run 'migrate capture' on the old Mac, or skip this step if you carry keys another way."
  exit 0
fi

echo "Restoring secrets (you will be asked for the passphrase) ..."
"$MIGRATE_ROOT/migrate" restore --yes --only secrets
exit $?
