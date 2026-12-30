#!/usr/bin/env bash
# Step: install the package manager named by CFG_PACKAGEMANAGER (brew | port).
# Both installers need your password, so they are fixed admin steps in
# lib/admin.sh: `migrate provision` asks for it once, at the start, with the others.
# MacPorts comes from config.macportsPkgUrl and is installed only if Apple confirms
# the MacPorts project signed it.
#   package-manager.sh           do it (inside provision: report whether it was done)
#   package-manager.sh --check   exit 0 if it is installed (asks nothing)
case "${CFG_PACKAGEMANAGER:-brew}" in
  brew) action=homebrew ;;
  port) action=macports ;;
  *)
    echo "Unknown packageManager: ${CFG_PACKAGEMANAGER:-}"
    exit 1
    ;;
esac
if [ "${1:-}" = "--check" ]; then
  exec /bin/bash "$(dirname "$0")/../lib/admin.sh" --check "$action"
fi
exec /bin/bash "$(dirname "$0")/../lib/admin.sh" --step "$action"
