#!/usr/bin/env bash
#
# common.sh - helpers shared by capture, restore, verify, audit, doctor and undo.
# Sourced, never executed. macOS bash 3.2 compatible (no associative arrays,
# no mapfile, no ${var,,}).
#
# Exit codes used by every migrate command:
#   0  everything worked
#   1  failed: something that matters did not work (read the ERROR lines)
#   2  bad usage, or an unsafe input was refused
#   3  finished, but with warnings or findings you should review

# shellcheck disable=SC2034,SC2088  # shared variables are read by the sourcing script; '~' is display text
EXIT_OK=0
EXIT_FAIL=1
EXIT_USAGE=2
EXIT_WARN=3

N_WARN=0
N_ERROR=0

: "${LOG:=/dev/null}"

# ----------------------------------------------------------------------------
# Logging. warn and fail are counted so a run can tell "clean" from "partial"
# from "failed" at the end instead of always saying "Done".
# ----------------------------------------------------------------------------
log()     { printf '%s\n' "$*" | tee -a "$LOG"; }
warn()    { N_WARN=$((N_WARN + 1)); printf 'WARN: %s\n' "$*" | tee -a "$LOG" >&2; }
fail()    { N_ERROR=$((N_ERROR + 1)); printf 'ERROR: %s\n' "$*" | tee -a "$LOG" >&2; }
section() { printf '\n==== %s ====\n' "$*" | tee -a "$LOG"; }
hint()    { printf '%s\n' "$*" >&2; }

# finish_code -> returns the exit code that matches the counters.
finish_code() {
  if [ "$N_ERROR" -gt 0 ]; then return "$EXIT_FAIL"; fi
  if [ "$N_WARN" -gt 0 ]; then return "$EXIT_WARN"; fi
  return "$EXIT_OK"
}

# result_word -> COMPLETE | COMPLETE WITH WARNINGS | FAILED
result_word() {
  if [ "$N_ERROR" -gt 0 ]; then echo "FAILED"
  elif [ "$N_WARN" -gt 0 ]; then echo "COMPLETE WITH WARNINGS"
  else echo "COMPLETE"; fi
}

# ----------------------------------------------------------------------------
# Check lines, for the read-only reports (audit, doctor, verify).
# ----------------------------------------------------------------------------
CHK_PASS=0
CHK_WARN=0
CHK_FAIL=0
check_pass() { CHK_PASS=$((CHK_PASS + 1)); printf '  [ ok ] %s\n' "$*" | tee -a "$LOG"; }
check_warn() { CHK_WARN=$((CHK_WARN + 1)); printf '  [warn] %s\n' "$*" | tee -a "$LOG"; }
check_fail() { CHK_FAIL=$((CHK_FAIL + 1)); printf '  [FAIL] %s\n' "$*" | tee -a "$LOG"; }
check_info() { printf '         %s\n' "$*" | tee -a "$LOG"; }

# checks_code -> exit code for a report: any FAIL = 1, any warn = 3, else 0.
checks_code() {
  if [ "$CHK_FAIL" -gt 0 ]; then return "$EXIT_FAIL"; fi
  if [ "$CHK_WARN" -gt 0 ]; then return "$EXIT_WARN"; fi
  return "$EXIT_OK"
}

# ----------------------------------------------------------------------------
# Cleanup. Plaintext secrets are staged in a private temp dir while a bundle is
# built; an interrupt (Ctrl-C), a kill, or any exit must remove it, detach any
# mounted bundle, and give the terminal its echo back.
# ----------------------------------------------------------------------------
_CLEAN_DIRS=()
_CLEAN_MOUNTS=()
_CLEAN_IMAGES=()
_TTY_SAVED=""

cleanup_dir()        { _CLEAN_DIRS+=("$1"); }
cleanup_mountpoint() { _CLEAN_MOUNTS+=("$1"); }
cleanup_image()      { _CLEAN_IMAGES+=("$1"); }

# link_above ROOT PATH -> the highest symlinked parent below ROOT, relative to ROOT.
link_above() {
  local root="$1" d found=""
  d="$(dirname "$2")"
  while [ "${#d}" -gt "${#root}" ]; do
    [ -L "$d" ] && found="$d"
    d="$(dirname "$d")"
  done
  [ -n "$found" ] && printf '%s\n' "${found#"$root"/}"
}

