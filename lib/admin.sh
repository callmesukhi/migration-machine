#!/usr/bin/env bash
#
# admin.sh - the only part of migration-machine that runs anything as root.
#
# The admin steps are a short, fixed list built into this file. A manifest or the
# data folder cannot add to it: the data folder only supplies checked values (the
# /etc/hosts entries and the MacPorts port names), never a command.
#
# The steps that need your password run together, in one batch. They are listed
# first, installer packages are downloaded and their signatures checked, and only
# then does sudo ask for your password, once. When the batch ends (or fails, or
# you press Ctrl-C) the password is forgotten again (sudo -k): no background
# service keeps it and it is never saved.
#
# A system file is backed up before it changes, and `migrate undo` puts it back,
# like a restore. What the steps install (Command Line Tools, Homebrew, MacPorts,
# ports, swiftDialog) is not undone.
#
# Usage:
#   migrate admin                      # each admin step and whether it is done (asks nothing)
#   migrate admin --plan STEP...       # what would run as root; changes nothing, asks nothing
#   migrate admin STEP...              # do them: one password, forgotten at the end
#   migrate admin --macports-pkg URL macports   # the MacPorts installer to use (https)
#   admin.sh --quiet-after FILE STEP...  # (for migrate receive --install) once the
#                                        # password is given, write to FILE instead
#                                        # of the terminal, which is then free again
#
# STEP is one of:
#   command-line-tools   Apple's Command Line Tools (git, compilers)
#   homebrew             Homebrew, with its official installer
#   macports             MacPorts, from its installer package (signature checked)
#   ports                the MacPorts ports listed in the data folder
#   touchid-sudo         Touch ID for sudo (/etc/pam.d)
#   hosts                the old Mac's own /etc/hosts entries (from the data folder)
#   swiftdialog          swiftDialog, for the guided setup window
#
# Exit codes: 0 all done | 1 something was not done | 2 bad usage | 3 --plan: a
# step cannot be done as things are (it says why)
#
set -o pipefail

SOURCE="${BASH_SOURCE[0]}"
while [ -h "$SOURCE" ]; do
  D="$(cd -P "$(dirname "$SOURCE")" && pwd)"; SOURCE="$(readlink "$SOURCE")"
  [ "${SOURCE#/}" = "$SOURCE" ] && SOURCE="$D/$SOURCE"
done
LIB_DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"

LOG="${MIGRATE_LOG:-/dev/null}"
# shellcheck source=common.sh
. "$LIB_DIR/common.sh"

: "${MIGRATION_DATA:=$HOME/migration-data}"
BASE="$MIGRATION_DATA"

usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$SOURCE"; }

# ----------------------------------------------------------------------------
# Where things are. MIGRATE_TEST_SYSTEM_ROOT stands in for "/" in the test suite,
# with a fake sudo that never runs anything as root; nothing else sets it.
# Commands that run as root are always named by their full path.
# ----------------------------------------------------------------------------
SYS=""
SUDO=/usr/bin/sudo
SWU=/usr/sbin/softwareupdate
XSEL=/usr/bin/xcode-select
CURL=/usr/bin/curl
PKGUTIL=/usr/sbin/pkgutil
SPCTL=/usr/sbin/spctl
if [ -n "${MIGRATE_TEST_SYSTEM_ROOT:-}" ]; then
  SYS="$MIGRATE_TEST_SYSTEM_ROOT"
  SUDO="${MIGRATE_TEST_SUDO:-}"
  case "$SYS" in /?*) ;; *) echo "MIGRATE_TEST_SYSTEM_ROOT must be an absolute path" >&2; exit 2 ;; esac
  if [ -z "$SUDO" ] || [ ! -x "$SUDO" ] || [ "$SUDO" = /usr/bin/sudo ]; then
    echo "MIGRATE_TEST_SYSTEM_ROOT needs MIGRATE_TEST_SUDO, a fake sudo" >&2; exit 2
  fi
  SWU=softwareupdate XSEL=xcode-select CURL=curl PKGUTIL=pkgutil SPCTL=spctl
fi

HOSTS_FILE="$SYS/etc/hosts"
PAM_DIR="$SYS/etc/pam.d"
PORT_BIN="$SYS/opt/local/bin/port"
DIALOG_PATH="$SYS/usr/local/bin/dialog"
CLT_MARKER="$SYS/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress"
HOSTS_DATA="$BASE/manifest/hosts.txt"
HB_URL="https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh"
DIALOG_API="https://api.github.com/repos/swiftDialog/swiftDialog/releases/latest"
# Apple Developer ID team of each installer package this runs as root.
TEAM_MACPORTS="QTA3A3B7F3"
TEAM_SWIFTDIALOG="PWA5E9TQ59"
TID_LINE='auth       sufficient     pam_tid.so'
HOSTS_BEGIN="# >>> migration-machine: entries from your old Mac (undo with: migrate undo) >>>"
HOSTS_END="# <<< migration-machine <<<"

ORDER="command-line-tools homebrew macports ports touchid-sudo hosts swiftdialog"
is_action() { case " $ORDER " in *" $1 "*) [ -n "$1" ] ;; *) return 1 ;; esac; }

title() {
  case "$1" in
    command-line-tools) echo "Command Line Tools" ;;
    homebrew)           echo "Homebrew" ;;
    macports)           echo "MacPorts" ;;
    ports)              echo "MacPorts ports" ;;
    touchid-sudo)       echo "Touch ID for sudo" ;;
    hosts)              echo "/etc/hosts entries" ;;
    swiftdialog)        echo "swiftDialog" ;;
  esac
}

# show PATH -> the path as it is on a real Mac (without the test root).
show() { printf '%s\n' "${1#"$SYS"}"; }
# clean TEXT -> printable characters only, so a value from the data folder cannot
# send escape sequences to your terminal.
clean() { printf '%s' "$1" | LC_ALL=C tr -cd '[:print:]'; }
# list A B C -> "A, B, C" (at most 6 shown)
list() {
  local n=0 out="" x
  for x in "$@"; do
    n=$((n + 1))
    if [ "$n" -le 6 ]; then out="${out:+$out, }$x"; fi
  done
  [ "$n" -gt 6 ] && out="$out and $((n - 6)) more"
  printf '%s\n' "$out"
}

