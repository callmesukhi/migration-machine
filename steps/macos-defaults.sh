#!/usr/bin/env bash
# Step: apply captured macOS system defaults.
# Delegates to the verified restore macos phase, then optionally runs an
# extra defaults script named by config.extraDefaults (boblbee-style).
# Exit codes: 0 ok, 3 ok with warnings, anything else failed.
set -o pipefail

rc=0
if [ -x "$MIGRATE_ROOT/migrate" ]; then
  echo "Importing captured macOS defaults ..."
  "$MIGRATE_ROOT/migrate" restore --yes --only macos
  rc=$?
else
  echo "ERROR: migrate entrypoint not found at $MIGRATE_ROOT; cannot import captured defaults."
  rc=1
fi

if [ -n "${CFG_EXTRADEFAULTS:-}" ] && [ -f "$MIGRATION_DATA/$CFG_EXTRADEFAULTS" ]; then
  echo "Running extra defaults script: $CFG_EXTRADEFAULTS ..."
  if ! /bin/bash "$MIGRATION_DATA/$CFG_EXTRADEFAULTS"; then
    echo "WARN: extra defaults script reported issues."
    [ "$rc" -eq 0 ] && rc=3
  fi
fi

echo "Done. Some settings take effect after logout/restart."
exit "$rc"
