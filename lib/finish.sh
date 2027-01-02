#!/usr/bin/env bash
#
# finish.sh - the steps only you can do, then the final report. RUN THIS ON THE NEW MAC.
#
# Apple does not let a script turn on Full Disk Access, Accessibility, Screen
# Recording or Input Monitoring for an app, or sign you in to iCloud and the App
# Store, and sign-ins that keep their token in the Keychain do not move with your
# files. finish goes through each of these that the old Mac had. For every item it
# shows what it will do, opens the right page of System Settings or runs the sign-in
# command, then checks that it worked. At the end it writes a report of what moved,
# what is not in place yet and what still needs you.
#
# Usage:
#   migrate finish            # go through the open items, then write the report
#   migrate finish --list     # only show the checklist (changes nothing)
#   migrate finish --reset    # forget the items you marked as done or skipped
#   migrate finish --offline  # do not ask GitHub whether a saved sign-in still works
#
# At each item: Enter = do it (or check it again), s = skip it (not needed on this
# Mac), q = stop for now. Run it again any time: it picks up where you left off.
#
# Exit codes: 0 every item is done or skipped | 3 items still need you
#             | 1 something failed | 2 bad usage

# shellcheck disable=SC2088  # "~" in messages is display text
set -o pipefail
umask 077

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

MODE=walk
ONLINE_CHECK=""
usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --list)   MODE=list ;;
    --reset)  MODE=reset ;;
    --status) MODE=status ;;   # for doctor: one line per item, changes nothing
    --offline) ONLINE_CHECK=0 ;;
    --online)  ONLINE_CHECK=1 ;;  # for doctor --online
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
# A saved GitHub sign-in is checked with GitHub itself (a token can be expired or
# revoked). doctor stays offline unless you ask for doctor --online.
if [ -z "$ONLINE_CHECK" ]; then
  if [ "$MODE" = status ]; then ONLINE_CHECK=0; else ONLINE_CHECK=1; fi
fi

: "${MIGRATION_DATA:=$HOME/migration-data}"
BASE="$MIGRATION_DATA"
MANIFEST="$BASE/manifest"
LIST="$MANIFEST/finish-list.tsv"

# shellcheck source=common.sh
. "$LIB_DIR/common.sh"
# shellcheck source=integrity.sh
. "$LIB_DIR/integrity.sh"
# shellcheck source=checklist.sh
. "$LIB_DIR/checklist.sh"

install_traps

MARKS="$(state_dir)/finish.tsv"
REPORT="$(state_dir)/finish-report.txt"

say() { printf '%s\n' "$*"; }

# ----------------------------------------------------------------------------
# The list, and proof that it is the one capture wrote
# ----------------------------------------------------------------------------
# list_check -> 0 sealed | 1 changed, added or removed after the capture | 2 cannot tell.
# Sets LIST_PROBLEM. finish runs commands built from this list, so a list that
# changed after the capture is refused, not used.
LIST_PROBLEM=""
list_check() {
  local sums="$BASE/SHA256SUMS" want
  if [ ! -f "$sums" ]; then
    [ -f "$LIST" ] || return 0
    LIST_PROBLEM="there is no SHA256SUMS in the data folder, so finish cannot prove the list is the one capture wrote. Run migrate verify"
    return 2
  fi
  want="$(awk '$2 == "manifest/finish-list.tsv" { print $1; exit }' "$sums")"
  if [ ! -f "$LIST" ]; then
    [ -z "$want" ] && return 0
    LIST_PROBLEM="manifest/finish-list.tsv is missing from the data folder, but the capture wrote one"
    return 1
  fi
  if [ -z "$want" ]; then
    LIST_PROBLEM="manifest/finish-list.tsv was added after the capture (it is not in SHA256SUMS)"
    return 1
  fi
  if [ "$(_int_sha_stdin < "$LIST")" != "$want" ]; then
    LIST_PROBLEM="manifest/finish-list.tsv changed after the capture (it does not match SHA256SUMS)"
    return 1
  fi
  return 0
}