# ----------------------------------------------------------------------------
# Checked values from the data folder
# ----------------------------------------------------------------------------
# hosts_load -> HOSTS_PAIRS (one "ADDRESS<TAB>NAME" per line), N_HOSTS, or HOSTS_BAD.
hosts_load() {
  local out
  HOSTS_PAIRS=""; HOSTS_BAD=""; N_HOSTS=0
  [ -f "$HOSTS_DATA" ] || return 0
  out="$(awk '
    function v4(s,  o, n, i) {
      n = split(s, o, "."); if (n != 4) return 0
      for (i = 1; i <= 4; i++) if (o[i] !~ /^[0-9]+$/ || length(o[i]) > 3 || o[i] + 0 > 255) return 0
      return 1
    }
    function v6(s) { return s ~ /:/ && length(s) <= 64 && s ~ /^[0-9A-Fa-f:.]+(%[A-Za-z0-9]+)?$/ }
    function host(s,  l, n, i) {
      if (length(s) > 253) return 0
      n = split(s, l, ".")
      for (i = 1; i <= n; i++)
        if (length(l[i]) < 1 || length(l[i]) > 63 || l[i] !~ /^[A-Za-z0-9_]([A-Za-z0-9_-]*[A-Za-z0-9_])?$/) return 0
      return 1
    }
    function bad(m) { gsub(/[^ -~]/, "?", m); print "BAD\tline " FNR ": " m; exit }
    { sub(/#.*/, "") }
    NF == 0 { next }
    NF < 2 { bad("an address with no host name") }
    {
      if (!v4($1) && !v6($1)) bad("\"" $1 "\" is not an IP address")
      for (i = 2; i <= NF; i++) {
        if (!host($i)) bad("\"" $i "\" is not a host name")
        if (++n > 1000) bad("more than 1000 entries")
        print "OK\t" tolower($1) "\t" tolower($i)
      }
    }' "$HOSTS_DATA")" || { HOSTS_BAD="could not read $(tilde "$HOSTS_DATA")"; return 1; }
  if printf '%s\n' "$out" | grep -q '^BAD'; then
    HOSTS_BAD="$(printf '%s\n' "$out" | sed -n 's/^BAD	//p' | head -n 1)"
    return 1
  fi
  HOSTS_PAIRS="$(printf '%s\n' "$out" | sed -n 's/^OK	//p' | awk '!seen[$0]++')"
  N_HOSTS="$(printf '%s\n' "$HOSTS_PAIRS" | grep -c .)"
  return 0
}

# hosts_missing [outside] -> the captured pairs /etc/hosts lacks. With "outside", the
# lines in our own block do not count (they are about to be rewritten).
hosts_missing() {
  { printf '%s\n' "$HOSTS_PAIRS"; echo "@@end-of-pairs@@"; cat "$HOSTS_FILE" 2>/dev/null; } \
    | awk -v mode="${1:-all}" -v b="$HOSTS_BEGIN" -v e="$HOSTS_END" '
    !p { if ($0 == "@@end-of-pairs@@") p = 1; else if ($0 != "") want[++n] = $0; next }
    mode == "outside" && $0 == b { inblock = 1; next }
    mode == "outside" && inblock { if ($0 == e) inblock = 0; next }
    { sub(/#.*/, ""); for (i = 2; i <= NF; i++) have[tolower($1) "\t" tolower($i)] = 1 }
    END { for (i = 1; i <= n; i++) if (!(want[i] in have)) print want[i] }'
}

# ports_load -> PORT_LINES (one "name [+variant...]" per line), N_PORTS, or PORT_BAD.
ports_load() {
  local rel="${CFG_PORTFILE:-manifest/portfile.txt}" out
  PORT_LINES=""; PORT_BAD=""; N_PORTS=0
  case "$rel" in /*|..|../*|*/..|*/../*) PORT_BAD="config.portfile must be a path inside the data folder ($(clean "$rel"))"; return 1 ;; esac
  PORT_FILE="$BASE/$rel"
  [ -f "$PORT_FILE" ] || return 0
  out="$(awk '
    function bad(m) { gsub(/[^ -~]/, "?", m); print "BAD\tline " FNR ": " m; exit }
    { sub(/#.*/, "") }
    NF == 0 { next }
    {
      if (++n > 2000) bad("more than 2000 ports")
      if ($1 !~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/ || length($1) > 100) bad("\"" $1 "\" is not a port name")
      line = $1
      for (i = 2; i <= NF; i++) {
        if ($i !~ /^[+-][A-Za-z0-9_]+$/ || length($i) > 100) bad("\"" $i "\" is not a variant (+name or -name)")
        line = line " " $i
      }
      print "OK\t" line
    }' "$PORT_FILE")" || { PORT_BAD="could not read $(tilde "$PORT_FILE")"; return 1; }
  if printf '%s\n' "$out" | grep -q '^BAD'; then
    PORT_BAD="$(printf '%s\n' "$out" | sed -n 's/^BAD	//p' | head -n 1) (in $(tilde "$PORT_FILE"))"
    return 1
  fi
  PORT_LINES="$(printf '%s\n' "$out" | sed -n 's/^OK	//p')"
  N_PORTS="$(printf '%s\n' "$PORT_LINES" | grep -c .)"
  return 0
}

# ports_missing -> the lines of PORT_LINES whose port is not active yet with the
# variants the line asks for. `port installed` lists inactive installations too
# ("  git @2.43.0_0+doc+pcre (active)"); only the active one counts, and its
# variants follow the _revision.
ports_missing() {
  { "$PORT_BIN" -q installed 2>/dev/null; echo "@@end-of-installed@@"; printf '%s\n' "$PORT_LINES"; } \
    | awk '
      !p {
        if ($0 == "@@end-of-installed@@") { p = 1; next }
        if ($NF != "(active)") next
        v = $2; vs = ""
        if (match(v, /_[0-9]+[+].*$/)) { vs = substr(v, RSTART); sub(/^_[0-9]+/, "", vs) }
        active[$1] = 1; vars[$1] = vs "+"
        next
      }
      NF == 0 { next }
      !($1 in active) { print; next }
      {
        for (i = 2; i <= NF; i++) {
          w = substr($i, 2); has = index(vars[$1], "+" w "+") > 0
          if ((substr($i, 1, 1) == "+" && !has) || (substr($i, 1, 1) == "-" && has)) { print; next }
        }
      }'
}

tid_active() { grep -Eq '^[[:space:]]*auth[[:space:]]+[^#[:space:]]+[[:space:]]+([^[:space:]]*/)?pam_tid\.so' "$1" 2>/dev/null; }
# On macOS 14 and later /etc/pam.d/sudo includes sudo_local, which survives OS updates.
tid_target() {
  if grep -q 'sudo_local' "$PAM_DIR/sudo" 2>/dev/null; then echo "$PAM_DIR/sudo_local"; else echo "$PAM_DIR/sudo"; fi
}

clt_present() {
  if [ -n "$SYS" ]; then [ -d "$SYS/Library/Developer/CommandLineTools" ]; return; fi
  "$XSEL" -p >/dev/null 2>&1
}
brew_present() {
  [ -x "$SYS/opt/homebrew/bin/brew" ] || [ -x "$SYS/usr/local/bin/brew" ] || { [ -z "$SYS" ] && has_cmd brew; }
}
dialog_present() { [ -x "$DIALOG_PATH" ] || { [ -z "$SYS" ] && [ -x /opt/homebrew/bin/dialog ]; }; }

# ----------------------------------------------------------------------------
# status ACTION -> ST (done | needed | blocked) and DETAIL. Reads only; never asks.
# ----------------------------------------------------------------------------
status() {
  local a="$1" missing names n t
  ST=needed; DETAIL=""
  if [ -z "$SYS" ] && [ "$(uname -s)" != "Darwin" ]; then
    ST=blocked; DETAIL="this is not macOS, and these steps change macOS system files"; return 0
  fi
  case "$a" in
    command-line-tools)
      if clt_present; then ST="done"; DETAIL="installed"
      else DETAIL="install Apple's Command Line Tools (git, compilers) with softwareupdate"; fi ;;
    homebrew)
      if brew_present; then ST="done"; DETAIL="installed"
      else DETAIL="install Homebrew with its official installer, which creates the Homebrew folder"; fi ;;
    macports)
      if [ -x "$PORT_BIN" ]; then ST="done"; DETAIL="installed"; return 0; fi
      case "${CFG_MACPORTSPKGURL:-}" in
        '') ST=blocked; DETAIL="there is no MacPorts installer URL: set config.macportsPkgUrl in the manifest to the .pkg for this macOS (https://www.macports.org/install.php), or run: migrate admin --macports-pkg URL macports" ;;
        *[!A-Za-z0-9:/._~%+?=\&-]*) ST=blocked; DETAIL="the MacPorts installer URL has characters a URL does not need: $(clean "$CFG_MACPORTSPKGURL")" ;;
        https://*) DETAIL="install MacPorts from $CFG_MACPORTSPKGURL (only if Apple confirms the MacPorts project signed it)" ;;
        *) ST=blocked; DETAIL="the MacPorts installer URL must start with https:// ($(clean "$CFG_MACPORTSPKGURL"))" ;;
      esac ;;
    ports)
      if ! ports_load; then ST=blocked; DETAIL="$PORT_BAD; nothing was installed"; return 0; fi
      if [ "$N_PORTS" -eq 0 ]; then ST="done"; DETAIL="no ports are listed"; return 0; fi
      if [ ! -x "$PORT_BIN" ]; then
        # shellcheck disable=SC2046  # port names are checked: letters, digits and ._- only
        DETAIL="install $N_PORTS port(s) with MacPorts, once it is installed: $(list $(printf '%s\n' "$PORT_LINES" | awk '{ print $1 }'))"
        return 0
      fi
      missing="$(ports_missing)"
      if [ -z "$missing" ]; then ST="done"; DETAIL="all $N_PORTS listed port(s) are installed"; return 0; fi
      n="$(printf '%s\n' "$missing" | grep -c .)"
      # shellcheck disable=SC2046  # port names are checked: letters, digits and ._- only
      DETAIL="install $n port(s) with MacPorts: $(list $(printf '%s\n' "$missing" | awk '{ print $1 }'))" ;;
    touchid-sudo)
      if [ ! -f "$PAM_DIR/sudo" ]; then ST=blocked; DETAIL="this Mac has no $(show "$PAM_DIR/sudo")"; return 0; fi
      if tid_active "$PAM_DIR/sudo_local" || tid_active "$PAM_DIR/sudo"; then ST="done"; DETAIL="on"; return 0; fi
      t="$(tid_target)"
      if [ -L "$t" ]; then ST=blocked; DETAIL="$(show "$t") is a link, so it is left alone"; return 0; fi
      DETAIL="add one line to $(show "$t") so sudo accepts your fingerprint (backed up first)" ;;
    hosts)
      if ! hosts_load; then ST=blocked; DETAIL="$HOSTS_BAD in $(tilde "$HOSTS_DATA"); nothing was changed"; return 0; fi
      if [ "$N_HOSTS" -eq 0 ]; then ST="done"; DETAIL="the old Mac had no entries of its own"; return 0; fi
      if [ ! -f "$HOSTS_FILE" ]; then ST=blocked; DETAIL="this Mac has no $(show "$HOSTS_FILE")"; return 0; fi
      if [ -L "$HOSTS_FILE" ]; then ST=blocked; DETAIL="$(show "$HOSTS_FILE") is a link, so it is left alone"; return 0; fi
      missing="$(hosts_missing)"
      if [ -z "$missing" ]; then ST="done"; DETAIL="all $N_HOSTS entr$([ "$N_HOSTS" -eq 1 ] && echo y || echo ies) from the old Mac are there"; return 0; fi
      n="$(printf '%s\n' "$missing" | grep -c .)"
      names="$(printf '%s\n' "$missing" | cut -f2)"
      # shellcheck disable=SC2086  # host names are checked: letters, digits and ._- only
      DETAIL="add $n entr$([ "$n" -eq 1 ] && echo y || echo ies) to $(show "$HOSTS_FILE") (backed up first): $(list $names)" ;;
    swiftdialog)
      if dialog_present; then ST="done"; DETAIL="installed"
      else DETAIL="install swiftDialog, for the guided setup window (only if Apple confirms its developer signed it)"; fi ;;
  esac
  return 0
}

