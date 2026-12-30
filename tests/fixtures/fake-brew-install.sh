#!/bin/bash
# Fake Homebrew installer, served by the fake curl. It records whether sudo still
# remembers the password while it runs (the real installer needs that when it is
# NONINTERACTIVE), then "installs" brew into the test system folder.
if sudo -n -v 2>/dev/null; then echo "brew-installer: sudo remembered" >> "${FAKE_LOG:-/dev/null}"
else echo "brew-installer: sudo NOT remembered" >> "${FAKE_LOG:-/dev/null}"; exit 1; fi
[ "${NONINTERACTIVE:-}" = 1 ] || { echo "brew-installer: not NONINTERACTIVE" >> "${FAKE_LOG:-/dev/null}"; exit 1; }
mkdir -p "${MIGRATE_TEST_SYSTEM_ROOT:?}/opt/homebrew/bin"
printf '#!/bin/sh\nexit 0\n' > "$MIGRATE_TEST_SYSTEM_ROOT/opt/homebrew/bin/brew"
chmod 755 "$MIGRATE_TEST_SYSTEM_ROOT/opt/homebrew/bin/brew"