# Import merges top-level keys, so importing the backup alone cannot undo additions.
# Older journals have no list of added keys and retain their original behaviour.
put_back_preferences() {
  local domain="$1" backup="$2" key
  defaults import "$domain" "$backup" 2>>"$LOG" || return 1
  if [ -f "$backup.added" ]; then
    while IFS= read -r -d '' key; do
      if defaults read "$domain" "$key" >/dev/null 2>&1; then
        defaults delete "$domain" "$key" 2>>"$LOG" || return 1
      fi
    done < "$backup.added" || return 1
  fi
  return 0
}

# canon_path PATH -> PATH with the symlinks in its folder resolved (/tmp/x -> /private/tmp/x).
canon_path() {
  local d
  if d="$(cd "$(dirname "$1")" 2>/dev/null && pwd -P)"; then
    printf '%s/%s\n' "${d%/}" "$(basename "$1")"
  else
    printf '%s\n' "$1"
  fi
}

# eject_image DMG -> detach a disk image by its file, even if it never mounted.
# A failed "hdiutil attach" can leave the image attached with no mount point, and
# a detach by mount point cannot find it. Does nothing if the image is not attached.
# Only that exact file is matched: every capture names its bundle secrets/secrets.dmg,
# so another capture's open bundle must never be detached (-force ignores open files).
# hdiutil reports the path as it was given, so both sides are compared resolved.
eject_image() {
  local want ip dev
  has_cmd hdiutil || return 0
  want="$(canon_path "$1")"
  while IFS="$TAB" read -r ip dev; do
    [ -n "$dev" ] || continue
    [ "$ip" = "$1" ] || [ "$(canon_path "$ip")" = "$want" ] || continue
    hdiutil detach "$dev" >/dev/null 2>&1 || hdiutil detach -force "$dev" >/dev/null 2>&1
  done <<EOF
$(hdiutil info 2>/dev/null | awk '
  /^image-path/ { sub(/^image-path[ ]*:[ ]*/, ""); ip = $0; seen = 0; next }
  ip != "" && !seen && $1 ~ /^\/dev\/disk[0-9]+$/ { printf "%s\t%s\n", ip, $1; seen = 1 }')
EOF
}

# Forget an image once it is mounted: from then on it is detached by its mount point,
# and a later eject by file could reach a copy someone else opened.
cleanup_forget_image() {
  local keep=() m
  for m in ${_CLEAN_IMAGES[@]+"${_CLEAN_IMAGES[@]}"}; do
    [ "$m" = "$1" ] || keep+=("$m")
  done
  _CLEAN_IMAGES=()
  for m in ${keep[@]+"${keep[@]}"}; do _CLEAN_IMAGES+=("$m"); done
}

# Forget a mountpoint after it was detached on purpose.
cleanup_forget_mountpoint() {
  local keep=() m
  for m in "${_CLEAN_MOUNTS[@]}"; do
    [ "$m" = "$1" ] || keep+=("$m")
  done
  _CLEAN_MOUNTS=()
  for m in "${keep[@]}"; do _CLEAN_MOUNTS+=("$m"); done
}

_tty_off() {
  if [ -t 0 ]; then
    _TTY_SAVED="$(stty -g 2>/dev/null)"
    stty -echo 2>/dev/null
  fi
}

_tty_restore() {
  if [ -n "$_TTY_SAVED" ]; then
    stty "$_TTY_SAVED" 2>/dev/null
    _TTY_SAVED=""
  fi
}

cleanup_all() {
  local i m d
  _tty_restore
  # Bundles still open are closed by mount point and by disk (see detach_bundle).
  for d in ${_OPEN_BUNDLES[@]+"${_OPEN_BUNDLES[@]}"}; do
    detach_bundle "${d%%"$TAB"*}"
  done
  # Detach first, then remove. A mountpoint is only ever rmdir'd, never rm -rf'd:
  # if a detach failed, deleting the folder would delete what is mounted on it.
  i=${#_CLEAN_MOUNTS[@]}
  while [ "$i" -gt 0 ]; do
    i=$((i - 1))
    m="${_CLEAN_MOUNTS[$i]}"
    hdiutil detach "$m" >/dev/null 2>&1 || hdiutil detach -force "$m" >/dev/null 2>&1
    rmdir "$m" 2>/dev/null
  done
  for d in ${_CLEAN_IMAGES[@]+"${_CLEAN_IMAGES[@]}"}; do
    eject_image "$d"
  done
  for d in "${_CLEAN_DIRS[@]}"; do
    [ -n "$d" ] && [ -e "$d" ] || continue
    rm -rf "$d" 2>/dev/null && continue
    # A read-only folder (copied with its modes) or a locked file blocks rm -rf,
    # and this may be a plaintext staging copy, so unlock it and try again.
    chflags -R nouchg "$d" 2>/dev/null
    chmod -R u+w "$d" 2>/dev/null
    rm -rf "$d"
  done
}

# brew_env -> puts Homebrew on PATH when it is installed but not there yet (a fresh
# install). Tests set MIGRATE_BREW_PATHS="" so they can never reach a real Homebrew.
brew_env() {
  has_cmd brew && return 0
  local b
  for b in ${MIGRATE_BREW_PATHS-/opt/homebrew/bin/brew /usr/local/bin/brew}; do
    [ -x "$b" ] && eval "$("$b" shellenv)"
  done
  return 0
}

install_traps() {
  trap cleanup_all EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
}

# make_private_tmp VAR [prefix] -> creates a 0700 dir under $TMPDIR, registers it
# for cleanup, and stores its path in VAR. (Not a function you call in $(...):
# a subshell would lose the cleanup registration.)
make_private_tmp() {
  local __d
  __d="$(mktemp -d "${TMPDIR:-/tmp}/${2:-mig}.XXXXXX")" || return 1
  chmod 700 "$__d"
  cleanup_dir "$__d"
  printf -v "$1" '%s' "$__d"
}

# make_private_mountpoint VAR -> a 0700 dir registered to be detached and rmdir'd.
make_private_mountpoint() {
  local __d
  __d="$(mktemp -d "${TMPDIR:-/tmp}/migmnt.XXXXXX")" || return 1
  chmod 700 "$__d"
  cleanup_mountpoint "$__d"
  printf -v "$1" '%s' "$__d"
}

# ----------------------------------------------------------------------------
# Secrets input
# ----------------------------------------------------------------------------
# read_secret VAR "prompt" -> one line with no echo (from the terminal when
# there is one, else from stdin). Returns 1 at end of input.
read_secret() {
  local __line="" __rc=0
  printf '%s' "$2" >&2
  _tty_off
  IFS= read -r __line || __rc=$?
  _tty_restore
  if [ -t 0 ]; then printf '\n' >&2; fi
  if [ "$__rc" -ne 0 ] && [ -z "$__line" ]; then return 1; fi
  printf -v "$1" '%s' "$__line"
}

# passphrase_problem PASSPHRASE -> prints why it is too weak and returns 0;
# returns 1 (prints nothing) when it is acceptable.
# MIGRATE_ALLOW_WEAK_PASSPHRASE=1 turns the check off (automation, tests).
passphrase_problem() {
  local p="$1" n classes=0 distinct lower
  [ "${MIGRATE_ALLOW_WEAK_PASSPHRASE:-0}" = "1" ] && return 1
  n=${#p}
  if [ "$n" -lt 12 ]; then
    echo "use at least 12 characters (this one has $n)"; return 0
  fi
  case "$p" in *[a-z]*) classes=$((classes + 1)) ;; esac
  case "$p" in *[A-Z]*) classes=$((classes + 1)) ;; esac
  case "$p" in *[0-9]*) classes=$((classes + 1)) ;; esac
  case "$p" in *[!a-zA-Z0-9]*) classes=$((classes + 1)) ;; esac
  if [ "$classes" -lt 2 ] && [ "$n" -lt 20 ]; then
    echo "mix at least two kinds of characters (letters, digits, symbols, spaces) or make it 20+ characters long"
    return 0
  fi
  distinct="$(printf '%s' "$p" | fold -w1 | sort -u | wc -l | tr -d ' ')"
  if [ "$distinct" -lt 6 ]; then echo "too repetitive"; return 0; fi
  lower="$(printf '%s' "$p" | tr '[:upper:]' '[:lower:]')"
  case "$lower" in
    password*|passphrase*|qwerty*|123456*|letmein*|iloveyou*|migration*|changeme*)
      echo "that is a very common choice"; return 0 ;;
  esac
  return 1
}