# ----------------------------------------------------------------------------
# The password: asked once per batch, forgotten at the end
# ----------------------------------------------------------------------------
SESSION=0
KA_PID=""
KA_DIR=""
QUIET_AFTER=""

has_tty() {
  if [ -n "$SYS" ]; then [ "${MIGRATE_TEST_NO_TTY:-0}" != "1" ]; return; fi
  ( : < /dev/tty ) 2>/dev/null
}

# Keep sudo's timestamp alive while a long step runs (a Homebrew install can take
# longer than sudo remembers a password). It stops when the batch ends, or within
# a second if this script is gone.
keepalive_start() {
  local parent=$$ stop
  KA_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mm-admin.XXXXXX")" || return 0
  stop="$KA_DIR/stop"
  (
    i=0
    while [ ! -e "$stop" ] && kill -0 "$parent" 2>/dev/null; do
      sleep 1; i=$((i + 1))
      if [ "$i" -ge 50 ]; then i=0; "$SUDO" -n -v 2>/dev/null || break; fi
    done
  ) &
  KA_PID=$!
}

keepalive_stop() {
  [ -n "$KA_PID" ] || return 0
  : > "$KA_DIR/stop"
  wait "$KA_PID" 2>/dev/null
  rm -rf "$KA_DIR"
  KA_PID=""; KA_DIR=""
}

