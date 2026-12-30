#!/usr/bin/env bash
# Step: Touch ID for sudo. Adds one line to /etc/pam.d/sudo_local (macOS 14+, it
# survives system updates), or to /etc/pam.d/sudo on older macOS. The file is
# backed up first and `migrate undo` puts it back.
# It needs your password, so it is a fixed admin step in lib/admin.sh.
#   touchid-sudo.sh           do it (inside provision: report whether it was done)
#   touchid-sudo.sh --check   exit 0 if it is on (asks nothing)
if [ "${1:-}" = "--check" ]; then
  exec /bin/bash "$(dirname "$0")/../lib/admin.sh" --check touchid-sudo
fi
exec /bin/bash "$(dirname "$0")/../lib/admin.sh" --step touchid-sudo