# generate_passphrase -> 24 random characters in four dash-separated groups,
# avoiding look-alike characters (0/O, 1/l/I).
generate_passphrase() {
  local raw
  raw="$(LC_ALL=C tr -dc 'A-HJ-NP-Za-km-z2-9' < /dev/urandom 2>/dev/null | head -c 24)"
  [ "${#raw}" -eq 24 ] || return 1
  printf '%s-%s-%s-%s\n' "${raw:0:6}" "${raw:6:6}" "${raw:12:6}" "${raw:18:6}"
}

# prompt_new_passphrase -> sets PASSPHRASE. Up to 3 tries; returns 1 when it
# gives up or input ends, so the caller can fail loudly instead of skipping.
prompt_new_passphrase() {
  local try=0 p1 p2 why
  PASSPHRASE=""
  while [ "$try" -lt 3 ]; do
    try=$((try + 1))
    read_secret p1 "Passphrase for the encrypted bundle (press Enter to generate one): " || return 1
    if [ -z "$p1" ]; then
      p1="$(generate_passphrase)" || { hint "NOTE: could not generate a passphrase."; return 1; }
      hint ""
      hint "Your generated passphrase (write it down NOW; it is shown only once):"
      hint ""
      hint "    $p1"
      hint ""
      if [ -t 0 ]; then
        read_secret p2 "Type it again to confirm you saved it: " || return 1
        if [ "$p2" != "$p1" ]; then hint "NOTE: that did not match the generated passphrase."; continue; fi
      fi
      PASSPHRASE="$p1"
      return 0
    fi
    if why="$(passphrase_problem "$p1")"; then
      hint "NOTE: passphrase too weak: $why."
      continue
    fi
    read_secret p2 "Confirm passphrase: " || return 1
    if [ "$p1" != "$p2" ]; then hint "NOTE: the two passphrases did not match."; continue; fi
    PASSPHRASE="$p1"
    return 0
  done
  return 1
}

