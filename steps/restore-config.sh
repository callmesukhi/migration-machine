#!/usr/bin/env bash
# Step: restore captured config that your dotfiles repo does NOT own.
# Deliberately excludes the 'dotfiles' and 'config' phases so it does not fight
# the dotfiles repo (which is the source of truth for shell/git/~/.config).
# Restores: editor settings, third-party app prefs, fonts, browser bookmarks and
# extra IDE/tool settings.
# Exit codes: 0 ok, 3 ok with warnings, 1 if any phase failed.
set -o pipefail

if [ ! -x "$MIGRATE_ROOT/migrate" ]; then
  echo "ERROR: migrate entrypoint not found at $MIGRATE_ROOT; nothing was restored."
  exit 1
fi

worst=0
for phase in editors apps fonts browser extras; do
  echo "--- restoring: $phase ---"
  "$MIGRATE_ROOT/migrate" restore --yes --only "$phase"
  rc=$?
  case "$rc" in
    0) ;;
    3) [ "$worst" -eq 0 ] && worst=3 ;;
    *) echo "ERROR: phase '$phase' failed (exit $rc)."; worst=1 ;;
  esac
done
exit "$worst"