# session_begin N [WHAT] -> forget any earlier password, then ask for it once.
session_begin() {
  if ! has_tty; then
    fail "the admin steps need your password, and there is no terminal to ask for it. Run this from Terminal."
    return 2
  fi
  "$SUDO" -k 2>/dev/null
  log ""
  log "Your password is asked once, for what is listed above and nothing else. It is forgotten when that is done."
  if ! "$SUDO" -v -p "Password for ${2:-$1 admin step(s)} (Ctrl-C to stop; nothing has changed yet): "; then
    "$SUDO" -k 2>/dev/null
    return 1
  fi
  SESSION=1
  if [ -n "$QUIET_AFTER" ]; then
    # Creating the file tells the caller the password was given.
    exec >>"$QUIET_AFTER" 2>&1 </dev/null
  fi
  keepalive_start
  return 0
}

session_end() {
  [ "$SESSION" = "1" ] || return 0
  keepalive_stop
  "$SUDO" -k 2>/dev/null
  SESSION=0
  log "Your password has been forgotten again (sudo -k)."
}

as_root() { "$SUDO" -n -- "$@"; }

install_traps
trap 'session_end; drop_empty_run; cleanup_all' EXIT

# ----------------------------------------------------------------------------
# Backups and the undo journal: $(state_dir)/admin/admin-YYYYMMDD-HHMMSS/
# journal.tsv has one row per system file:
#   SYS <NEW|CHG> <path> <sha256 after> <backup path in the run or -> <mode before or -> <step> <mode after or ->
# ----------------------------------------------------------------------------
RUN=""
run_dir() {
  local root stamp name n=1
  [ -n "$RUN" ] && return 0
  ensure_private_state || return 1
  root="$(state_dir)/admin"
  mkdir -p "$root" && chmod 700 "$root" || return 1
  stamp="$(date +%Y%m%d-%H%M%S)"; name="admin-$stamp"
  while [ -e "$root/$name" ]; do n=$((n + 1)); name="admin-$stamp-$n"; done
  mkdir -p "$root/$name/backup" && chmod 700 "$root/$name" || return 1
  RUN="$root/$name"
}

# A run that recorded no change and holds no file (each of its changes failed before it
# was made) is removed when this exits: it has nothing to undo, and `migrate undo`
# would otherwise pick it as the newest run. A run that holds a backup is always kept.
drop_empty_run() {
  [ -n "$RUN" ] && [ -d "$RUN" ] || return 0
  [ -e "$RUN/journal.tsv" ] && return 0
  [ -n "$(find "$RUN" ! -type d 2>/dev/null | head -n 1)" ] && return 0
  rm -rf "$RUN" 2>/dev/null
  return 0
}

# unreplace DEST ORIGIN BACKUP MODE -> undo a replace_file right away: put BACKUP back
# (ORIGIN CHG) or remove DEST (ORIGIN NEW). 0 when DEST is as it was.
unreplace() {
  local dest="$1" tmp="$1.migration-machine.$$"
  if [ "$2" = "NEW" ]; then as_root /bin/rm -f "$dest"; [ ! -e "$dest" ]; return; fi
  if as_root /bin/cp "$3" "$tmp" && as_root /bin/chmod "$4" "$tmp" && as_root /bin/mv -f "$tmp" "$dest"; then
    [ "$(sha256_of "$dest" 2>/dev/null)" = "$(sha256_of "$3")" ]; return
  fi
  as_root /bin/rm -f "$tmp" 2>/dev/null
  return 1
}

# replace_file DEST NEW DEFAULT-MODE STEP -> put NEW in place of DEST as root, in one
# step (a copy next to it, then a rename), after backing DEST up. Never follows a link.
replace_file() {
  local dest="$1" new="$2" mode="$3" step="$4" origin=NEW rel="-" bmode="-" after amode tmp
  if [ -L "$dest" ]; then fail "$(show "$dest") is a link; it was not changed"; return 1; fi
  if ! run_dir; then fail "could not create a backup folder in $(tilde "$(state_dir)")/admin; $(show "$dest") was not changed"; return 1; fi
  if [ -e "$dest" ]; then
    origin=CHG; rel="backup/${dest#"$SYS"/}"
    if ! { mkdir -p "$(dirname "$RUN/$rel")" && cp "$dest" "$RUN/$rel"; } 2>>"$LOG"; then
      rm -f "$RUN/$rel" 2>/dev/null
      fail "could not back up $(show "$dest"); it was not changed"; return 1
    fi
    mode="$(mode_of "$dest")"; bmode="$mode"
  fi
  after="$(sha256_of "$new")"
  tmp="$dest.migration-machine.$$"
  if as_root /bin/cp "$new" "$tmp" && as_root /bin/chmod "$mode" "$tmp" && as_root /bin/mv -f "$tmp" "$dest"; then
    # The mode it was left with, so undo sees a chmod since as an edit too.
    amode="$(mode_of "$dest")"; [ -n "$amode" ] || amode="-"
    # A change undo does not know about could not be undone, so it does not stay.
    if ! { printf 'SYS\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$origin" "$dest" "$after" "$rel" "$bmode" "$step" "$amode" >> "$RUN/journal.tsv"; } 2>>"$LOG"; then
      if unreplace "$dest" "$origin" "$RUN/$rel" "$bmode"; then
        fail "could not record the change to $(show "$dest") for undo (in $(tilde "$RUN")), so it was put back as it was"
      elif [ "$origin" = "NEW" ]; then
        fail "could not record the change to $(show "$dest") for undo, nor remove it again; remove it with: sudo rm $(show "$dest")"
      else
        fail "could not record the change to $(show "$dest") for undo, nor put the old one back; it is in $(tilde "$RUN/$rel")"
      fi
      return 1
    fi
    if [ "$(sha256_of "$dest" 2>/dev/null)" != "$after" ]; then
      fail "$(show "$dest") does not hold what was written; check it (the old one is in $(tilde "$RUN"))"; return 1
    fi
    log "  changed $(show "$dest") (backed up; undo with: migrate undo)"
    return 0
  fi
  as_root /bin/rm -f "$tmp" 2>/dev/null
  # Nothing changed, so the backup just made is not needed.
  [ "$origin" = "CHG" ] && rm -f "$RUN/$rel" 2>/dev/null
  fail "could not write $(show "$dest"); it was not changed"
  return 1
}

# pkg_signed_by FILE TEAM -> 0 when Apple confirms FILE is a Developer ID installer
# package signed by TEAM and notarized.
pkg_signed_by() {
  local out first
  out="$("$PKGUTIL" --check-signature "$1" 2>&1)" || return 1
  printf '%s\n' "$out" | grep -q '^ *Status: signed by a developer certificate issued by Apple' || return 1
  first="$(printf '%s\n' "$out" | sed -n 's/^ *1\. //p' | head -n 1)"
  case "$first" in "Developer ID Installer: "*" ($2)") ;; *) return 1 ;; esac
  "$SPCTL" --assess --type install "$1" >/dev/null 2>&1
}