# attach_bundle DMG VAR -> asks for the passphrase (3 tries) and opens the bundle
# read-only at a private mount point, which is stored in VAR.
# Returns 0 opened, 1 no passphrase was given, 2 it could not be opened.
# The locals are deliberately unusual names: a local called "mnt" would shadow a
# caller's variable of the same name and the result would never reach the caller.
attach_bundle() {
  local _ab_dmg="$1" _ab_var="$2" _ab_dir _ab_pw="" _ab_try=0
  make_private_mountpoint _ab_dir || { fail "could not create a private mount point"; return 1; }
  cleanup_image "$_ab_dmg"
  while [ "$_ab_try" -lt 3 ]; do
    _ab_try=$((_ab_try + 1))
    read_secret _ab_pw "Passphrase for secrets bundle: " || return 1
    if mount_bundle "$_ab_dmg" "$_ab_dir" "$_ab_pw"; then
      _ab_pw=""
      cleanup_forget_image "$_ab_dmg"
      printf -v "$_ab_var" '%s' "$_ab_dir"
      return 0
    fi
    eject_image "$_ab_dmg"
    hint "That passphrase did not open the bundle."
  done
  _ab_pw=""
  return 2
}

# Bundles this run opened, one "mountpoint<TAB>disk<TAB>image" entry each.
_OPEN_BUNDLES=()

