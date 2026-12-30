#!/usr/bin/env bash
# Step: add the old Mac's own /etc/hosts entries (captured to manifest/hosts.txt).
# Each entry is checked (an IP address, then host names) before anything is
# written. They go in one marked block, /etc/hosts is backed up first, and
# `migrate undo` puts it back. It needs your password, so it is a fixed admin step
# in lib/admin.sh.
#   hosts.sh           do it (inside provision: report whether it was done)
#   hosts.sh --check   exit 0 if every captured entry is there (asks nothing)
if [ "${1:-}" = "--check" ]; then
  exec /bin/bash "$(dirname "$0")/../lib/admin.sh" --check hosts
fi
exec /bin/bash "$(dirname "$0")/../lib/admin.sh" --step hosts
