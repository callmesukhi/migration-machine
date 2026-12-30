#!/usr/bin/env bash
#
# undo.sh - roll back a restore, or the system files an admin step changed.
# RUN THIS ON THE NEW MAC.
#
# Every `migrate restore` that changes something keeps a journal and a backup of
# whatever it overwrote, on this Mac (~/.migration-machine-state/restores/<run>). This
# reads that journal backwards: files the restore added are removed, files it
# replaced get their original back, preference domains it imported are put back
# (or deleted when the domain did not exist before), and git repositories it rebuilt
# are moved out of the way, to <run>/undone-repos/ (never deleted).
#
# The admin steps (`migrate admin`, and the start of `migrate provision`) keep a
# journal too, in ~/.migration-machine-state/admin/<run>, for the system files they
# change (/etc/hosts, /etc/pam.d). Undoing those runs puts the old files back; it
# asks for your password once, for all of them, and forgets it again.
#
# It never destroys work you did after the restore: a file or a repository that no
# longer matches what the restore left is KEPT and reported, and so is a preference domain that a
# later restore imported too (undo the later run first). With --force they are
# replaced anyway, after the current version is saved to <run>/undo-overwritten/.
#
# Usage:
#   migrate undo                # undo the newest run that is not undone yet (asks first)
#   migrate undo --list         # show every run and whether it was undone
#   migrate undo --dry-run      # show what would happen; change nothing
#   migrate undo --yes          # do not ask (required when not run from a terminal)
#   migrate undo --all          # undo every run that is not undone, newest first
#   migrate undo RUN_ID         # a specific run (see --list); may be repeated
#   migrate undo --force        # also replace files you edited after the restore
#
# NOT undone, because they are not journaled: Homebrew packages, editor extensions,
# node/python/ruby versions and other tools a restore installed, empty folders it
# created, and what the admin steps installed (Command Line Tools, Homebrew,
# MacPorts, ports, swiftDialog). Remove those with `brew uninstall`, etc.
#
# Exit codes: 0 undone | 1 something failed | 2 bad usage | 3 done, but some files were kept
#
set -o pipefail

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ACTION=apply
ASSUME_YES=0
FORCE=0
ALL=0
IDS=()
usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --list)           ACTION=list ;;
    --dry-run|--plan) ACTION=dry ;;
    --yes|-y)         ASSUME_YES=1 ;;
    --force)          FORCE=1 ;;
    --all)            ALL=1 ;;
    -h|--help)        usage; exit 0 ;;
    -*)               echo "Unknown argument: $1" >&2; exit 2 ;;
    *)                IDS+=("$1") ;;
  esac
  shift
done

LOG=/dev/null
# shellcheck source=common.sh
. "$LIB_DIR/common.sh"
# shellcheck source=repos.sh
. "$LIB_DIR/repos.sh"

install_traps

if [ -z "${HOME:-}" ] || [ ! -d "$HOME" ]; then
  echo "ERROR: HOME is not set to a folder; refusing to run." >&2
  exit "$EXIT_FAIL"
fi

STATE="$(state_dir)"
ROOT="$STATE/restores"
ADMIN_ROOT="$STATE/admin"
RUN_RE='^(restore|admin)-[0-9]{8}-[0-9]{6}(-[0-9]+)?$'

# run_dir NAME -> where that run's journal and backups are.
run_dir() { case "$1" in admin-*) printf '%s/%s\n' "$ADMIN_ROOT" "$1" ;; *) printf '%s/%s\n' "$ROOT" "$1" ;; esac; }
is_admin() { case "$1" in admin-*) return 0 ;; esac; return 1; }

# say TAG TEXT [NOTE]
say() { printf '  %-8s %s%s\n' "$1" "$2" "${3:+  $3}" | tee -a "$LOG"; }

# list_runs [-r] -> every restore and admin run, oldest first (by time, then name);
# with -r, newest first.
list_runs() {
  local d n
  for d in "$ROOT"/restore-* "$ADMIN_ROOT"/admin-*; do
    [ -d "$d" ] || continue
    n="$(basename "$d")"
    printf '%s\n' "$n" | grep -qE "$RUN_RE" && printf '%s\t%s\n' "${n#*-}" "$n"
  done | LC_ALL=C sort ${1:+"$1"} | cut -f2
}