# image_disk DMG -> the whole disk (/dev/diskN) DMG is attached as, if it is.
image_disk() {
  local want ip dev
  want="$(canon_path "$1")"
  while IFS="$TAB" read -r ip dev; do
    [ -n "$dev" ] || continue
    if [ "$ip" = "$1" ] || [ "$(canon_path "$ip")" = "$want" ]; then printf '%s\n' "$dev"; return 0; fi
  done <<EOF
$(hdiutil info 2>/dev/null | awk '
  /^image-path/ { sub(/^image-path[ ]*:[ ]*/, ""); ip = $0; seen = 0; next }
  ip != "" && !seen && $1 ~ /^\/dev\/disk[0-9]+$/ { printf "%s\t%s\n", ip, $1; seen = 1 }')
EOF
  return 1
}

# mount_bundle DMG MNT PASSPHRASE -> open DMG read-only at MNT and remember which disk
# it got, so it can still be ejected if its volume goes away without it.
mount_bundle() {
  local out dev
  out="$(printf '%s' "$3" | hdiutil attach "$1" -stdinpass -readonly -nobrowse -noverify \
           -noautoopen -mountpoint "$2" 2>>"$LOG")" || { printf '%s\n' "$out" >>"$LOG"; return 1; }
  printf '%s\n' "$out" >>"$LOG"
  dev="$(printf '%s\n' "$out" | awk '$1 ~ /^\/dev\/disk[0-9]+$/ {print $1; exit}')"
  [ -n "$dev" ] || dev="$(image_disk "$1")"
  _OPEN_BUNDLES+=("$2$TAB$dev$TAB$(canon_path "$1")")
  return 0
}

# detach_bundle MNT -> close what mount_bundle opened at MNT and remove the mount point.
# 0 once nothing of it is attached. Detaching by mount point is not enough on its own:
# on a busy Mac the volume can unmount while its disk, already unlocked, stays attached,
# and the mount point no longer leads to it. So the disk recorded when it was opened is
# ejected as well, as long as it is still that same image.
detach_bundle() {
  local mnt="$1" e rest dev="" img="" keep=() tries=0 cur log="${LOG:-/dev/null}"
  for e in ${_OPEN_BUNDLES[@]+"${_OPEN_BUNDLES[@]}"}; do
    case "$e" in
      "$mnt$TAB"*) rest="${e#"$mnt$TAB"}"; dev="${rest%%"$TAB"*}"; img="${rest#*"$TAB"}" ;;
    esac
  done
  if ! { hdiutil detach "$mnt" >>"$log" 2>&1 || hdiutil detach -force "$mnt" >>"$log" 2>&1; }; then
    [ -n "$dev" ] || return 1
  fi
  if [ -n "$dev" ]; then
    while cur="$(image_disk "$img")" && [ "$cur" = "$dev" ]; do
      [ "$tries" -lt 3 ] || return 1
      [ "$tries" -eq 0 ] || sleep 1
      tries=$((tries + 1))
      hdiutil detach "$dev" >>"$log" 2>&1 || hdiutil detach -force "$dev" >>"$log" 2>&1
    done
  fi
  for e in ${_OPEN_BUNDLES[@]+"${_OPEN_BUNDLES[@]}"}; do
    case "$e" in "$mnt$TAB"*) ;; *) keep+=("$e") ;; esac
  done
  _OPEN_BUNDLES=()
  for e in ${keep[@]+"${keep[@]}"}; do _OPEN_BUNDLES+=("$e"); done
  cleanup_forget_mountpoint "$mnt"
  rmdir "$mnt" 2>/dev/null
  return 0
}

# ----------------------------------------------------------------------------
# Receipts: a small per-machine record that a phase really completed, so a
# manifest validation can ask "was this restored?" instead of guessing from
# files that may already exist. Lives in the home folder, never in the data
# folder (which travels between machines).
# ----------------------------------------------------------------------------
# State that belongs to THIS machine (backups, undo journals, receipts). It is
# kept out of the data folder on purpose: the data folder may sync to the cloud,
# and a backup of an overwritten ~/.ssh key must never go there.
state_dir()   { printf '%s\n' "${MIGRATE_STATE_DIR:-$HOME/.migration-machine-state}"; }
receipt_dir() { printf '%s/receipts\n' "$(state_dir)"; }

ensure_private_state() {
  local d; d="$(state_dir)"
  mkdir -p "$d" && chmod 700 "$d" 2>/dev/null
}

receipt_write() {
  local d; d="$(receipt_dir)"
  ensure_private_state
  mkdir -p "$d" && chmod 700 "$d" 2>/dev/null
  printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "${2:-}" > "$d/$1"
}

receipt_has() { [ -f "$(receipt_dir)/$1" ]; }

# bundle_state MANIFEST_DIR -> what capture recorded for the encrypted bundle: ok,
# failed, or none (also for a missing or older report). "failed" is not "none": that
# capture found keys and credentials it could not carry, and still published the rest.
bundle_state() {
  local s
  s="$(sed -n 's/.*(encrypted bundle: \([a-z]*\)).*/\1/p' "$1/capture-report.txt" 2>/dev/null | head -1)"
  case "$s" in ok|failed) printf '%s\n' "$s" ;; *) printf 'none\n' ;; esac
}