download() { "$CURL" --proto '=https' --tlsv1.2 -fsSL "$1" -o "$2" 2>>"$LOG"; }

# ----------------------------------------------------------------------------
# The steps. Each returns 0 when it is done afterwards, and says why when not.
# ----------------------------------------------------------------------------
do_command_line_tools() {
  local label
  # softwareupdate lists the tools only while this file exists.
  mkdir -p "$(dirname "$CLT_MARKER")" 2>/dev/null; : > "$CLT_MARKER"
  label="$("$SWU" -l 2>/dev/null | sed -n 's/^.*Label: \(Command Line Tools.*\)$/\1/p' | sort -V | tail -n 1)"
  case "$label" in *[!A-Za-z0-9._\(\)\ -]*) label="" ;; esac
  if [ -n "$label" ]; then
    log "  Installing $label (this can take a while)..."
    as_root /usr/sbin/softwareupdate -i "$label" --verbose 2>&1 | tee -a "$LOG"
  fi
  rm -f "$CLT_MARKER"
  clt_present && return 0
  "$XSEL" --install >/dev/null 2>&1
  fail "the Command Line Tools are not installed yet. Finish the window Apple opened, then run this again."
  return 1
}

# prep_ACTION -> the part of a step that needs no password: downloads, and the
# signature checks. It runs before the password is asked, so a package that is not
# genuine is refused before you are asked for anything.
prep_homebrew() {
  local f="$WORK/homebrew-install.sh"
  log "  Homebrew: downloading its official installer..."
  if ! download "$HB_URL" "$f" || [ "$(head -n 1 "$f" 2>/dev/null)" != "#!/bin/bash" ]; then
    fail "could not download Homebrew's installer from $HB_URL"; return 1
  fi
}

prep_macports() {
  local f="$WORK/MacPorts.pkg"
  log "  MacPorts: downloading $CFG_MACPORTSPKGURL ..."
  if ! download "$CFG_MACPORTSPKGURL" "$f"; then fail "could not download the MacPorts installer"; return 1; fi
  if ! pkg_signed_by "$f" "$TEAM_MACPORTS"; then
    fail "refused the MacPorts installer: Apple does not confirm the MacPorts project (team $TEAM_MACPORTS) signed it. Nothing was installed."
    return 1
  fi
  log "  MacPorts: signature checked (the MacPorts project, notarized by Apple)."
}

# Ports need MacPorts: installed already, or about to be in this batch. (TODO is
# the batch's list so far; MacPorts comes before ports in ORDER.)
prep_ports() {
  [ -x "$PORT_BIN" ] && return 0
  case " $TODO " in *" macports "*) return 0 ;; esac
  fail "MacPorts is not installed, so no port was installed"
  return 1
}

prep_swiftdialog() {
  local url f="$WORK/swiftDialog.pkg"
  url="$("$CURL" --proto '=https' --tlsv1.2 -fsSL "$DIALOG_API" 2>>"$LOG" \
    | grep -o 'https://github.com/swiftDialog/swiftDialog/releases/download/[^"]*\.pkg' | head -n 1)"
  case "$url" in
    https://github.com/swiftDialog/swiftDialog/releases/download/*) ;;
    *) fail "could not find swiftDialog's latest installer"; return 1 ;;
  esac
  case "$url" in *[!A-Za-z0-9:/._+-]*) fail "unexpected swiftDialog download address"; return 1 ;; esac
  log "  swiftDialog: downloading $url ..."
  if ! download "$url" "$f"; then fail "could not download swiftDialog"; return 1; fi
  if ! pkg_signed_by "$f" "$TEAM_SWIFTDIALOG"; then
    fail "refused the swiftDialog installer: Apple does not confirm its developer (team $TEAM_SWIFTDIALOG) signed it. Nothing was installed."
    return 1
  fi
  log "  swiftDialog: signature checked (its developer, notarized by Apple)."
}

do_homebrew() {
  local f="$WORK/homebrew-install.sh"
  log "  Running Homebrew's installer. It uses the password you just gave, and asks for nothing else."
  NONINTERACTIVE=1 /bin/bash "$f" 2>&1 | tee -a "$LOG"
  brew_present && return 0
  fail "Homebrew's installer did not finish (see above)"
  return 1
}

do_macports() {
  local f="$WORK/MacPorts.pkg"
  log "  Installing the checked package..."
  as_root /usr/sbin/installer -pkg "$f" -target / 2>&1 | tee -a "$LOG"
  if [ ! -x "$PORT_BIN" ]; then fail "the MacPorts installer did not finish (see above)"; return 1; fi
  as_root "$PORT_BIN" -v selfupdate 2>&1 | tee -a "$LOG" || warn "MacPorts could not update its port list; run 'port selfupdate' with sudo later"
  return 0
}

do_ports() {
  local line bad=0 args
  if ! ports_load || [ ! -x "$PORT_BIN" ]; then fail "MacPorts is not installed, so no port was installed"; return 1; fi
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    log "  port install $line"
    # shellcheck disable=SC2206  # checked words: a port name and +/-variants
    args=($line)
    as_root "$PORT_BIN" -N install "${args[@]}" 2>&1 | tee -a "$LOG" || bad=$((bad + 1))
  done <<EOF
$(ports_missing)
EOF
  if [ "$bad" -gt 0 ]; then fail "$bad port(s) did not install (see above)"; return 1; fi
  line="$(ports_missing | awk '{ print $1 }' | tr '\n' ' ')"
  if [ -n "${line% }" ]; then
    fail "MacPorts finished, but these are still not active with the variants listed: ${line% }"; return 1
  fi
  return 0
}

do_touchid_sudo() {
  local t new="$WORK/pam"
  t="$(tid_target)"
  if [ "$t" = "$PAM_DIR/sudo_local" ] && [ ! -f "$t" ]; then
    printf '# sudo_local: local config file which survives system update and is included for sudo\n# Added by migration-machine: use Touch ID for sudo.\n%s\n' "$TID_LINE" > "$new"
  else
    # Before the first auth rule that can decide (a password rule that succeeds
    # ends the chain, so Touch ID after it would never be asked). Optional rules
    # such as pam_reattach stay in front of it.
    awk -v l="$TID_LINE" '
      !done && $1 == "auth" && $2 != "optional" { print l; done = 1 }
      { print }
      END { if (!done) print l }' "$t" > "$new"
  fi
  replace_file "$t" "$new" 444 touchid-sudo || return 1
  tid_active "$t" && return 0
  fail "Touch ID for sudo is still off"
  return 1
}

