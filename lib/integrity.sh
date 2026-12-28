#!/usr/bin/env bash
#
# integrity.sh - prove a data folder is complete and unchanged.
# Sourced, never executed; stands alone (no dependency on common.sh) so that
# capture, restore, verify and provision can all use it. macOS bash 3.2 safe.
#
# Capture writes <data>/SHA256SUMS: one "hash  path" line for every file under
# payload/, manifest/ and secrets/. Anything that later copies, syncs or restores
# the folder can check it against that list. This catches an interrupted sync, a
# half-copied USB drive, a corrupted file, and a file added or swapped afterwards.
#
# It does NOT prove who wrote the folder: someone who can edit the folder can edit
# SHA256SUMS too. For that, note the fingerprint capture prints (a short hash of
# SHA256SUMS) and pass it back with --fingerprint when you restore.
#
# Functions (each returns a status; none of them print on their own):
#   integrity_write BASE        write BASE/SHA256SUMS                      0 / 1
#   integrity_check BASE        compare the folder with SHA256SUMS         0 ok / 1 problems / 2 no SHA256SUMS
#                               sets INT_N INT_MISSING INT_CHANGED INT_EXTRA INT_REPORT
#   integrity_incomplete BASE   true when a capture never finished
#   integrity_fingerprint BASE  prints the full 64-character fingerprint
#   integrity_fp_match BASE X   true when X (8+ hex digits, spaces and dashes ignored) is its prefix

# shellcheck disable=SC2034  # INT_* are read by the scripts that source this file
INTEGRITY_NAME="SHA256SUMS"
INT_N=0
INT_MISSING=0
INT_CHANGED=0
INT_EXTRA=0
INT_REPORT=""
_INT_NL='
'

_int_sha_stdin() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then sha256sum | awk '{print $1}'
  else openssl dgst -sha256 | awk '{print $NF}'; fi
}

# _int_hash_files LISTFILE: LISTFILE holds NUL-separated relative paths.
_int_hash_files() {
  if command -v shasum >/dev/null 2>&1; then xargs -0 shasum -a 256 < "$1"
  elif command -v sha256sum >/dev/null 2>&1; then xargs -0 sha256sum < "$1"
  else return 1; fi
}

# integrity_compute BASE OUT -> unsorted "hash  path" lines for what is on disk now.
# BASE and OUT may be relative; they are made absolute before the shell changes
# directory. Any hashing failure is an error: an empty or partial list must never
# be mistaken for a complete one.
integrity_compute() {
  local base out="$2" list rc=0 p h
  base="$(cd "$1" 2>/dev/null && pwd)" || return 1
  case "$out" in /*) ;; *) out="$PWD/$out" ;; esac
  list="$(mktemp "${TMPDIR:-/tmp}/migint.XXXXXX")" || return 1
  if ! : > "$out"; then rm -f "$list"; return 1; fi
  (
    cd "$base" || exit 1
    find payload manifest secrets -type f ! -name .DS_Store ! -name .capture-in-progress \
      ! -path secrets/secrets.dmg.new ! -path "*${_INT_NL}*" -print0 2>/dev/null > "$list"
    if [ -s "$list" ]; then _int_hash_files "$list" >> "$out" || exit 1; fi
    find payload manifest secrets -type l ! -path "*${_INT_NL}*" -print0 2>/dev/null > "$list"
    while IFS= read -r -d '' p; do
      h="$(printf 'link:%s' "$(readlink "$p")" | _int_sha_stdin)"
      printf '%s  %s\n' "$h" "$p" >> "$out" || exit 1
    done < "$list"
    exit 0
  ) || rc=1
  rm -f "$list"
  return "$rc"
}

integrity_write() {
  local base raw tmp
  base="$(cd "$1" 2>/dev/null && pwd)" || return 1
  raw="$base/$INTEGRITY_NAME.raw"; tmp="$base/$INTEGRITY_NAME.tmp"
  integrity_compute "$base" "$raw" || { rm -f "$raw"; return 1; }
  if LC_ALL=C sort "$raw" > "$tmp" && mv -f "$tmp" "$base/$INTEGRITY_NAME"; then
    rm -f "$raw"
    return 0
  fi
  rm -f "$raw" "$tmp"
  return 1
}

integrity_check() {
  local base="$1" sums="$1/$INTEGRITY_NAME" work rc=0 n
  INT_N=0; INT_MISSING=0; INT_CHANGED=0; INT_EXTRA=0; INT_REPORT=""
  [ -f "$sums" ] || return 2
  work="$(mktemp -d "${TMPDIR:-/tmp}/migint.XXXXXX")" || return 1
  if ! integrity_compute "$base" "$work/actual.raw"; then
    INT_REPORT="  could not hash the data folder (an unreadable file, or no sha256 tool)${_INT_NL}"
    rm -rf "$work"; return 1
  fi
  LC_ALL=C sort "$work/actual.raw" > "$work/actual"
  LC_ALL=C sort "$sums" > "$work/expected"
  INT_N="$(wc -l < "$work/expected" | tr -d ' ')"

  LC_ALL=C comm -23 "$work/expected" "$work/actual" | sed 's/^[^ ]*  //' | LC_ALL=C sort > "$work/exp_paths"
  LC_ALL=C comm -13 "$work/expected" "$work/actual" | sed 's/^[^ ]*  //' | LC_ALL=C sort > "$work/act_paths"
  LC_ALL=C comm -12 "$work/exp_paths" "$work/act_paths" > "$work/changed"
  LC_ALL=C comm -23 "$work/exp_paths" "$work/act_paths" > "$work/missing"
  LC_ALL=C comm -13 "$work/exp_paths" "$work/act_paths" > "$work/extra"

  INT_CHANGED="$(wc -l < "$work/changed" | tr -d ' ')"
  INT_MISSING="$(wc -l < "$work/missing" | tr -d ' ')"
  INT_EXTRA="$(wc -l < "$work/extra" | tr -d ' ')"
  for n in missing changed extra; do
    if [ -s "$work/$n" ]; then
      INT_REPORT="$INT_REPORT$(sed -n '1,8p' "$work/$n" | sed "s/^/  $n: /")${_INT_NL}"
      rc=1
    fi
  done
  rm -rf "$work"
  return "$rc"
}

integrity_incomplete() { [ -e "$1/.capture-in-progress" ]; }

integrity_fingerprint() {
  [ -f "$1/$INTEGRITY_NAME" ] || return 1
  _int_sha_stdin < "$1/$INTEGRITY_NAME"
}

integrity_fp_match() {
  local want have
  want="$(printf '%s' "$2" | tr 'A-F' 'a-f' | tr -d ' -')"
  [ "${#want}" -ge 8 ] || return 1
  case "$want" in *[!0-9a-f]*) return 1 ;; esac
  have="$(integrity_fingerprint "$1")" || return 1
  case "$have" in "$want"*) return 0 ;; *) return 1 ;; esac
}
