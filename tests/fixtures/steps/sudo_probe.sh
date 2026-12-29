#!/usr/bin/env bash
# Test step: records whether sudo still remembers a password while an ordinary
# step or check runs (it must not), and whether the run's admin flag is set.
#   sudo_probe.sh --check   exit 0 once the step has run
mkdir -p "${MARKER_DIR:?}"
if sudo -n -v 2>/dev/null; then echo remembered >> "$MARKER_DIR/sudo"; else echo forgotten >> "$MARKER_DIR/sudo"; fi
if [ "${1:-}" = "--check" ]; then [ -f "$MARKER_DIR/ran" ]; exit $?; fi
echo "${MIGRATE_ADMIN_BATCH:-unset}" > "$MARKER_DIR/admin_batch"
: > "$MARKER_DIR/ran"
exit 0