do_hosts() {
  local new="$WORK/hosts"
  hosts_load || { fail "$HOSTS_BAD"; return 1; }
  {
    awk -v b="$HOSTS_BEGIN" -v e="$HOSTS_END" '
      $0 == b { inblock = 1; next }
      inblock { if ($0 == e) inblock = 0; next }
      { print }' "$HOSTS_FILE"
    printf '%s\n' "$HOSTS_BEGIN"
    hosts_missing outside | awk -F'\t' '
      { if (!($1 in names)) order[++n] = $1; names[$1] = names[$1] " " $2 }
      END { for (i = 1; i <= n; i++) print order[i] names[order[i]] }'
    printf '%s\n' "$HOSTS_END"
  } > "$new"
  replace_file "$HOSTS_FILE" "$new" 644 hosts || return 1
  [ -z "$(hosts_missing)" ] && return 0
  fail "some entries are still missing from $(show "$HOSTS_FILE")"
  return 1
}

do_swiftdialog() {
  local f="$WORK/swiftDialog.pkg"
  log "  Installing the checked package..."
  as_root /usr/sbin/installer -pkg "$f" -target / 2>&1 | tee -a "$LOG"
  dialog_present && return 0
  fail "the swiftDialog installer did not finish (see above)"
  return 1
}

# ----------------------------------------------------------------------------
# Plan and batch
# ----------------------------------------------------------------------------
# in_order ACTION... -> the actions in catalogue order, each once.
in_order() {
  local a out=""
  for a in $ORDER; do
    case " $* " in *" $a "*) out="${out:+$out }$a" ;; esac
  done
  printf '%s\n' "$out"
}

NEEDED=""; N_NEEDED=0; N_BLOCKED=0

# show_plan MODE ACTION... -> prints the plan and sets NEEDED / N_NEEDED / N_BLOCKED.
# MODE is "plan" (a step that cannot be done is a warning) or "run" (it is a failure).
show_plan() {
  local how="$1" a d i=0 needed_rows="" blocked_rows="" done_list=""
  shift
  NEEDED=""; N_NEEDED=0; N_BLOCKED=0
  section "Admin steps"
  for a in "$@"; do
    status "$a"
    case "$ST" in
      needed)  N_NEEDED=$((N_NEEDED + 1)); NEEDED="${NEEDED:+$NEEDED }$a"; needed_rows="$needed_rows$a$TAB$DETAIL$NL" ;;
      blocked) N_BLOCKED=$((N_BLOCKED + 1)); blocked_rows="$blocked_rows$a$TAB$DETAIL$NL" ;;
      done)    done_list="${done_list:+$done_list, }$(title "$a") ($DETAIL)" ;;
    esac
  done
  if [ "$N_NEEDED" -gt 0 ]; then
    log "$N_NEEDED step(s) need your password:"
    while IFS="$TAB" read -r a d; do
      [ -n "$a" ] || continue
      i=$((i + 1)); log "  $i. $(title "$a"): $d"
    done <<EOF
$needed_rows
EOF
  fi
  while IFS="$TAB" read -r a d; do
    [ -n "$a" ] || continue
    if [ "$how" = "run" ]; then fail "cannot do $(title "$a"): $d"; else warn "cannot do $(title "$a"): $d"; fi
  done <<EOF
$blocked_rows
EOF
  [ -n "$done_list" ] && log "Already done: $done_list"
  [ "$N_NEEDED" -eq 0 ] && log "Nothing here needs your password."
  return 0
}

# batch ACTION... -> show the plan, download and check what it can without a password,
# ask for the password once, do the steps, forget it.
batch() {
  local a ok="" notok="" n rc=0 names="" n_todo=0 prep said=0
  TODO=""
  show_plan run "$@"
  if [ "$N_NEEDED" -eq 0 ]; then
    finish_code; return $?
  fi
  make_private_tmp WORK mm-admin || { fail "could not create a private temp folder"; return "$EXIT_FAIL"; }
  for a in $NEEDED; do
    prep="prep_$(printf '%s' "$a" | tr '-' '_')"
    if ! type "$prep" >/dev/null 2>&1; then TODO="${TODO:+$TODO }$a"; continue; fi
    [ "$said" -eq 1 ] || { log ""; log "Getting ready (no password needed for this part):"; said=1; }
    if "$prep"; then TODO="${TODO:+$TODO }$a"; else notok="${notok:+$notok, }$(title "$a")"; fi
  done
  for a in $TODO; do n_todo=$((n_todo + 1)); done
  if [ "$n_todo" -eq 0 ]; then
    section "Admin steps: result"
    log "Not done: $notok (see above). No password was asked."
    finish_code; return $?
  fi
  session_begin "$n_todo" || rc=$?
  if [ "$rc" -ne 0 ]; then
    for a in $TODO; do names="${names:+$names, }$(title "$a")"; done
    [ "$rc" -eq 1 ] && fail "no password was given, so none of these ran: $names"
    return "$EXIT_FAIL"
  fi
  n=0
  for a in $TODO; do
    n=$((n + 1))
    log ""
    log "[$n/$n_todo] $(title "$a")"
    status "$a"
    if [ "$ST" = "done" ]; then log "  already done"; ok="${ok:+$ok, }$(title "$a")"; continue; fi
    if [ "$ST" = "blocked" ]; then fail "cannot do $(title "$a"): $DETAIL"; notok="${notok:+$notok, }$(title "$a")"; continue; fi
    if "do_$(printf '%s' "$a" | tr '-' '_')"; then
      log "  done"; ok="${ok:+$ok, }$(title "$a")"
    else
      notok="${notok:+$notok, }$(title "$a")"
    fi
  done
  session_end
  section "Admin steps: result"
  [ -n "$ok" ] && log "Done: $ok"
  [ -n "$notok" ] && log "Not done: $notok (see above)"
  [ -n "$RUN" ] && log "System files were backed up to $(tilde "$RUN"). To put them back: migrate undo"
  finish_code
}

# ----------------------------------------------------------------------------
# Undo (called by `migrate undo` for admin runs)
# ----------------------------------------------------------------------------
say() { printf '  %-8s %s%s\n' "$1" "$2" "${3:+  $3}" | tee -a "$LOG"; }

