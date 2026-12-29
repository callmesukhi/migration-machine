#!/usr/bin/env bash
#
# bootstrap.sh - bare-Mac entrypoint (invoked as `migrate bootstrap`).
# Provisions, making sure Apple's Command Line Tools (git, python3) are installed
# first. All arguments pass through to provision.
#
set -o pipefail

SOURCE="${BASH_SOURCE[0]}"
while [ -h "$SOURCE" ]; do
  D="$(cd -P "$(dirname "$SOURCE")" && pwd)"; SOURCE="$(readlink "$SOURCE")"
  [ "${SOURCE#/}" = "$SOURCE" ] && SOURCE="$D/$SOURCE"
done
LIB_DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"

# provision lists every admin step first and asks for your password once; this adds
# the Command Line Tools to that list even when the manifest skips them, and
# provision stops if they are still missing afterwards.
export MIGRATE_ADMIN_ALSO="command-line-tools"
exec /bin/bash "$LIB_DIR/provision.sh" "$@"
