#!/usr/bin/env bash
#
# scan.sh - spot credentials in text files so they are never stored in plaintext.
# Sourced, never executed. Uses only grep -E, so it works with the BSD grep that
# ships with macOS.
#
# It is a safety net, not a guarantee: it recognises common token shapes and
# obvious "NAME=value" assignments. A file it flags is treated as sensitive.

# Well-known token and key shapes. A leading boundary keeps words such as
# "task-force-..." from looking like an "sk-" key.
SECRET_ERE='-----BEGIN [A-Z ]*PRIVATE KEY-----|(^|[^A-Za-z0-9])gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|(^|[^A-Z0-9])A[KS]IA[0-9A-Z]{16}|(^|[^A-Za-z0-9])sk-[A-Za-z0-9_-]{20,}|xox[abprs]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z_-]{35}|[sr]k_(live|test)_[0-9A-Za-z]{16,}|eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}|<password>[^<]{4,}</password>|://[^/[:space:]:@]+:[^/[:space:]@]{3,}@'

# NAME=value or "NAME": "value" where NAME says it is a secret and the value is
# a literal of 8+ characters (not a variable reference such as $FOO, nor a path).
SECRET_ASSIGN_ERE='(TOKEN|SECRET|API_?KEY|ACCESS_?KEY|PRIVATE_?KEY|PASSWORD|PASSWD|CLIENT_?SECRET)[A-Za-z0-9_]*["'"'"']?[[:space:]]*[:=][[:space:]]*["'"'"']?[^[:space:]"'"'"'$<>{}()#~/.][^[:space:]"'"'"']{7,}'

# file_has_secret FILE -> 0 when FILE looks like it contains a credential.
file_has_secret() {
  [ -f "$1" ] || return 1
  grep -qEI -e "$SECRET_ERE" "$1" 2>/dev/null && return 0
  grep -qEIi -e "$SECRET_ASSIGN_ERE" "$1" 2>/dev/null && return 0
  return 1
}

# list_files_with_secrets PATH... -> files under PATH that look like they hold a
# credential, one per line, unique. One grep run per pattern, so it stays fast
# on a few hundred captured files.
list_files_with_secrets() {
  {
    grep -rlEI -e "$SECRET_ERE" "$@" 2>/dev/null
    grep -rlEIi -e "$SECRET_ASSIGN_ERE" "$@" 2>/dev/null
  } | LC_ALL=C sort -u
}

# plist_has_secret FILE -> 0 when a (possibly binary) plist holds a credential.
plist_has_secret() {
  [ -f "$1" ] || return 1
  # Without plutil (or for a file it cannot read) an XML plist is still plain text.
  { if has_cmd plutil; then plutil -convert xml1 -o - "$1" || cat "$1"; else cat "$1"; fi; } 2>/dev/null \
    | tr '\n\t' '  ' \
    | grep -qEIi -e "$SECRET_ERE|$SECRET_ASSIGN_ERE|<key>[^<]*(token|secret|password|api_?key)[^<]*</key>[[:space:]]*<string>[^<]{8,}</string>"
}

# list_credential_files PATH... -> list_files_with_secrets plus the preference plists
# that hold a credential. Those are often binary, which the grep above skips, so each
# one is converted first. Capture and verify both use this, so they agree.
list_credential_files() {
  local f
  {
    list_files_with_secrets "$@"
    while IFS= read -r f; do
      plist_has_secret "$f" && printf '%s\n' "$f"
    done < <(find "$@" -type f -name '*.plist' 2>/dev/null)
  } | LC_ALL=C sort -u
}