# undo_runs DRY FORCE RUN-DIR... -> put back the system files the runs changed, newest
# run first. Asks for the password once for all of them (not when DRY).
#
# Everything is planned before anything changes. A file two runs changed is checked,
# for the older run, against what undoing the newer one will leave (PLANNED: its sha256
# and mode, or - when it will be gone), not against what is there now.
PLANNED=""
TALLY=""
planned() { D="$1" awk -F'\t' 'BEGIN { d = ENVIRON["D"] } $1 == d { v = $2 "\t" $3; f = 1 } END { if (f) print v; else exit 1 }' <<EOF
$PLANNED
EOF
}
tally() { TALLY="$TALLY$1$TAB$2$NL"; }
tally_n() { printf '%s' "$TALLY" | R="$1" awk -F'\t' -v k="$2" 'BEGIN { r = ENVIRON["R"] } $1 == r && $2 == k { n++ } END { print n + 0 }'; }
# save_current FILE RUN -> copy FILE to RUN/undo-overwritten/ (a new name if taken).
save_current() {
  local base dst n=1
  base="$2/undo-overwritten/${1#"$SYS"/}"; dst="$base"
  while [ -e "$dst" ]; do n=$((n + 1)); dst="$base.$n"; done
  mkdir -p "$(dirname "$dst")" && cp "$1" "$dst"
}