IT_ID=(); IT_KIND=(); IT_A=(); IT_B=(); IT_C=(); IT_D=()
SEEN_IDS=""
N_BAD=0
add_item() {
  case "$NL$SEEN_IDS" in *"$NL$1$NL"*) return 0 ;; esac
  SEEN_IDS="$SEEN_IDS$1$NL"
  IT_ID+=("$1"); IT_KIND+=("$2"); IT_A+=("${3:-}"); IT_B+=("${4:-}"); IT_C+=("${5:-}"); IT_D+=("${6:-}")
}

# perm_row_ok TYPE CLIENT NAME
perm_row_ok() {
  cl_name_ok "$3" || return 1
  case "$1" in
    0) cl_ok "$CL_RE_BUNDLE" "$2" ;;
    1) case "$2" in /*|"~/"*) ;; *) return 1 ;; esac
       cl_path_client_ok "$(cl_path_expand "$2")" ;;
    *) return 1 ;;
  esac
}

# signin_row_ok KIND VALUE EXTRA
signin_row_ok() {
  case "$1" in
    gh)     cl_ok "$CL_RE_HOST" "$2" && { [ -z "$3" ] || cl_ok "$CL_RE_USER" "$3"; } ;;
    aws)    case "$2" in
              sso-session:*) cl_ok "$CL_RE_AWSNAME" "${2#sso-session:}" ;;
              profile:*)     cl_ok "$CL_RE_AWSNAME" "${2#profile:}" ;;
              *) false ;;
            esac && { [ -z "$3" ] || cl_ok "$CL_RE_URL" "$3"; } ;;
    docker) cl_ok "$CL_RE_REGISTRY" "$2" && [ -z "$3" ] ;;
    *) return 1 ;;
  esac
}

# load_items -> the items, in the order you do them: app permissions (Full Disk Access
# first, so finish can check the rest), iCloud, the App Store, then the sign-ins.
load_items() {
  local k f1 f2 f3 f4 svc unread=0 keychain=0 browser=0 mas
  if [ -f "$LIST" ]; then
    while IFS="$TAB" read -r k f1 f2 f3 f4; do
      case "$k" in
        ""|\#*) ;;
        perm)   { cl_service_known "$f1" && perm_row_ok "$f2" "$f3" "$f4"; } || N_BAD=$((N_BAD + 1)) ;;
        signin) signin_row_ok "$f1" "$f2" "$f3" || N_BAD=$((N_BAD + 1)) ;;
        note)   case "$f1" in
                  permissions-unread) unread=1 ;;
                  keychain-review) keychain=1 ;;
                  browser-review) browser=1 ;;
                esac ;;
        *)      N_BAD=$((N_BAD + 1)) ;;
      esac
    done < "$LIST"
    for svc in $CL_SERVICES; do
      while IFS="$TAB" read -r k f1 f2 f3 f4; do
        [ "$k" = perm ] && [ "$f1" = "$svc" ] && perm_row_ok "$f2" "$f3" "$f4" || continue
        add_item "perm:$svc:$f3" perm "$svc" "$f2" "$f3" "$f4"
      done < "$LIST"
    done
  else
    unread=1
  fi
  [ "$unread" = 1 ] && add_item permreview permreview
  add_item icloud icloud
  [ "$keychain" = 1 ] && add_item keychain keychain
  [ "$browser" = 1 ] && add_item browser browser
  mas="$(grep -c '^[[:space:]]*mas[[:space:]]' "$MANIFEST/Brewfile" 2>/dev/null)"
  [ "${mas:-0}" -gt 0 ] && add_item appstore appstore "$mas"
  [ -f "$LIST" ] || return 0
  for svc in gh aws docker; do
    while IFS="$TAB" read -r k f1 f2 f3; do
      [ "$k" = signin ] && [ "$f1" = "$svc" ] && signin_row_ok "$f1" "$f2" "$f3" || continue
      add_item "$svc:$f2" "$svc" "$f2" "$f3"
    done < "$LIST"
  done
}

# ----------------------------------------------------------------------------
# What each item is, and what doing it means
# ----------------------------------------------------------------------------
svc_label() {
  case "$1" in
    kTCCServiceSystemPolicyAllFiles) echo "Full Disk Access" ;;
    kTCCServiceAccessibility)        echo "Accessibility" ;;
    kTCCServiceScreenCapture)        echo "Screen Recording" ;;
    kTCCServiceListenEvent)          echo "Input Monitoring" ;;
  esac
}
svc_anchor() {
  case "$1" in
    kTCCServiceSystemPolicyAllFiles) echo "Privacy_AllFiles" ;;
    kTCCServiceAccessibility)        echo "Privacy_Accessibility" ;;
    kTCCServiceScreenCapture)        echo "Privacy_ScreenCapture" ;;
    kTCCServiceListenEvent)          echo "Privacy_ListenEvent" ;;
  esac
}
svc_why() {
  case "$1" in
    kTCCServiceSystemPolicyAllFiles) echo "read the files macOS keeps private (Mail, Messages, Safari, other apps' data)" ;;
    kTCCServiceAccessibility)        echo "control your Mac (move windows, type, click)" ;;
    kTCCServiceScreenCapture)        echo "see and record your screen" ;;
    kTCCServiceListenEvent)          echo "read your keyboard and mouse" ;;
  esac
}

is_docker_hub() { case "$1" in https://index.docker.io/v1/|index.docker.io|docker.io|registry-1.docker.io) return 0 ;; esac; return 1; }

item_label() {
  local i="$1"
  case "${IT_KIND[$i]}" in
    perm)       printf '%s for %s' "$(svc_label "${IT_A[$i]}")" "${IT_D[$i]}" ;;
    permreview) printf 'App permissions (the old Mac'"'"'s list could not be read)' ;;
    icloud)     printf 'iCloud: sign in with your Apple Account' ;;
    keychain)   printf 'Keychain: confirm passwords and certificate identities' ;;
    browser)    printf 'Browsers: confirm each profile, bookmarks and extensions' ;;
    appstore)   printf 'App Store: sign in (%s app(s) in your Brewfile come from it)' "${IT_A[$i]}" ;;
    gh)         printf 'GitHub CLI: sign in to %s%s' "${IT_A[$i]}" "${IT_B[$i]:+ as ${IT_B[$i]}}" ;;
    aws)        case "${IT_A[$i]}" in
                  sso-session:*) printf 'AWS: sign in to SSO session %s' "${IT_A[$i]#sso-session:}" ;;
                  *)             printf 'AWS: sign in to SSO profile %s' "${IT_A[$i]#profile:}" ;;
                esac ;;
    docker)     if is_docker_hub "${IT_A[$i]}"; then printf 'Docker: sign in to Docker Hub'
                else printf 'Docker: sign in to %s' "${IT_A[$i]}"; fi ;;
  esac
}

# item_cmd I -> CMD (what finish runs for the item, never through a shell) and ACT:
# "open" (a page you finish yourself, then finish checks) or "run" (a sign-in command).
CMD=(); ACT=""
item_cmd() {
  local i="$1" v="${IT_A[$1]}"
  case "${IT_KIND[$i]}" in
    perm)       CMD=(open "x-apple.systempreferences:com.apple.preference.security?$(svc_anchor "$v")"); ACT=open ;;
    permreview) CMD=(open "x-apple.systempreferences:com.apple.preference.security"); ACT=open ;;
    icloud)     CMD=(open "x-apple.systempreferences:com.apple.systempreferences.AppleIDSettings"); ACT=open ;;
    keychain)   CMD=(open -b com.apple.keychainaccess); ACT=open ;;
    browser)    CMD=(open /Applications); ACT=open ;;
    appstore)   CMD=(open -b com.apple.AppStore); ACT=open ;;
    gh)         CMD=(gh auth login --hostname "$v"); ACT=run ;;
    aws)        case "$v" in
                  sso-session:*) CMD=(aws sso login --sso-session "${v#sso-session:}") ;;
                  *)             CMD=(aws sso login --profile "${v#profile:}") ;;
                esac; ACT=run ;;
    docker)     if is_docker_hub "$v"; then CMD=(docker login); else CMD=(docker login "$v"); fi; ACT=run ;;
  esac
}

# show_cmd -> CMD as you would type it.
show_cmd() {
  local a out=""
  for a in "${CMD[@]}"; do
    case "$a" in
      *[!A-Za-z0-9._/:=@-]*) out="$out${out:+ }'$a'" ;;
      *) out="$out${out:+ }$a" ;;
    esac
  done
  printf '%s\n' "$out"
}

item_explain() {
  local i="$1" name="${IT_D[$1]}" p
  case "${IT_KIND[$i]}" in
    perm)
      say "  On the old Mac, $name could $(svc_why "${IT_A[$i]}"). Only you can allow that."
      say "  This opens System Settings > Privacy & Security > $(svc_label "${IT_A[$i]}"). Turn on $name there."
      if [ "${IT_B[$i]}" = 1 ]; then
        p="$(cl_path_on_disk "$(cl_path_expand "${IT_C[$i]}")")"
        say "  If it is not in the list, add it with +, press Cmd-Shift-G and type: $(tilde "$p")"
      else
        say "  If it is not in the list, add it with +."
      fi ;;
    permreview)
      say "  Capture could not read which apps the old Mac allowed (its terminal had no Full Disk Access)."
      say "  This opens System Settings > Privacy & Security. Go through Full Disk Access, Accessibility,"
      say "  Screen Recording and Input Monitoring, and turn on the apps you use." ;;
    icloud)
      say "  Signing in brings back your iCloud Keychain passwords, iCloud Drive, Notes and Photos."
      say "  This opens System Settings > Apple Account." ;;
    keychain)
      say "  Check Passwords after iCloud Keychain finishes syncing. For local-only items use Apple Migration Assistant."
      say "  Open Keychain Access and compare My Certificates with the old Mac."
      say "  For personal certificates use Keychain Access > File > Export Items on the old Mac and Import Items here."
      say "  Follow your organisation's policy. Ask IT to reissue managed or hardware-bound identities."
      say "  Migration Machine does not copy the login keychain or change certificate trust." ;;
    browser)
      say "  Open each browser from Applications. Check the profile switcher and compare your bookmarks."
      say "  For missing profiles, use the browser's own sync or import feature. Sign in again."
      say "  If a bookmark file was kept, export bookmarks as HTML on the old Mac and import them here."
      say "  For Firefox, review the bookmark backups in Library/Application Support/Firefox/Profiles."
      say "  Confirm extensions and tabs before erasing the old Mac." ;;
    appstore)
      say "  ${IT_A[$i]} app(s) in your Brewfile come from the Mac App Store. They install only once you are signed in."
      say "  This opens the App Store: choose Store > Sign In." ;;
    gh)
      say "  The GitHub CLI kept its sign-in in the Keychain, which does not move to a new Mac."
      say "  This runs gh's own sign-in (it may open your browser)." ;;
    aws)
      say "  An AWS SSO sign-in has to be renewed on each Mac. This runs it (it opens your browser)."
      [ -n "${IT_B[$i]}" ] && say "  Start URL: ${IT_B[$i]}" ;;
    docker)
      say "  Docker kept this sign-in in the Keychain, which does not move to a new Mac."
      say "  This runs docker login (it asks for your user name and a password or token)." ;;
  esac
}

# ----------------------------------------------------------------------------
# Is it done? Checked on this Mac where finish can; otherwise what you told it.
# ----------------------------------------------------------------------------
mark_get() {
  [ -f "$MARKS" ] || return 0
  awk -F'\t' -v id="$1" '$1 == id { s = $2 } END { if (s != "") print s }' "$MARKS"
}
mark_set() {
  ensure_private_state || return 1
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$(date '+%Y-%m-%dT%H:%M:%S')" "$3" >> "$MARKS"
}

# perm_here I -> where the app or program is on this Mac; 1 when it is not here yet.
perm_here() {
  if [ "${IT_B[$1]}" = 0 ]; then cl_app_path "${IT_C[$1]}"
  else cl_path_on_disk "$(cl_path_expand "${IT_C[$1]}")"; fi
}

perm_granted() {
  local i="$1" p
  if [ "${IT_B[$i]}" = 0 ]; then
    cl_tcc_has "${IT_A[$i]}" 0 "${IT_C[$i]}"
    return
  fi
  p="$(cl_path_expand "${IT_C[$i]}")"
  cl_tcc_has "${IT_A[$i]}" 1 "$p" && return 0
  p="$(cl_path_on_disk "$p")" && cl_tcc_has "${IT_A[$i]}" 1 "$p"
}

# refresh -> read this Mac's permissions and apps again (after you changed them).
refresh() {
  cl_tcc_load
  # shellcheck disable=SC2034  # read by cl_app_index
  CL_APPS_DONE=0
  cl_app_index
}

# item_status I -> ST and ST_NOTE. ST is one of:
#   done     checked on this Mac, or you said so where finish cannot check
#   todo     finish checked, and it is not done
#   ask      finish cannot check it, and you have not said it is done
#   wait     something it needs is not on this Mac yet (ST_NOTE says what)
#   skipped  you said this Mac does not need it
ST=""; ST_NOTE=""
item_status() {
  local i="$1" m
  ST=""; ST_NOTE=""
  m="$(mark_get "${IT_ID[$i]}")"
  if [ "$m" = skipped ]; then ST="skipped"; return 0; fi
  case "${IT_KIND[$i]}" in
    perm)
      if ! perm_here "$i" >/dev/null; then
        ST="wait"
        if [ "${IT_B[$i]}" = 0 ]; then ST_NOTE="${IT_D[$i]} is not installed on this Mac yet (migrate restore --only brew installs your Homebrew apps)"
        else ST_NOTE="$(tilde "$(cl_path_expand "${IT_C[$i]}")") is not on this Mac yet"; fi
        return 0
      fi
      if [ "$CL_TCC_OK" = 1 ]; then
        if perm_granted "$i"; then ST="done"; else ST="todo"; fi
        return 0
      fi ;;
    gh)
      if ! has_cmd gh; then ST="wait"; ST_NOTE="install the GitHub CLI first (brew install gh)"; return 0; fi
      if ! gh auth token --hostname "${IT_A[$i]}" >/dev/null 2>&1; then ST="todo"; return 0; fi
      # gh auth token only shows that a token is saved, not that GitHub still accepts it.
      if [ "$ONLINE_CHECK" = 1 ]; then
        if gh api --hostname "${IT_A[$i]}" user --silent >/dev/null 2>&1; then ST="done"
        else ST="todo"; ST_NOTE="gh has a saved sign-in, but GitHub did not accept it (or could not be reached)"; fi
        return 0
      fi
      if [ "$m" = "done" ]; then ST="done"; ST_NOTE="marked as done before; not checked with GitHub this time"
      else ST="ask"; ST_NOTE="gh has a saved sign-in, not checked with GitHub. To check it: $(online_hint)"; fi
      return 0 ;;
    aws)
      if ! has_cmd aws; then ST="wait"; ST_NOTE="install the AWS CLI first (brew install awscli)"; return 0; fi ;;
    docker)
      if ! has_cmd docker; then ST="wait"; ST_NOTE="install Docker first"; return 0; fi ;;
  esac
  if [ "$m" = "done" ]; then ST="done"; ST_NOTE="you said so"; else ST="ask"; fi
}

online_hint() {
  if [ "$MODE" = status ]; then echo "migrate doctor --online"; else echo "migrate finish"; fi
}

tag_of() {
  case "$1" in
    done) echo "[ ok ]" ;; skipped) echo "[skip]" ;; wait) echo "[wait]" ;; *) echo "[todo]" ;;
  esac
}

N_DONE=0; N_SKIP=0; N_OPEN=0; N_WALK=0
count_items() {
  local i
  N_DONE=0; N_SKIP=0; N_OPEN=0; N_WALK=0
  for i in "${!IT_ID[@]}"; do
    item_status "$i"
    case "$ST" in
      done)    N_DONE=$((N_DONE + 1)) ;;
      skipped) N_SKIP=$((N_SKIP + 1)) ;;
      wait)    N_OPEN=$((N_OPEN + 1)) ;;
      *)       N_OPEN=$((N_OPEN + 1)); N_WALK=$((N_WALK + 1)) ;;
    esac
  done
}

# ----------------------------------------------------------------------------
# One item at a time
# ----------------------------------------------------------------------------
ANS=""
# ask PROMPT -> ANS (spaces removed). 1 when there is no more input (as q).
ask() {
  printf '%s' "$1"
  ANS=""
  if ! IFS= read -r ANS; then printf '\n'; return 1; fi
  ANS="${ANS// /}"
  return 0
}

# check_item I -> 0 when it is done now. Where finish cannot check, your Enter is your word.
check_item() {
  local i="$1"
  [ "${IT_KIND[$i]}" = perm ] && refresh
  item_status "$i"
  case "$ST" in
    done) mark_set "${IT_ID[$i]}" "done" checked; say "  [ ok ] $(item_label "$i")"; return 0 ;;
    ask)  mark_set "${IT_ID[$i]}" "done" you; say "  [ ok ] $(item_label "$i") (marked as done: finish cannot check this one itself)"; return 0 ;;
    wait) say "  Not yet: $ST_NOTE." ;;
    *)    say "  Not done yet: finish checked, and $(item_label "$i") is still not in place."
          [ -z "$ST_NOTE" ] || say "  ($ST_NOTE.)" ;;
  esac
  return 1
}

# walk_item I K N -> 0 go on to the next item, 1 stop.
walk_item() {
  local i="$1" phase=start rc
  item_cmd "$i"
  say ""
  say "---- $2 of $3: $(item_label "$i") ----"
  item_explain "$i"
  say "  Command: $(show_cmd)"
  while :; do
    case "$phase" in
      start) ask "Enter = do it, s = skip it (not needed here), q = stop for now: " || return 1 ;;
      opened) ask "When you are done there, press Enter to check (o = open it again, s = skip, q = stop): " || return 1 ;;
      retry) ask "Enter = try again, s = skip, q = stop: " || return 1 ;;
    esac
    case "$ANS" in
      s|S) mark_set "${IT_ID[$i]}" skipped you; say "  Skipped. (migrate finish --reset brings it back.)"; return 0 ;;
      q|Q) return 1 ;;
      o|O) [ "$phase" = opened ] || { say "  Type Enter, s or q."; continue; }
           "${CMD[@]}" || say "  Could not open it ($(show_cmd)); open it yourself." ;;
      "")
        if [ "$phase" = opened ]; then
          check_item "$i" && return 0
          continue
        fi
        say "  Running: $(show_cmd)"
        rc=0
        "${CMD[@]}" || rc=$?
        if [ "$ACT" = open ]; then
          [ "$rc" -eq 0 ] || say "  Could not open it (exit $rc); open it yourself."
          phase=opened
          continue
        fi
        if [ "$rc" -ne 0 ]; then
          say "  That did not work (exit $rc)."
          phase=retry
          continue
        fi
        item_status "$i"
        case "$ST" in
          done) mark_set "${IT_ID[$i]}" "done" checked; say "  [ ok ] $(item_label "$i")"; return 0 ;;
          ask)  mark_set "${IT_ID[$i]}" "done" command; say "  [ ok ] $(item_label "$i")"; return 0 ;;
          *)    say "  It finished, but finish checked and $(item_label "$i") is still not in place."; phase=retry ;;
        esac ;;
      *) say "  Type Enter, s or q." ;;
    esac
  done
}

# ----------------------------------------------------------------------------
# The final report
# ----------------------------------------------------------------------------
report_value() { sed -n "s/^$1=//p" "$MANIFEST/machine.txt" 2>/dev/null | head -1; }

write_report() {
  local tmp doc i n=0 line
  ensure_private_state || { fail "cannot write to $(state_dir), so the report was not saved"; return 1; }
  tmp="$REPORT.new"
  doc="$(MIGRATE_NO_FINISH=1 /bin/bash "$LIB_DIR/doctor.sh" 2>&1)"
  {
    say "Migration report, written $(date '+%Y-%m-%d %H:%M')"
    say "  Old Mac:  $(report_value host), macOS $(report_value macos) ($(report_value arch)), captured $(report_value captured_at)"
    say "  This Mac: $(hostname -s 2>/dev/null), macOS $(sw_vers -productVersion 2>/dev/null) ($(uname -m))"
    say ""
    say "What moved (from the capture)"
    if [ -f "$MANIFEST/capture-report.txt" ]; then
      grep -E '^  (files stored|secret files|repositories|withheld files):' "$MANIFEST/capture-report.txt"
    else
      say "  (the data folder has no capture report)"
    fi
    say ""
    if [ "$(report_value home_coverage)" = 1 ]; then
      say "Home files (checked by migrate doctor)"
      printf '%s\n' "$doc" | grep -E 'Home: [0-9]+ verified|Home report: ' || say "  No complete home check available. Run migrate doctor."
      say ""
    fi
    say "Not in place yet (from migrate doctor)"
    line="$(printf '%s\n' "$doc" | grep -E '^  \[(warn|FAIL)\] ')"
    if [ -n "$line" ]; then printf '%s\n' "$line"; else say "  nothing: doctor found this Mac matches the capture"; fi
    line="$(printf '%s\n' "$doc" | grep -E '^  [0-9]+ ok, [0-9]+ warning' | tail -1)"
    [ -n "$line" ] && say "  doctor:${line#  }"
    say ""
    say "Skipped (you said this Mac does not need them)"
    for i in "${!IT_ID[@]}"; do
      item_status "$i"
      [ "$ST" = skipped ] || continue
      say "  - $(item_label "$i")"; n=$((n + 1))
    done
    [ "$n" -gt 0 ] || say "  nothing"
    say ""
    say "Still needs you"
    n=0
    for i in "${!IT_ID[@]}"; do
      item_status "$i"
      case "$ST" in done|skipped) continue ;; esac
      n=$((n + 1))
      if [ "$ST" = wait ]; then say "  - $(item_label "$i"): $ST_NOTE"
      else say "  - $(item_label "$i"): run migrate finish"; fi
    done
    [ "$n" -gt 0 ] || say "  nothing"
    say ""
    say "Result: $N_DONE of ${#IT_ID[@]} item(s) done, $N_SKIP skipped, $N_OPEN still to do."
  } > "$tmp" && mv -f "$tmp" "$REPORT" || { rm -f "$tmp"; fail "could not save the report to $REPORT"; return 1; }
  section "Final report"
  cat "$REPORT"
  say ""
  say "Saved to: $(tilde "$REPORT")"
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------
print_list() {
  local i
  for i in "${!IT_ID[@]}"; do
    item_status "$i"
    say "  $(tag_of "$ST") $(item_label "$i")"
    case "$ST" in
      wait) say "         $ST_NOTE" ;;
      ask)  say "         ${ST_NOTE:-finish cannot check this one; it asks you}" ;;
      done|todo) [ -n "$ST_NOTE" ] && say "         $ST_NOTE" ;;
    esac
  done
}

summary_line() {
  say "  $N_DONE of ${#IT_ID[@]} done, $N_SKIP skipped, $N_OPEN still to do."
}

main() {
  local rc=0 i k=0 perms=0

  if [ "$MODE" = reset ]; then
    rm -f "$MARKS"
    say "Forgot the items you marked as done or skipped. Run: migrate finish"
    exit "$EXIT_OK"
  fi

  if [ ! -d "$MANIFEST" ]; then
    if [ "$MODE" = status ]; then printf 'error\tno data folder at %s\t\n' "$BASE"; exit "$EXIT_FAIL"; fi
    fail "no data folder at $BASE. Point finish at it: migrate --data PATH finish"
    exit "$EXIT_FAIL"
  fi

  list_check || rc=$?
  if [ "$rc" -eq 1 ]; then
    if [ "$MODE" = status ]; then printf 'error\t%s; finish will not use it. Run: migrate verify\t\n' "$LIST_PROBLEM"; exit "$EXIT_FAIL"; fi
    fail "$LIST_PROBLEM. finish will not run anything from it."
    hint "Run migrate verify to see what else changed, and capture again on the old Mac if you did not change it yourself."
    exit "$EXIT_FAIL"
  fi
  [ "$rc" -eq 2 ] && [ "$MODE" != status ] && warn "$LIST_PROBLEM"

  load_items
  [ "$N_BAD" -gt 0 ] && [ "$MODE" != status ] && warn "left out $N_BAD line(s) of the finish list that are not in the expected form"
  brew_env
  refresh

  if [ "$MODE" = status ]; then
    for i in "${!IT_ID[@]}"; do
      item_status "$i"
      printf '%s\t%s\t%s\n' "$ST" "$(item_label "$i")" "$ST_NOTE"
    done
    exit "$EXIT_OK"
  fi

  count_items
  section "Finish line: what only you can do on this Mac"
  if [ "$MODE" = list ]; then
    print_list
    say ""
    summary_line
    [ "$N_OPEN" -gt 0 ] && say "  To go through them: migrate finish"
    if [ "$N_OPEN" -gt 0 ] || [ "$N_WARN" -gt 0 ]; then exit "$EXIT_WARN"; fi
    exit "$EXIT_OK"
  fi

  say "Apple leaves these to you. The list comes from what the old Mac had."
  say "At each one: Enter = do it, s = skip it (not needed here), q = stop for now."
  summary_line
  for i in "${!IT_ID[@]}"; do [ "${IT_KIND[$i]}" = perm ] && perms=1; done
  if [ "$perms" = 1 ] && [ "$CL_TCC_OK" != 1 ]; then
    say "  finish cannot read this Mac's permission list yet: that needs Full Disk Access for your"
    say "  terminal, and then a new terminal window. Until then it takes your word for each permission."
  fi

  if [ "$N_OPEN" -gt 0 ]; then
    for i in "${!IT_ID[@]}"; do
      item_status "$i"
      case "$ST" in
        done|skipped) continue ;;
        wait) say ""; say "  [wait] $(item_label "$i"): $ST_NOTE."; continue ;;
      esac
      k=$((k + 1))
      if ! walk_item "$i" "$k" "$N_WALK"; then
        say ""
        say "Stopped. Run migrate finish again to pick up where you left off."
        break
      fi
    done
  else
    say "  Everything on the list is done."
  fi

  count_items
  write_report
  if [ "$N_OPEN" -gt 0 ] || [ "$N_WARN" -gt 0 ] || [ "$N_ERROR" -gt 0 ]; then
    [ "$N_ERROR" -gt 0 ] && exit "$EXIT_FAIL"
    exit "$EXIT_WARN"
  fi
  exit "$EXIT_OK"
}

main
