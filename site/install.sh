#!/bin/sh
#
# migration-machine installer.
#
# One line, no git or Xcode tools needed up front:
#   curl -fsSL https://migration-machine.callmesukhi.com/install.sh | bash
#
# It downloads migration-machine into ~/.migration-machine and launches the
# guided setup (swiftDialog). In keeping with the project's "read it before you
# run it" idea, you are encouraged to inspect this first:
#   curl -fsSL https://migration-machine.callmesukhi.com/install.sh -o install.sh
#   less install.sh
#   bash install.sh
#
# By default it installs a PINNED release and refuses to continue unless the
# download matches the sha256 recorded below, so a changed or tampered archive
# is rejected before anything is extracted or run.
#
# Overrides (optional):
#   MIGRATION_MACHINE_REF=v0.1.0      # branch, tag, or commit to install
#                                     # (default: the pinned release below)
#   MIGRATION_MACHINE_SHA256=HASH     # expected sha256 of that archive; with a
#                                     # custom ref, set this to keep verification
#   MIGRATION_MACHINE_HOME=DIR        # where to install (default: ~/.migration-machine)
#   MIGRATION_MACHINE_TARBALL_URL=URL # download from a mirror or local file:// URL
#   MM_NO_LAUNCH=1                    # download only, do not start the wizard
#
set -eu

REPO="callmesukhi/migration-machine"

# Pinned release. Bump ALL THREE lines when cutting a release (see CONTRIBUTING.md).
# From v0.2.0 on, pin the release asset, which also holds the prebuilt transfer
# helper (bin/mm-link), and copy its sha256 from the .sha256 file next to it:
#   https://github.com/callmesukhi/migration-machine/releases/download/<tag>/migration-machine-<tag>.tar.gz
PINNED_REF="v0.7.0"
PINNED_URL="https://github.com/$REPO/releases/download/$PINNED_REF/migration-machine-$PINNED_REF.tar.gz"
PINNED_SHA256="c60709be0ce8774f0fb3e6fa26e8e13fadc7170b705cd5bc0b246c6d66d78012"

REF="${MIGRATION_MACHINE_REF:-$PINNED_REF}"
DEST="${MIGRATION_MACHINE_HOME:-$HOME/.migration-machine}"
# GitHub's bare archive endpoint resolves a branch, tag, or commit SHA, so we
# do not have to guess what kind of ref MIGRATION_MACHINE_REF is.
if [ "$REF" = "$PINNED_REF" ]; then
  default_tarball="$PINNED_URL"
else
  default_tarball="https://github.com/$REPO/archive/$REF.tar.gz"
fi
TARBALL="${MIGRATION_MACHINE_TARBALL_URL:-$default_tarball}"

# Which checksum (if any) must the download match?
if [ -n "${MIGRATION_MACHINE_SHA256:-}" ]; then
  EXPECTED_SHA="$MIGRATION_MACHINE_SHA256"
elif [ "$REF" = "$PINNED_REF" ]; then
  EXPECTED_SHA="$PINNED_SHA256"
else
  EXPECTED_SHA=""
fi

say() { printf '\033[1m>_\033[0m %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# Print the sha256 of a file (macOS ships shasum; many Linux systems sha256sum).
sha256_of() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{ print $1 }'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{ print $1 }'
  else
    return 1
  fi
}

# Remove temp/staging on exit. If a swap was interrupted after the old install
# was moved aside, restore it so the user is never left with nothing.
cleanup() {
  set +e
  if [ -n "${backup:-}" ] && [ -d "${backup:-}" ] && [ ! -e "${DEST:-}" ]; then
    mv "$backup" "$DEST" 2>/dev/null
  fi
  rm -rf "${tmp:-}" "${stage:-}" "${backup:-}" 2>/dev/null
}

[ "$(uname -s)" = "Darwin" ] || die "migration-machine is for macOS (detected $(uname -s))."
command -v curl >/dev/null 2>&1 || die "curl is required but not found."
command -v tar  >/dev/null 2>&1 || die "tar is required but not found."

say "Downloading migration-machine ($REF) into $DEST"
# BSD/macOS mktemp needs an explicit template (it is not GNU mktemp), so always
# pass one. This form works on both macOS and Linux.
tmp="$(mktemp -d "${TMPDIR:-/tmp}/migration-machine.XXXXXX")" || die "could not create a temporary directory."
trap cleanup EXIT
curl -fsSL "$TARBALL" -o "$tmp/mm.tar.gz" || die "download failed: $TARBALL"