is_undone() { [ -f "$(run_dir "$1")/undone" ]; }
# An admin run with no journal recorded no change (each one failed before it was
# made), so there is nothing in it to undo.
is_empty_admin() { is_admin "$1" && [ ! -f "$(run_dir "$1")/journal.tsv" ]; }

# run_when NAME -> 2026-01-31 10:15:00
run_when() {
  local s="${1#*-}"
  printf '%s-%s-%s %s:%s:%s\n' "${s:0:4}" "${s:4:2}" "${s:6:2}" "${s:9:2}" "${s:11:2}" "${s:13:2}"
}

# resolve_run ARG -> the run folder name, or fail. Accepts the full name or the stamp
# (a stamp that names both a restore and an admin run is ambiguous: give the name).
resolve_run() {
  local a="$1" c found=""
  case "$a" in ''|*/*|*..*) return 1 ;; esac
  for c in "$a" "restore-$a" "admin-$a"; do
    if printf '%s\n' "$c" | grep -qE "$RUN_RE" && [ -d "$(run_dir "$c")" ]; then
      [ "$c" = "$a" ] && { printf '%s\n' "$c"; return 0; }
      [ -n "$found" ] && return 2
      found="$c"
    fi
  done
  [ -n "$found" ] && { printf '%s\n' "$found"; return 0; }
  return 1
}

count_rows() { local n=0; [ -f "$1" ] && n="$(grep -c "^$2$TAB" "$1")"; echo "${n:-0}"; }

do_list() {
  local r n new chg def status kept j
  if [ -z "$(list_runs)" ]; then
    log "No restore or admin step has been run on this Mac, so there is nothing to undo."
    return 0
  fi
  printf '  %-26s %-20s %5s %5s  %s\n' "RUN" "WHEN" "FILES" "PREFS" "STATUS"
  while IFS= read -r r; do
    j="$(run_dir "$r")/journal.tsv"
    new="$(count_rows "$j" NEW)"
    chg="$(count_rows "$j" CHG)"
    def="$(count_rows "$j" DEF)"
    n=$((new + chg + $(count_rows "$j" SYS)))
    if is_empty_admin "$r"; then
      status="nothing to undo (no change was recorded)"
    elif is_undone "$r"; then
      kept="$(sed -n 's/.* kept=\([0-9]*\).*/\1/p' "$(run_dir "$r")/undone" | head -1)"
      status="undone"
      [ "${kept:-0}" -gt 0 ] && status="undone ($kept item(s) kept: changed since; --force to finish)"
    else
      status="can be undone"
    fi
    printf '  %-26s %-20s %5s %5s  %s\n' "$r" "$(run_when "$r")" "$n" "$def" "$status"
  done <<EOF
$(list_runs)
EOF
  return 0
}

# ----------------------------------------------------------------------------
# One run
# ----------------------------------------------------------------------------
N_REMOVED=0; N_RESTORED=0; N_KEPT=0; N_SAME=0; N_FAILED=0; N_PREFS=0; N_REPOS=0
T_REMOVED=0; T_RESTORED=0; T_KEPT=0; T_PREFS=0; T_REPOS=0
RESTART_UI=0

save_current() {
  local f="$1" sd n=1 base
  base="$RUN/undo-overwritten/$(home_rel "$f")"
  sd="$base"
  while [ -e "$sd" ] || [ -L "$sd" ]; do n=$((n + 1)); sd="$base.$n"; done
  mkdir -p "$(dirname "$sd")" && cp -pP "$f" "$sd" 2>>"$LOG"
}

# In a dry run nothing is changed, so when `--all --dry-run` previews several runs,
# what undoing a newer run WOULD leave in a file is recorded here and the older runs are
# checked against that, as a real undo would find it. One "DEST<TAB>SHA<TAB>SOURCE" line
# per file: SHA empty means the file would be gone, SOURCE is the backup it would come from.
PROJECTED=""
projected_of() {
  printf '%s' "$PROJECTED" | awk -F'\t' -v d="$1" '$1 == d { l = $2 "\t" $3; f = 1 } END { if (f) print l; exit !f }'
}
project() { PROJECTED="$PROJECTED$1$TAB$2$TAB$3$NL"; }

