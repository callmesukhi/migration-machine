#!/usr/bin/env bash
# Export public material only. Import and trust decisions belong to Keychain Access.
set -o pipefail
umask 077
usage() {
  echo 'Usage: migrate certificate --export "Personal certificate name"'
  echo 'Saves one public certificate under ~/Certificates on an unmanaged Mac.'
  echo 'Does not export a private key, transfer an identity or change trust.'
}
case "${1:-}" in -h|--help) usage; exit 0 ;; esac
if [ "$#" != 2 ] || [ "$1" != --export ] || [ -z "$2" ]; then usage >&2; exit 2; fi
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$LIB_DIR/common.sh"
install_traps

if ! status="$(LC_ALL=C profiles status -type enrollment 2>/dev/null)" ||
   ! printf '%s\n' "$status" | grep -qx 'MDM enrollment: No' ||
   ! printf '%s\n' "$status" | grep -qx 'Enrolled via DEP: No'; then
  fail "Cannot confirm this Mac is unmanaged. Ask IT about certificate enrollment."
  exit "$EXIT_USAGE"
fi
scratch=""
make_private_tmp scratch migcert || { fail "cannot create certificate staging folder"; exit 1; }
if ! security find-certificate -a -c "$2" -p "$HOME/Library/Keychains/login.keychain-db" > "$scratch/public.pem" ||
   [ "$(grep -c '^-----BEGIN CERTIFICATE-----' "$scratch/public.pem")" != 1 ]; then
  fail "Expected one matching login certificate. Use a more specific name or review it in Keychain Access."
  exit "$EXIT_FAIL"
fi
if ! openssl x509 -in "$scratch/public.pem" -outform DER -out "$scratch/public.cer" ||
   ! digest="$(sha256_of "$scratch/public.cer")" || ! [[ "$digest" =~ ^[0-9a-f]{64}$ ]]; then
  fail "Could not validate the public certificate."
  exit "$EXIT_FAIL"
fi
dir="$HOME/Certificates"
if [ -L "$dir" ] || ! mkdir -p "$dir"; then fail "Use a local Certificates folder, not a link."; exit 1; fi
dest="$dir/$digest.cer"
tmp="$(mktemp "$dir/.public.XXXXXX")" || { fail "cannot stage the public certificate"; exit 1; }
if ! cat "$scratch/public.cer" > "$tmp" || ! link "$tmp" "$dest"; then
  rm -f "$tmp"
  fail "Could not create $dest without overwriting an existing file."
  exit "$EXIT_FAIL"
fi
rm -f "$tmp"
log "Public certificate SHA-256: $digest"
log "Check the fingerprint in Keychain Access, then select it with: migrate scan --move ~/Certificates/$digest.cer"