# Verify BEFORE extracting or touching the install folder.
if [ -n "$EXPECTED_SHA" ]; then
  EXPECTED_SHA="$(printf '%s' "$EXPECTED_SHA" | tr 'A-F' 'a-f')"
  ACTUAL_SHA="$(sha256_of "$tmp/mm.tar.gz")" || die "neither shasum nor sha256sum is available, so the download cannot be verified."
  if [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
    die "checksum mismatch for $REF (expected $EXPECTED_SHA, got $ACTUAL_SHA). Nothing was installed."
  fi
  say "Verified sha256 $(printf '%s' "$ACTUAL_SHA" | cut -c1-12)... ($REF)"
else
  warn "installing '$REF' WITHOUT checksum verification. Set MIGRATION_MACHINE_SHA256 to verify it, or omit MIGRATION_MACHINE_REF to install the pinned release ($PINNED_REF)."
fi

# Refuse dangerous or non-dedicated targets. Canonicalize first so trailing
# slashes or dot segments ("$HOME/", "$HOME/.", "//") cannot slip past the check.
[ -n "$DEST" ] || die "MIGRATION_MACHINE_HOME is empty."
_parent="$(cd "$(dirname "$DEST")" 2>/dev/null && pwd -P)" || die "install path's parent does not exist: $DEST"
_name="$(basename "$DEST")"
case "$_name" in
  "" | "/" | "." | "..") die "refusing to install to '$DEST'. Choose a dedicated subfolder." ;;
esac
DEST="${_parent%/}/$_name"
_home="$(cd "$HOME" 2>/dev/null && pwd -P || printf '%s' "$HOME")"
[ "$DEST" = "${_home%/}" ] && die "refusing to install to your home directory. Set MIGRATION_MACHINE_HOME to a dedicated folder."

# Stage the new tree NEXT TO $DEST (same filesystem) so the final swap is a
# rename, and keep the old install as a backup until that swap succeeds, so a
# failed install never leaves you with nothing.
mkdir -p "$(dirname "$DEST")" || die "cannot create $(dirname "$DEST")."
stage="$DEST.new.$$"
rm -rf "$stage"
mkdir -p "$stage" || die "cannot write next to $DEST."
# The archive nests everything under <repo>-<ref>/; strip that one level.
tar -xzf "$tmp/mm.tar.gz" -C "$stage" --strip-components=1 || die "extract failed."
[ -f "$stage/migrate" ] || die "install looks incomplete (no migrate in the downloaded archive)."

backup=""
if [ -e "$DEST" ]; then
  # Only replace a directory that clearly matches a prior migration-machine
  # install; never one that merely contains a file named "migrate".
  if [ -f "$DEST/migrate" ] && [ -f "$DEST/lib/core.sh" ] && [ -d "$DEST/steps" ] && [ -d "$DEST/manifests" ]; then
    backup="$DEST.old.$$"
    mv "$DEST" "$backup" || die "could not move the existing install aside."
  else
    die "$DEST already exists and does not look like a migration-machine install. Move it aside, or set MIGRATION_MACHINE_HOME to a dedicated folder."
  fi
fi

if mv "$stage" "$DEST"; then
  [ -n "$backup" ] && rm -rf "$backup"
else
  [ -n "$backup" ] && mv "$backup" "$DEST"   # restore the previous, working install
  die "could not install to $DEST (left your previous install in place)."
fi

say "Installed to $DEST"

if [ "${MM_NO_LAUNCH:-0}" = "1" ]; then
  say "Skipping launch (MM_NO_LAUNCH=1). Start it later with:  $DEST/migrate wizard"
  exit 0
fi

# Launch the wizard. Do NOT redirect this shell's own stdin: under `curl | bash`
# the script itself is read from stdin, so reattaching /dev/tty here would make
# bash read the rest of the script from the terminal. Instead give only the
# wizard its own /dev/tty, and do not exec, so the EXIT trap still cleans up.
say "Launching the guided setup..."
if [ -t 0 ]; then
  /bin/bash "$DEST/migrate" wizard
elif ( exec </dev/tty ) 2>/dev/null; then
  /bin/bash "$DEST/migrate" wizard </dev/tty
else
  die "an interactive Terminal is required to launch the guided setup. Run this installer from Terminal, or set MM_NO_LAUNCH=1 to install without launching."
fi