# same_mode A B -> 0 when A and B have the same permissions. A restore may have changed
# only those (a script's executable bit, or a key made private), and putting the file
# back must undo that too. A link has no mode of its own.
same_mode() {
  if [ -L "$1" ] || [ -L "$2" ]; then return 0; fi
  [ "$(mode_of "$1")" = "$(mode_of "$2")" ]
}

# settled DEST: an undo of this run has put DEST back (or found it as it was before).
settled() {
  if [ "$ACTION" = "apply" ]; then printf '%s\n' "$1" >> "$RUN/undo-files.done"; fi
}

# undo_file ORIGIN LAST-SHA DEST REL [LAST-MODE]
# A file an earlier undo of this run already settled is skipped: from then on it is the
# user's again, and a retry (undo --force RUN_ID, to finish the files that were kept)
# must not overwrite or delete what was done to it since. undo_pref has the same rule.
undo_file() {
  local origin="$1" lsha="$2" dest="$3" rel="$4" lmode="${5:-}"
  local cur="" b="" osha="" edited=0 verb tmp proj="" src="$dest"
  case "$dest" in
    "$HOME"/*) ;;
    *) warn "$dest is outside your home folder; left alone"; N_KEPT=$((N_KEPT + 1)); return ;;
  esac
  case "$dest" in
    */../*|*/..) warn "$dest has a '..' in it; left alone"; N_KEPT=$((N_KEPT + 1)); return ;;
  esac
  if [ -f "$RUN/undo-files.done" ] && grep -qxF -- "$dest" "$RUN/undo-files.done"; then
    N_SAME=$((N_SAME + 1)); return
  fi
  if [ "$ACTION" = "dry" ] && proj="$(projected_of "$dest")"; then
    cur="${proj%%"$TAB"*}"; src="${proj#*"$TAB"}"
  elif [ -e "$dest" ] || [ -L "$dest" ]; then
    if [ -d "$dest" ] && [ ! -L "$dest" ]; then
      say "KEEP" "$(tilde "$dest")" "(is a folder now; left alone)"
      N_KEPT=$((N_KEPT + 1)); return
    fi
    cur="$(sha256_of "$dest")"
  fi
  if [ "$origin" = "CHG" ]; then
    b="$RUN/backup/$rel"
    if [ ! -e "$b" ] && [ ! -L "$b" ]; then
      fail "the backup of $(tilde "$dest") is missing ($b); it was not changed"
      N_FAILED=$((N_FAILED + 1)); return
    fi
    osha="$(sha256_of "$b")"
  fi

  # Already back to what it was before the restore (for a replaced file that includes
  # its permissions: a restore may have changed only those).
  if [ "$origin" = "NEW" ] && [ -z "$cur" ]; then N_SAME=$((N_SAME + 1)); settled "$dest"; return; fi
  if [ "$origin" = "CHG" ] && [ "$cur" = "$osha" ] && same_mode "$src" "$b"; then N_SAME=$((N_SAME + 1)); settled "$dest"; return; fi

  [ -n "$cur" ] && [ "$cur" != "$lsha" ] && edited=1
  # A chmod since the restore is an edit too (same bytes, other permissions).
  if [ -n "$cur" ] && [ -n "$lmode" ] && [ ! -L "$src" ] && [ "$(mode_of "$src")" != "$lmode" ]; then edited=1; fi
  if [ "$edited" = "1" ] && [ "$FORCE" != "1" ]; then
    say "KEEP" "$(tilde "$dest")" "(edited since the restore; --force to replace it, your version is saved first)"
    N_KEPT=$((N_KEPT + 1)); return
  fi

  if [ "$origin" = "NEW" ]; then verb="REMOVE"; else verb="RESTORE"; fi
  if [ "$ACTION" = "dry" ]; then
    say "$verb" "$(tilde "$dest")" "$([ "$edited" = 1 ] && echo '(edited since; your version would be saved first)')"
    if [ "$verb" = "REMOVE" ]; then
      N_REMOVED=$((N_REMOVED + 1)); project "$dest" "" ""
    else
      N_RESTORED=$((N_RESTORED + 1)); project "$dest" "$osha" "$b"
    fi
    return
  fi

  if [ "$edited" = "1" ]; then
    if ! save_current "$dest"; then
      fail "could not save your edited $(tilde "$dest") first; it was not changed"
      N_FAILED=$((N_FAILED + 1)); return
    fi
  fi
  if [ "$origin" = "NEW" ]; then
    if rm -f "$dest" 2>>"$LOG"; then
      say "REMOVE" "$(tilde "$dest")"; N_REMOVED=$((N_REMOVED + 1)); settled "$dest"
    else
      fail "could not remove $(tilde "$dest")"; N_FAILED=$((N_FAILED + 1))
    fi
    return
  fi
  tmp="$dest.migrate-undo.$$"
  if mkdir -p "$(dirname "$dest")" 2>>"$LOG" && cp -pP "$b" "$tmp" 2>>"$LOG" && swap_in "$tmp" "$dest" 2>>"$LOG"; then
    say "RESTORE" "$(tilde "$dest")"; N_RESTORED=$((N_RESTORED + 1)); settled "$dest"
  else
    rm -f "$tmp"
    fail "could not restore $(tilde "$dest") from its backup"; N_FAILED=$((N_FAILED + 1))
  fi
}

