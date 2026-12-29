#!/usr/bin/env bash
# Test fixture: records what the step could see, so tests can inspect it.
printf '%s\n' "${CFG_NOTE:-}" > "$MARKER_DIR/cfg_note"
printf '%s\n' "$PATH" > "$MARKER_DIR/path"
printf '%s\n' "${MIGRATE_VERIFIED:-}" > "$MARKER_DIR/verified"
exit 0
