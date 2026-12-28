#!/usr/bin/env bash
# Step: restore SSH/GPG keys and credentials from the encrypted bundle.
# Delegates to the verified restore command (single source of truth).
# You will be prompted for the bundle passphrase, so run from a terminal.
# Exit codes: 0 ok, 3 ok with warnings, anything else failed (for example a
# wrong passphrase).
#
# --check (the shipped manifests' validation) exits 0 only when THIS bundle was
# restored on this Mac. The receipt ("DATE SHA256 restored from PATH") names the
# bundle's sha256, so a newer capture, or another data folder, is not mistaken
# for one restored earlier.
set -o pipefail

dmg="$MIGRATION_DATA/${CFG_SECRETSDMG:-secrets/secrets.dmg}"

if [ "${1:-}" = "--check" ]; then
  receipt="${MIGRATE_STATE_DIR:-$HOME/.migration-machine-state}/receipts/secrets"
  [ -f "$receipt" ] && [ -f "$dmg" ] || exit 1
  if command -v shasum >/dev/null 2>&1; then sum="$(shasum -a 256 < "$dmg" | awk '{print $1}')"
  else sum="$(sha256sum < "$dmg" | awk '{print $1}')"; fi
  [ -n "$sum" ] && [ "$(awk 'NR == 1 { print $2 }' "$receipt")" = "$sum" ]
  exit $?
fi

if [ ! -x "$MIGRATE_ROOT/migrate" ]; then
  echo "ERROR: migrate entrypoint not found at $MIGRATE_ROOT; cannot restore secrets."
  exit 1
fi

if [ ! -f "$dmg" ]; then
  if grep -q 'encrypted bundle: ok' "$MIGRATION_DATA/manifest/capture-report.txt" 2>/dev/null; then
    echo "ERROR: the capture made an encrypted bundle but $dmg is missing."
    echo "Copy the whole data folder (including secrets/) to this Mac and try again."
    exit 1
  fi
  if grep -q 'encrypted bundle: failed' "$MIGRATION_DATA/manifest/capture-report.txt" 2>/dev/null; then
    echo "ERROR: the capture could not build the encrypted secrets bundle, so the keys and credentials it found are NOT in this data folder."
    echo "Re-run capture on the old Mac (manifest/capture-report.txt says what failed) and copy the data folder again."
    exit 1
  fi
  echo "No secrets bundle at $dmg."
  echo "Either run 'migrate capture' on the old Mac, or skip this step if you carry keys another way."
  exit 0
fi

echo "Restoring secrets (you will be asked for the passphrase) ..."
"$MIGRATE_ROOT/migrate" restore --yes --only secrets
exit $?
