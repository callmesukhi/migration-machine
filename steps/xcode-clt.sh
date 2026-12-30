#!/usr/bin/env bash
# Step: Apple's Command Line Tools (git, compilers).
# Installing them needs your password, so this is one of the fixed admin steps in
# lib/admin.sh: `migrate provision` asks for it once, at the start, with the others.
#   xcode-clt.sh           do it (inside provision: report whether it was done)
#   xcode-clt.sh --check   exit 0 if they are installed (asks nothing)
if [ "${1:-}" = "--check" ]; then
  exec /bin/bash "$(dirname "$0")/../lib/admin.sh" --check command-line-tools
fi
exec /bin/bash "$(dirname "$0")/../lib/admin.sh" --step command-line-tools
