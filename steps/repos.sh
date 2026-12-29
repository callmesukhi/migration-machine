#!/usr/bin/env bash
# Step: rebuild your git repositories. Each one is cloned again from its remote, then
# gets back what only the old Mac had (unpushed commits, branches, stashes, uncommitted
# changes), from the encrypted bundle.
# Delegates to the verified restore command (single source of truth).
# Run it after the secrets step (private repositories are cloned with those keys), from
# a terminal: you will be asked for the bundle passphrase.
# Exit codes: 0 ok, 3 ok with warnings, anything else failed.
#
# --check (the shipped manifests' validation) exits 0 when no repository was captured,
# or when THIS bundle's repositories were restored on this Mac: like the secrets
# receipt, the repos receipt ("DATE SHA256 restored from PATH") names the bundle.
set -o pipefail

dmg="$MIGRATION_DATA/${CFG_SECRETSDMG:-secrets/secrets.dmg}"
list="$MIGRATION_DATA/manifest/repos.tsv"

if [ "${1:-}" = "--check" ]; then
  [ -s "$list" ] || exit 0
  receipt="${MIGRATE_STATE_DIR:-$HOME/.migration-machine-state}/receipts/repos"
  [ -f "$receipt" ] && [ -f "$dmg" ] || exit 1
  if command -v shasum >/dev/null 2>&1; then sum="$(shasum -a 256 < "$dmg" | awk '{print $1}')"
  else sum="$(sha256sum < "$dmg" | awk '{print $1}')"; fi
  [ -n "$sum" ] && [ "$(awk 'NR == 1 { print $2 }' "$receipt")" = "$sum" ]
  exit $?
fi

if [ ! -s "$list" ]; then
  echo "No git repositories were captured, so there is nothing to restore."
  exit 0
fi

if [ ! -x "$MIGRATE_ROOT/migrate" ]; then
  echo "ERROR: migrate entrypoint not found at $MIGRATE_ROOT; cannot restore your repositories."
  exit 1
fi

echo "Restoring your git repositories (you will be asked for the bundle passphrase) ..."
"$MIGRATE_ROOT/migrate" restore --yes --only repos
exit $?