# undo_repo DIGEST DEST -> move a repository the restore rebuilt to <run>/undone-repos/,
# unless it changed after the restore (its digest differs): then it is KEPT, and with
# --force it is moved anyway. It is never deleted, so nothing in it can be lost.
# Deeper ones come first: one that holds a repository that stays stays as well (moving
# it would take that one along), and HELD_REPOS lists those that stay.
undo_repo() {
  local want="$1" dest="$2" cur to n=1 h
  case "$dest" in
    "$HOME"/*) ;;
    *) warn "$dest is outside your home folder; left alone"; N_KEPT=$((N_KEPT + 1)); return ;;
  esac
  case "$dest" in
    */../*|*/..) warn "$dest has a '..' in it; left alone"; N_KEPT=$((N_KEPT + 1)); return ;;
  esac
  if [ -f "$RUN/undo-files.done" ] && grep -qxF -- "$dest" "$RUN/undo-files.done"; then
    N_SAME=$((N_SAME + 1)); return
  fi
  if [ ! -e "$dest" ] && [ ! -L "$dest" ]; then N_SAME=$((N_SAME + 1)); settled "$dest"; return; fi
  if [ -L "$dest" ] || [ ! -d "$dest/.git" ]; then
    say "KEEP" "$(tilde "$dest")" "(is not that repository any more; left alone)"
    N_KEPT=$((N_KEPT + 1)); HELD_REPOS="$HELD_REPOS$dest"$'\n'; return
  fi
  if ! git --version >/dev/null 2>&1; then
    fail "git does not work on this Mac, so $(tilde "$dest") could not be checked; it was not moved"
    N_FAILED=$((N_FAILED + 1)); HELD_REPOS="$HELD_REPOS$dest"$'\n'; return
  fi
  while IFS= read -r h; do
    case "$h" in
      "$dest"/*)
        say "KEEP" "$(tilde "$dest")" "(it holds $(tilde "$h"), which stays, so it stays too)"
        N_KEPT=$((N_KEPT + 1)); HELD_REPOS="$HELD_REPOS$dest"$'\n'; return ;;
    esac
  done <<EOF
$HELD_REPOS
EOF
  cur="$(repo_digest "$dest")"
  if [ "$cur" != "$want" ] && [ "$FORCE" != "1" ]; then
    say "KEEP" "$(tilde "$dest")" "(repository changed since the restore; --force moves it aside anyway, with your changes)"
    N_KEPT=$((N_KEPT + 1)); HELD_REPOS="$HELD_REPOS$dest"$'\n'; return
  fi
  to="$RUN/undone-repos/$(home_rel "$dest")"
  while [ -e "$to" ] || [ -L "$to" ]; do n=$((n + 1)); to="$RUN/undone-repos/$(home_rel "$dest").$n"; done
  if [ "$ACTION" = "dry" ]; then
    say "MOVE" "$(tilde "$dest")" "(repository; would be moved to $(tilde "$to"))"
    N_REPOS=$((N_REPOS + 1)); return
  fi
  if mkdir -p "$(dirname "$to")" 2>>"$LOG" && mv "$dest" "$to" 2>>"$LOG"; then
    say "MOVE" "$(tilde "$dest")" "(repository; moved to $(tilde "$to"))"
    N_REPOS=$((N_REPOS + 1)); settled "$dest"
  else
    fail "could not move $(tilde "$dest") to $(tilde "$to")"; N_FAILED=$((N_FAILED + 1)); HELD_REPOS="$HELD_REPOS$dest"$'\n'
  fi
}

# undo_pref KIND DOMAIN HAD
# A domain that an earlier undo of this run already put back is skipped: a retry
# (undo --force RUN_ID, to finish files that were kept) must not delete or overwrite
# preferences an app has written since.
# A domain that a later restore also imported, and that the later run has not put
# back yet, is KEPT: importing this run's older backup would silently throw away the
# later run's settings (undo_file has the same rule for files, through their digest).
# With --force it is done anyway, after the current settings are exported.
undo_pref() {
  local kind="$1" domain="$2" had="$3" bp done_list="$RUN/undo-prefs.done" later=""
  if [ -f "$done_list" ] && grep -qxF -- "$domain" "$done_list"; then
    N_SAME=$((N_SAME + 1)); return
  fi
  case "$domain" in
    ''|NSGlobalDomain|"Apple Global Domain"|.GlobalPreferences)
      if [ "$had" != "1" ]; then
        warn "refusing to delete the global preference domain '$domain'"; N_KEPT=$((N_KEPT + 1)); return
      fi ;;
  esac
  later="$(later_owner "$(basename "$RUN")" "$domain")"
  if [ -n "$later" ] && [ "$FORCE" != "1" ]; then
    say "KEEP" "$domain" "(a later restore, $later, imported it too: undo that run first, or --force to replace it; the current settings are saved first)"
    N_KEPT=$((N_KEPT + 1)); return
  fi
  if [ "$had" = "1" ]; then
    bp="$RUN/backup/.defaults/$domain.plist"
    if [ ! -f "$bp" ]; then
      fail "the backup of preference domain '$domain' is missing; it was not changed"
      N_FAILED=$((N_FAILED + 1)); return
    fi
  fi
  if [ "$ACTION" = "dry" ]; then
    say "PREFS" "$domain" "$([ "$had" = 1 ] && echo '(put back what it was)' || echo '(did not exist before; would be deleted)')${later:+ (overrides $later; the current settings would be saved first)}"
    N_PREFS=$((N_PREFS + 1)); RELEASED="$RELEASED$(basename "$RUN")$TAB$domain$NL"
    return
  fi
  if [ -n "$later" ] && ! save_current_pref "$domain"; then
    fail "could not save the current '$domain' preferences first; it was not changed"
    N_FAILED=$((N_FAILED + 1)); return
  fi
  if [ "$had" = "1" ]; then
    if defaults import "$domain" "$bp" 2>>"$LOG"; then
      say "PREFS" "$domain" "(put back what it was)"; N_PREFS=$((N_PREFS + 1))
      printf '%s\n' "$domain" >> "$done_list"
      [ "$kind" = "sys" ] && RESTART_UI=1
    else
      fail "could not put back preference domain '$domain'"; N_FAILED=$((N_FAILED + 1)); return
    fi
  else
    if defaults delete "$domain" 2>>"$LOG"; then
      say "PREFS" "$domain" "(did not exist before; deleted)"; N_PREFS=$((N_PREFS + 1))
      printf '%s\n' "$domain" >> "$done_list"
      [ "$kind" = "sys" ] && RESTART_UI=1
    else
      fail "could not delete preference domain '$domain'"; N_FAILED=$((N_FAILED + 1)); return
    fi
  fi
  RELEASED="$RELEASED$(basename "$RUN")$TAB$domain$NL"
}

# Domains put back by this invocation, as "RUN<TAB>DOMAIN" lines. In a dry run nothing
# is written, so this is how `--all --dry-run` knows the newer run would release a domain.
RELEASED=""

# later_owner RUN DOMAIN -> the newest restore run after RUN that imported DOMAIN and
# has not put it back; prints nothing when there is none.
later_owner() {
  local run="$1" domain="$2" r after=0 owner=""
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    if [ "$after" = "0" ]; then [ "$r" = "$run" ] && after=1; continue; fi
    awk -F'\t' -v d="$domain" '$1 == "DEF" && $3 == d { f = 1 } END { exit !f }' "$ROOT/$r/journal.tsv" 2>/dev/null || continue
    [ -f "$ROOT/$r/undo-prefs.done" ] && grep -qxF -- "$domain" "$ROOT/$r/undo-prefs.done" && continue
    printf '%s' "$RELEASED" | grep -qxF -- "$r$TAB$domain" && continue
    owner="$r"
  done <<EOF
$(list_runs)
EOF
  [ -n "$owner" ] && printf '%s\n' "$owner"
  return 0
}

# save_current_pref DOMAIN -> export the domain into <run>/undo-overwritten/.defaults/.
save_current_pref() {
  local base sd n=1
  base="$RUN/undo-overwritten/.defaults/$1.plist"
  sd="$base"
  while [ -e "$sd" ]; do n=$((n + 1)); sd="$base.$n"; done
  mkdir -p "$(dirname "$sd")" && defaults export "$1" "$sd" 2>>"$LOG"
}

process_run() {
  local name="$1" journal origin lsha dest rel kind domain had rname
  RUN="$ROOT/$name"
  journal="$RUN/journal.tsv"
  N_REMOVED=0; N_RESTORED=0; N_KEPT=0; N_SAME=0; N_FAILED=0; N_PREFS=0; N_REPOS=0; HELD_REPOS=""
  if [ ! -f "$journal" ]; then
    fail "$name has no journal, so it cannot be undone"
    N_FAILED=1
    return
  fi
  if [ "$ACTION" = "apply" ]; then LOG="$RUN/undo.log"; else LOG=/dev/null; fi

  section "$([ "$ACTION" = dry ] && echo 'Would undo' || echo 'Undoing') $name ($(run_when "$name"))"

  # Repositories first, newest first: a file this run put inside one goes with it. One
  # inside another comes before it.
  while IFS="$TAB" read -r lsha dest; do
    [ -n "$dest" ] || continue
    undo_repo "$lsha" "$dest"
  done <<EOF
$(awk -F'\t' '$1 == "REPO" { if (!($3 in last)) order[++n] = $3; last[$3] = $2 }
  END { for (i = n; i >= 1; i--) printf "%d\t%s\t%s\n", length(order[i]), last[order[i]], order[i] }' "$journal" \
  | LC_ALL=C sort -s -t "$TAB" -k1,1nr | cut -f2-)
EOF

  # One line per file, newest change first: the first journal row of a file says what it
  # was before the restore, the last row says what the restore left behind.
  # The mode column is "-" when the journal has none (a link, or an older journal).
  while IFS="$TAB" read -r origin lsha lmode dest rel; do
    [ -n "$dest" ] || continue
    [ "$lmode" = "-" ] && lmode=""
    undo_file "$origin" "$lsha" "$dest" "$rel" "$lmode"
  done <<EOF
$(awk -F'\t' '$1 == "NEW" || $1 == "CHG" {
    d = $3
    if (!(d in first)) { first[d] = $1; relp[d] = $4; order[++n] = d }
    last[d] = $2; lmode[d] = $5
  }
  $1 == "MOD" { lmode[$3] = $2 }
  END { for (i = n; i >= 1; i--) printf "%s\t%s\t%s\t%s\t%s\n", first[order[i]], last[order[i]], (lmode[order[i]] == "" ? "-" : lmode[order[i]]), order[i], relp[order[i]] }' "$journal")
EOF

  while IFS="$TAB" read -r kind domain had; do
    [ -n "$domain" ] || continue
    undo_pref "$kind" "$domain" "$had"
  done <<EOF
$(awk -F'\t' '$1 == "DEF" && !($3 in seen) { seen[$3] = 1; printf "%s\t%s\t%s\n", $2, $3, $4 }' "$journal")
EOF

  # A receipt the restore wrote must go with it, or setup steps would think the work is still done.
  while IFS= read -r rname; do
    case "$rname" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    if [ "$ACTION" = "apply" ]; then rm -f "$STATE/receipts/$rname"; fi
    say "RECEIPT" "$rname" "$([ "$ACTION" = dry ] && echo '(would be cleared)' || echo '(cleared)')"
  done <<EOF
$(awk -F'\t' '$1 == "REC" { print $2 }' "$journal" | sort -u)
EOF

  log "  $N_REMOVED file(s) $([ "$ACTION" = dry ] && echo 'to remove' || echo removed), $N_RESTORED $([ "$ACTION" = dry ] && echo 'to restore' || echo restored), $N_PREFS preference domain(s), $N_REPOS repositor$([ "$N_REPOS" -eq 1 ] && echo y || echo ies) $([ "$ACTION" = dry ] && echo 'to move aside' || echo 'moved aside'), $N_SAME already as before, $N_KEPT kept, $N_FAILED failed"
  T_REMOVED=$((T_REMOVED + N_REMOVED)); T_RESTORED=$((T_RESTORED + N_RESTORED))
  T_KEPT=$((T_KEPT + N_KEPT)); T_PREFS=$((T_PREFS + N_PREFS)); T_REPOS=$((T_REPOS + N_REPOS))

  if [ "$ACTION" = "apply" ] && [ "$N_FAILED" -eq 0 ]; then
    printf '%s removed=%s restored=%s kept=%s prefs=%s repos=%s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" \
      "$N_REMOVED" "$N_RESTORED" "$N_KEPT" "$N_PREFS" "$N_REPOS" > "$RUN/undone"
  fi
}

# ----------------------------------------------------------------------------
main() {
  local targets=() r a rc admin_dirs=() counts restore_n=0 flags=() sorted=() a_rm a_rs a_kept a_fail
  case "$ACTION" in list) do_list; exit $? ;; esac

  if [ "${#IDS[@]}" -gt 0 ]; then
    for a in "${IDS[@]}"; do
      rc=0; r="$(resolve_run "$a")" || rc=$?
      case "$rc" in
        0) targets+=("$r") ;;
        2) fail "'$a' names both a restore run and an admin run: use restore-$a or admin-$a. See: migrate undo --list" ;;
        *) fail "no run called '$a'. See: migrate undo --list" ;;
      esac
    done
    [ "$N_ERROR" -gt 0 ] && exit "$EXIT_FAIL"
  else
    while IFS= read -r r; do
      [ -n "$r" ] || continue
      is_undone "$r" && continue
      is_empty_admin "$r" && continue
      targets+=("$r")
      [ "$ALL" = "1" ] || break
    done <<EOF
$(list_runs -r)
EOF
  fi

  if [ "${#targets[@]}" -eq 0 ]; then
    if [ -z "$(list_runs)" ]; then log "No restore or admin step has been run on this Mac, so there is nothing to undo."
    else log "Every run has already been undone (or recorded no change). See: migrate undo --list"; fi
    exit "$EXIT_OK"
  fi

  if [ "$ACTION" = "apply" ] && [ "$ASSUME_YES" != "1" ]; then
    if [ ! -t 0 ]; then
      echo "Not undoing anything: this would change files, and there is no terminal to ask you. Re-run with --yes, or use --dry-run to look first." >&2
      exit "$EXIT_USAGE"
    fi
    for r in "${targets[@]}"; do
      if is_admin "$r"; then
        printf 'Undo %s (%s): put back %s system file(s); this asks for your password? [y/N] ' "$r" "$(run_when "$r")" \
          "$(count_rows "$(run_dir "$r")/journal.tsv" SYS)"
      else
        printf 'Undo %s (%s): %s file(s) added, %s replaced, %s preference domain(s), %s repositories? [y/N] ' "$r" "$(run_when "$r")" \
          "$(count_rows "$ROOT/$r/journal.tsv" NEW)" "$(count_rows "$ROOT/$r/journal.tsv" CHG)" "$(count_rows "$ROOT/$r/journal.tsv" DEF)" \
          "$(awk -F'\t' '$1 == "REPO" { s[$3] = 1 } END { print length(s) + 0 }' "$ROOT/$r/journal.tsv" 2>/dev/null)"
      fi
      read -r a || a=""
      case "$a" in [yY]|[yY][eE][sS]) ;; *) echo "Nothing was changed."; exit "$EXIT_OK" ;; esac
    done
  fi

  for r in "${targets[@]}"; do
    if is_admin "$r"; then admin_dirs+=("$(run_dir "$r")"); continue; fi
    restore_n=$((restore_n + 1))
    process_run "$r"
    [ "$N_FAILED" -gt 0 ] && N_ERROR=$((N_ERROR + N_FAILED))
  done
  LOG=/dev/null
  # Admin runs touch only system files, which no restore run touches, so they can go
  # after the restore runs: all of them in one call, newest first, one password.
  if [ "${#admin_dirs[@]}" -gt 0 ]; then
    make_private_tmp UNDO_TMP mm-undo || { fail "could not create a private temp folder"; exit "$EXIT_FAIL"; }
    counts="$UNDO_TMP/admin-counts"
    rc=0
    flags=()
    [ "$ACTION" = dry ] && flags+=(--dry-run)
    [ "$FORCE" = 1 ] && flags+=(--force)
    sorted=()
    while IFS= read -r a; do [ -n "$a" ] && sorted+=("$a"); done <<EOF
$(printf '%s\n' "${admin_dirs[@]}" | LC_ALL=C sort -r)
EOF
    MM_ADMIN_COUNTS="$counts" /bin/bash "$LIB_DIR/admin.sh" --undo-run ${flags[@]+"${flags[@]}"} "${sorted[@]}" || rc=$?
    if read -r a_rm a_rs a_kept _ a_fail < "$counts" 2>/dev/null; then
      T_REMOVED=$((T_REMOVED + a_rm)); T_RESTORED=$((T_RESTORED + a_rs)); T_KEPT=$((T_KEPT + a_kept))
      N_ERROR=$((N_ERROR + a_fail))
    elif [ "$rc" -ne 0 ]; then
      N_ERROR=$((N_ERROR + 1))
    fi
  fi

  if [ "$ACTION" = "apply" ] && [ "$RESTART_UI" = "1" ]; then
    log "  Restarting Dock, Finder, SystemUIServer to apply the old preferences..."
    killall Dock Finder SystemUIServer 2>/dev/null
    log "  Some settings only take effect after logout/restart."
  fi

  section "Summary"
  if [ "$restore_n" -eq 0 ]; then
    if [ "$ACTION" = "dry" ]; then log "Would remove $T_REMOVED file(s) and restore $T_RESTORED; $T_KEPT would be kept. Nothing was changed."
    else log "Removed $T_REMOVED file(s) and restored $T_RESTORED; $T_KEPT kept."; fi
  elif [ "$ACTION" = "dry" ]; then
    log "Would remove $T_REMOVED file(s), restore $T_RESTORED, put back $T_PREFS preference domain(s); $T_KEPT would be kept. Nothing was changed."
    [ "$T_REPOS" -gt 0 ] && log "Would move $T_REPOS restored repositor$([ "$T_REPOS" -eq 1 ] && echo y || echo ies) aside (into the run's undone-repos folder, not deleted)."
  else
    log "Removed $T_REMOVED file(s), restored $T_RESTORED, put back $T_PREFS preference domain(s); $T_KEPT kept."
    [ "$T_REPOS" -gt 0 ] && log "Moved $T_REPOS restored repositor$([ "$T_REPOS" -eq 1 ] && echo y || echo ies) aside, into the run's undone-repos folder (not deleted)."
  fi
  if [ "$T_KEPT" -gt 0 ]; then
    log "Kept items were changed after the run, by you or by a later run. To replace them (the current version is saved first): migrate undo --force RUN_ID"
  fi
  [ "$restore_n" -gt 0 ] && log "Not undone: Homebrew packages, editor extensions and language versions the restore installed."
  [ "${#admin_dirs[@]}" -gt 0 ] && log "Not undone: what the admin steps installed (Command Line Tools, Homebrew, MacPorts, ports, swiftDialog)."
  if [ "$N_ERROR" -gt 0 ]; then exit "$EXIT_FAIL"; fi
  if [ "$T_KEPT" -gt 0 ]; then exit "$EXIT_WARN"; fi
  exit "$EXIT_OK"
}

main