undo_runs() {
  local dry="$1" force="$2" r origin dest after rel bmode step amode cur cmode pmode edited bsha ops="" n=0 verb note run k now nmode
  local removed=0 restored=0 kept=0 same=0 failed=0
  shift 2
  for r in "$@"; do
    [ -f "$r/journal.tsv" ] || { fail "$(basename "$r") has no journal, so it cannot be undone"; tally "$r" FAILED; continue; }
    section "$([ "$dry" = 1 ] && echo 'Would undo' || echo 'Undoing') $(basename "$r") (admin steps)"
    while IFS="$TAB" read -r origin dest after rel bmode step amode; do
      [ -n "$dest" ] || continue
      if [ -f "$r/undo-files.done" ] && grep -qxF -- "$dest" "$r/undo-files.done"; then tally "$r" SAME; continue; fi
      if cur="$(planned "$dest")"; then
        cmode="${cur#*"$TAB"}"; cur="${cur%%"$TAB"*}"
        [ "$cur" = "-" ] && cur=""
      else
        if [ -L "$dest" ]; then say "KEEP" "$(show "$dest")" "(is a link now; left alone)"; tally "$r" KEEP; continue; fi
        cur=""; cmode=""
        if [ -e "$dest" ]; then cur="$(sha256_of "$dest")"; cmode="$(mode_of "$dest")"; fi
      fi
      [ -n "$cmode" ] || cmode="-"
      bsha=""
      if [ "$origin" = "CHG" ]; then
        if [ ! -f "$r/$rel" ]; then fail "the backup of $(show "$dest") is missing; it was not changed"; tally "$r" FAILED; continue; fi
        bsha="$(sha256_of "$r/$rel")"
      fi
      if { [ "$origin" = "NEW" ] && [ -z "$cur" ]; } || { [ "$origin" = "CHG" ] && [ "$cur" = "$bsha" ]; }; then
        tally "$r" SAME; [ "$dry" = 1 ] || printf '%s\n' "$dest" >> "$r/undo-files.done"; continue
      fi
      note=""; edited=0
      [ "$cur" != "$after" ] && edited=1
      # A chmod since the step set it is an edit too (same bytes, other permissions).
      [ "$amode" != "-" ] && [ "$cmode" != "-" ] && [ "$cmode" != "$amode" ] && edited=1
      if [ "$edited" = 1 ]; then
        if [ "$force" != "1" ]; then
          say "KEEP" "$(show "$dest")" "(changed since $step set it; --force to put the old one back, the current one is saved first)"
          tally "$r" KEEP; continue
        fi
        note="(changed since; the current one is saved first)"
      fi
      pmode="-"
      if [ "$origin" = "NEW" ]; then
        verb=REMOVE
      else
        verb=RESTORE; pmode="$bmode"; [ "$pmode" = "-" ] && pmode="$(mode_of "$r/$rel")"
      fi
      [ "$dry" = 1 ] && { say "$verb" "$(show "$dest")" "$note"; tally "$r" "$verb"; }
      ops="$ops$verb$TAB$r$TAB$dest$TAB$rel$TAB$bmode$TAB${cur:--}$TAB$cmode$TAB$edited$NL"
      PLANNED="$PLANNED$dest$TAB${bsha:--}$TAB${pmode:--}$NL"
      n=$((n + 1))
    done <<EOF
$(awk -F'\t' '$1 == "SYS" { row[++k] = $2 "\t" $3 "\t" $4 "\t" $5 "\t" $6 "\t" $7 "\t" ($8 == "" ? "-" : $8) } END { for (i = k; i >= 1; i--) print row[i] }' "$r/journal.tsv")
EOF
  done

  if [ "$dry" != 1 ] && [ "$n" -gt 0 ]; then
    log ""
    log "$n system file(s) to put back:"
    printf '%s' "$ops" | while IFS="$TAB" read -r verb run dest _; do log "  $verb $(show "$dest")"; done
    if ! session_begin "$n" "putting back $n system file(s)"; then
      fail "no password was given, so no system file was put back"
      TALLY="$TALLY$(printf '%s' "$ops" | awk -F'\t' 'NF { print $2 "\tFAILED" }')$NL"; ops=""
    fi
    while IFS="$TAB" read -r verb run dest rel bmode cur cmode edited; do
      [ -n "$dest" ] || continue
      # The plan for an older run assumed the newer runs' steps worked. If one did
      # not (or the file or its permissions changed meanwhile), this one is not safe
      # to do either.
      now=""; nmode=""
      if [ -e "$dest" ]; then now="$(sha256_of "$dest")"; nmode="$(mode_of "$dest")"; fi
      if [ -L "$dest" ] || [ "${now:--}" != "$cur" ] || { [ "$cmode" != "-" ] && [ "${nmode:--}" != "$cmode" ]; }; then
        fail "$(show "$dest") is not as expected (it changed, or putting back a newer run's version failed); it was not changed"
        tally "$run" FAILED; continue
      fi
      if [ "$edited" = 1 ] && [ -e "$dest" ]; then
        if ! save_current "$dest" "$run" 2>>"$LOG"; then
          fail "could not save the current $(show "$dest") first; it was not changed"; tally "$run" FAILED; continue
        fi
      fi
      if [ "$verb" = "REMOVE" ]; then
        if as_root /bin/rm -f "$dest"; then say REMOVE "$(show "$dest")"; tally "$run" REMOVE; printf '%s\n' "$dest" >> "$run/undo-files.done"
        else fail "could not remove $(show "$dest")"; tally "$run" FAILED; fi
      else
        [ "$bmode" = "-" ] && bmode="$(mode_of "$run/$rel")"
        if as_root /bin/cp "$run/$rel" "$dest.migration-machine.$$" && as_root /bin/chmod "$bmode" "$dest.migration-machine.$$" \
           && as_root /bin/mv -f "$dest.migration-machine.$$" "$dest"; then
          say RESTORE "$(show "$dest")"; tally "$run" RESTORE; printf '%s\n' "$dest" >> "$run/undo-files.done"
        else
          as_root /bin/rm -f "$dest.migration-machine.$$" 2>/dev/null
          fail "could not put back $(show "$dest")"; tally "$run" FAILED
        fi
      fi
    done <<EOF
$ops
EOF
    session_end
  fi

  for r in "$@"; do
    k="$(tally_n "$r" FAILED)"
    removed=$((removed + $(tally_n "$r" REMOVE))); restored=$((restored + $(tally_n "$r" RESTORE)))
    kept=$((kept + $(tally_n "$r" KEEP))); same=$((same + $(tally_n "$r" SAME))); failed=$((failed + k))
    if [ "$dry" != 1 ] && [ "$k" -eq 0 ]; then
      printf '%s removed=%s restored=%s kept=%s prefs=0 repos=0\n' "$(date '+%Y-%m-%dT%H:%M:%S')" \
        "$(tally_n "$r" REMOVE)" "$(tally_n "$r" RESTORE)" "$(tally_n "$r" KEEP)" > "$r/undone"
    fi
  done
  [ -n "${MM_ADMIN_COUNTS:-}" ] && printf '%s %s %s %s %s\n' "$removed" "$restored" "$kept" "$same" "$failed" > "$MM_ADMIN_COUNTS"
  [ "$failed" -gt 0 ] && return "$EXIT_FAIL"
  [ "$kept" -gt 0 ] && return "$EXIT_WARN"
  return "$EXIT_OK"
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------
# actions_for RUN -> the admin step a manifest step needs, from a fixed table keyed
# by the step's script (and the package manager). A manifest cannot add to it.
# RUN is resolved first, so "steps//hosts.sh", "./steps/hosts.sh" or a link to it
# all count as steps/hosts.sh.
actions_for() {
  local p root l i=0
  root="$(cd -P "$LIB_DIR/.." && pwd)"
  case "$1" in /*) p="$1" ;; *) p="$root/$1" ;; esac
  while [ -L "$p" ] && [ "$i" -lt 40 ]; do
    l="$(readlink "$p")"; i=$((i + 1))
    case "$l" in /*) p="$l" ;; *) p="$(dirname "$p")/$l" ;; esac
  done
  [ "$(cd -P "$(dirname "$p")" 2>/dev/null && pwd)" = "$root/steps" ] || return 0
  case "$(basename "$p")" in
    xcode-clt.sh)       echo command-line-tools ;;
    package-manager.sh) case "${CFG_PACKAGEMANAGER:-brew}" in brew) echo homebrew ;; port) echo macports ;; esac ;;
    packages.sh)        [ "${CFG_PACKAGEMANAGER:-brew}" = port ] && echo ports ;;
    touchid-sudo.sh)    echo touchid-sudo ;;
    hosts.sh)           echo hosts ;;
  esac
  return 0
}

do_list() {
  local a
  section "Admin steps"
  for a in $ORDER; do
    status "$a"
    printf '  %-20s %-8s %s\n' "$a" "$ST" "$DETAIL" | tee -a "$LOG"
  done
  log ""
  log "To do one: migrate admin STEP (it lists what will change, then asks for your password once)."
  return 0
}

main() {
  local mode=run acts=() a dry=0 force=0 dirs=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --list)          mode=list ;;
      --plan)          mode=plan ;;
      --dry-run)       dry=1; [ "$mode" = undo ] || mode=plan ;;
      --macports-pkg)  shift; export CFG_MACPORTSPKGURL="${1:-}" ;;
      --quiet-after)   shift; QUIET_AFTER="${1:-}"
                       [ -n "$QUIET_AFTER" ] || { echo "--quiet-after needs a file" >&2; exit "$EXIT_USAGE"; } ;;
      --check)         mode=check ;;
      --status)        mode=status ;;
      --step)          mode=step ;;
      --actions-for)   shift; actions_for "${1:-}"; exit 0 ;;
      --forget)        "$SUDO" -k 2>/dev/null; exit 0 ;;
      --undo-run)      mode=undo ;;
      --force)         force=1 ;;
      -h|--help)       usage; exit 0 ;;
      -*)              echo "Unknown argument: $1" >&2; exit "$EXIT_USAGE" ;;
      *)
        if [ "$mode" = undo ]; then dirs+=("$1")
        elif is_action "$1"; then acts+=("$1")
        else echo "Unknown admin step: $1 (one of: $ORDER)" >&2; exit "$EXIT_USAGE"; fi ;;
    esac
    shift
  done

  case "$mode" in
    undo)
      [ "${#dirs[@]}" -gt 0 ] || { echo "--undo-run needs a run folder" >&2; exit "$EXIT_USAGE"; }
      undo_runs "$dry" "$force" "${dirs[@]}"; exit $? ;;
  esac
  if [ "${#acts[@]}" -eq 0 ]; then
    case "$mode" in
      run|list|plan) do_list; exit 0 ;;
      *) echo "Which admin step? One of: $ORDER" >&2; exit "$EXIT_USAGE" ;;
    esac
  fi
  case "$mode" in
    list) do_list; exit 0 ;;
    check)
      for a in "${acts[@]}"; do status "$a"; [ "$ST" = "done" ] || exit 1; done
      exit 0 ;;
    status)
      status "${acts[0]}"; printf '%s\t%s\n' "$ST" "$DETAIL"; exit 0 ;;
    plan)
      # shellcheck disable=SC2046
      show_plan plan $(in_order "${acts[@]}")
      if [ "$N_BLOCKED" -gt 0 ]; then exit "$EXIT_WARN"; fi
      exit 0 ;;
    step)
      # A manifest step: done already, or (inside `migrate provision`, which offers every
      # admin step once at the start) report it, or (run on its own) a batch of one.
      a="${acts[0]}"
      status "$a"
      if [ "$ST" = "done" ]; then log "$(title "$a"): already done ($DETAIL)."; exit 0; fi
      if [ "$ST" = blocked ]; then fail "cannot do $(title "$a"): $DETAIL"; exit "$EXIT_FAIL"; fi
      if [ "${MIGRATE_ADMIN_SKIPPED:-0}" = "1" ]; then
        fail "$(title "$a") needs your password and was skipped (--no-admin). To do it later: migrate admin $a"; exit "$EXIT_FAIL"
      fi
      if [ "${MIGRATE_ADMIN_BATCH:-0}" = "1" ]; then
        fail "$(title "$a") is not done. It needs your password, which a run asks for only once, at the start. To try again: migrate admin $a"
        exit "$EXIT_FAIL"
      fi
      batch "$a"; exit $? ;;
    run)
      # shellcheck disable=SC2046
      batch $(in_order "${acts[@]}"); exit $? ;;
  esac
}

main "$@"