# bundle_failed_reason MANIFEST_DIR [DMG] -> one sentence for a capture whose bundle
# failed. A DMG that is there anyway was left by an earlier capture and is not used.
bundle_failed_reason() {
  local n r old="" repos=""
  n="$(sed -n 's/^  secret files: *\([0-9][0-9]*\) (encrypted bundle: failed).*/\1/p' "$1/capture-report.txt" 2>/dev/null | head -1)"
  r="$(sed -n 's/^  repositories: *\([0-9][0-9]*\) .*/\1/p' "$1/capture-report.txt" 2>/dev/null | head -1)"
  [ "${r:-0}" -gt 0 ] && repos=" and the work of the $r git repositories it found"
  [ -n "${2:-}" ] && [ -e "$2" ] && old=" The secrets.dmg in it was left by an earlier capture, so it is not used."
  printf 'the capture could not build the encrypted secrets bundle, so the %s secret file(s) it found (keys, and credential files kept out of plaintext)%s are NOT in this data folder.%s Re-run capture on the old Mac (manifest/capture-report.txt says what failed) and copy the data folder again.\n' "${n:-?}" "$repos" "$old"
}

# The secrets receipt reads "DATE SHA256 restored from PATH": it names the bundle it
# came from, so restoring one bundle never vouches for a different one captured
# later. secrets_receipt_matches DMG -> 0 when DMG is the bundle restored here.
# (steps/secrets.sh --check makes the same comparison for manifest validations.)
secrets_receipt_matches() {
  local r; r="$(receipt_dir)/secrets"
  [ -f "$r" ] && [ -f "$1" ] || return 1
  [ "$(awk 'NR == 1 { print $2 }' "$r")" = "$(sha256_of "$1")" ]
}

# ----------------------------------------------------------------------------
# Small helpers
# ----------------------------------------------------------------------------
TAB="$(printf '\t')"
NL="
"

has_cmd() { command -v "$1" >/dev/null 2>&1; }

# mode_of PATH -> its permission bits in octal, e.g. 700.
mode_of() {
  case "$(uname)" in
    Darwin|*BSD) stat -f '%Lp' "$1" 2>/dev/null ;;
    *)           stat -c '%a' "$1" 2>/dev/null ;;
  esac
}

# same_exec A B -> 0 when A and B agree on being executable for this user. A symlink
# has no mode of its own, so a pair with a symlink in it always agrees.
same_exec() {
  if [ -L "$1" ] || [ -L "$2" ]; then return 0; fi
  if [ -x "$1" ]; then [ -x "$2" ]; else [ ! -x "$2" ]; fi
}

# npm_read ARGS -> npm for read-only listing: no debug log file under $HOME and no
# network version check, so capture, plan and doctor leave nothing behind.
npm_read() { NPM_CONFIG_UPDATE_NOTIFIER=false npm_config_logs_max=0 npm "$@"; }

# swap_in TMP DEST -> rename TMP over DEST in one step. When DEST is a symlink to a
# folder, a plain "mv" would move TMP inside that folder and leave the link alone,
# so the folder-symlink case asks mv to treat DEST as the thing to replace.
swap_in() {
  if [ -L "$2" ] && [ -d "$2" ]; then
    case "$(uname)" in
      Darwin|*BSD) mv -fh "$1" "$2" ;;
      *)           mv -fT "$1" "$2" ;;
    esac
  else
    mv -f "$1" "$2"
  fi
}

# sha256_of PATH -> hex digest of a file; for a symlink, of its target text.
sha256_of() {
  local f="$1"
  if [ -L "$f" ]; then
    printf 'link:%s' "$(readlink "$f")" | _sha256_stdin
  else
    _sha256_stdin < "$f"
  fi
}
_sha256_stdin() {
  if has_cmd shasum; then shasum -a 256 | awk '{print $1}'
  else sha256sum | awk '{print $1}'; fi
}

# is_junk_name NAME -> 0 for filesystem noise that must never be copied around.
is_junk_name() {
  case "$1" in
    .DS_Store|.Spotlight-V100|.fseventsd|.Trashes|.TemporaryItems|.DocumentRevisions-V100|.VolumeIcon.icns|.com.apple.timemachine.donotpresent|.AppleDouble|.localized)
      return 0 ;;
  esac
  return 1
}

# human_size PATH -> e.g. 47M
human_size() { du -sh "$1" 2>/dev/null | awk '{print $1}'; }

# home_rel ABSPATH -> path relative to $HOME (or the input when outside it).
home_rel() { case "$1" in "$HOME"/*) printf '%s\n' "${1#"$HOME"/}" ;; *) printf '%s\n' "$1" ;; esac; }

# tilde ABSPATH -> ~/relative form for display.
tilde() { case "$1" in "$HOME"/*) printf '~/%s\n' "${1#"$HOME"/}" ;; "$HOME") echo "~" ;; *) printf '%s\n' "$1" ;; esac; }
