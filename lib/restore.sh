#!/usr/bin/env bash
#
# restore.sh - Reapply captured Mac configuration on a NEW machine.
#
# RUN THIS ON YOUR NEW MAC, after the data folder has fully arrived.
#
# Safety model:
#   - `--plan` lists files to add (NEW), keep (KEEP) or explicitly replace (CHG)
#     and preference domains to import. Existing files stay by default.
#   - Non-destructive: a file it would overwrite is first copied to a backup
#     kept on THIS Mac (~/.migration-machine-state/restores/<run>/backup), never in the
#     data folder (which may sync to the cloud). The first backup of a file wins,
#     so the original survives even when two phases touch the same file.
#   - Reversible: every change is written to a journal, and `migrate undo`
#     rolls a run back.
#   - Idempotent: identical files are left alone ("SAME"), so a re-run only does
#     what is left to do.
#   - Honest: the exit code is 0 only when everything worked, 3 when it finished
#     with warnings, 1 when something important failed (for example a wrong
#     secrets passphrase).
#
# Usage:
#   migrate restore --plan        # show what would change; change nothing
#   migrate restore --plan --diff # also show text diffs (files with credentials excluded)
#   migrate restore               # interactive, confirm each phase
#   migrate restore --yes         # run all phases without prompting
#   migrate restore --replace-existing --only dotfiles  # explicitly replace conflicting files
#   migrate restore --rewrite-home /Users/oldname  # adapt paths in new text settings only
#   migrate restore --only PHASE  # one phase:
#       brew dotfiles config editors apps macos browser fonts extras toolchains secrets repos
#   migrate restore --fingerprint ID   # refuse unless the folder is the capture you noted
#   migrate restore --skip-verify      # do not check the folder against SHA256SUMS (not advised)
#
# Before anything else it checks the data folder against SHA256SUMS, so a
# half-synced or altered folder is refused instead of half-restored.
#
# `--dry-run` is accepted as an alias for `--plan`.
#
set -o pipefail

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ALL_PHASES="brew dotfiles config editors apps macos browser fonts extras toolchains secrets repos"

PLAN=0
DIFF=0
ASSUME_YES=0
FILE_POLICY=add
OLD_HOME=""
ONLY=""
SKIP_VERIFY=0
FINGERPRINT=""

usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --plan|--dry-run) PLAN=1 ;;
    --diff)           DIFF=1 ;;
    --yes|-y)         ASSUME_YES=1 ;;
    --replace-existing) FILE_POLICY=replace ;;
    --rewrite-home)
      shift
      OLD_HOME="${1:-}"
      if ! [[ "$OLD_HOME" =~ ^/Users/[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] ||
         ! [[ "$HOME" =~ ^/[A-Za-z0-9_./-]+$ ]]; then
        echo "--rewrite-home needs the old /Users/shortname and a plain destination path" >&2
        exit 2
      fi ;;
    --skip-verify)    SKIP_VERIFY=1 ;;
    --fingerprint)    shift; FINGERPRINT="${1:-}" ;;
    --only)
      shift
      ONLY="${1:-}"
      case " $ALL_PHASES " in
        *" $ONLY "*) ;;
        *) echo "Unknown phase '${ONLY}'. Choose one of: $ALL_PHASES" >&2; exit 2 ;;
      esac ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
[ "$DIFF" = "1" ] && PLAN=1

: "${MIGRATION_DATA:=$HOME/migration-data}"
BASE="$MIGRATION_DATA"
PAYLOAD="$BASE/payload"
MANIFEST="$BASE/manifest"
SECRETS_DIR="$BASE/secrets"
LOGS="$BASE/logs"
STAMP="$(date +%Y%m%d-%H%M%S)"

# Never create the data folder: a mistyped --data path must not turn into an empty one.
if [ -z "${MIGRATE_NO_LOG:-}" ] && [ -d "$BASE" ] && mkdir -p "$LOGS" 2>/dev/null; then LOG="$LOGS/restore-$STAMP.log"; else LOG=/dev/null; fi

# shellcheck source=common.sh
. "$LIB_DIR/common.sh"
# shellcheck source=scan.sh
. "$LIB_DIR/scan.sh"
# shellcheck source=integrity.sh
. "$LIB_DIR/integrity.sh"
# shellcheck source=repos.sh
. "$LIB_DIR/repos.sh"

install_traps

N_NEW=0
N_CHG=0
N_SAME=0
N_KEPT=0
COVERAGE_FILE=""
N_DEF=0
N_SKIP=0   # files place_file left alone (a folder in the way, an unsafe name)
KEEP_DIR_MODES=0   # 1 in the secrets phase: new folders keep the bundle's privacy
BUNDLE_ROOT=""     # the opened bundle, while KEEP_DIR_MODES=1
BUNDLE_MNT=""      # where the encrypted bundle is open (once per run, for secrets and repos)
N_REPO_NEW=0       # repositories restored (or, in a plan, to restore)
N_REPO_SAME=0      # already restored
N_REPO_KEPT=0      # something else is in their place

RUN_DIR=""
BACKUP=""
JOURNAL=""
JOURNAL_OK=1

# journal_add LINE -> append LINE to the undo journal and confirm it is there. A change
# that could not be recorded cannot be undone, so the caller rolls it back, and once an
# append has failed nothing else is changed in this run.
journal_add() {
  [ "$JOURNAL_OK" = "1" ] || return 1
  if printf '%s\n' "$1" 2>>"$LOG" >> "$JOURNAL" && [ "$(tail -n 1 "$JOURNAL" 2>/dev/null)" = "$1" ]; then
    return 0
  fi
  JOURNAL_OK=0
  return 1
}
journal_broken() {
  fail "could not write the undo journal ($JOURNAL), so undo could not reverse $1. It was put back, and nothing else will be changed in this run. Free some space or fix the permissions of $(state_dir), then run restore again."
}

# A run folder + journal exist only when something will actually be changed.
init_run() {
  [ "$PLAN" = "1" ] && return 0
  [ -n "$RUN_DIR" ] && return 0
  [ "$JOURNAL_OK" = "1" ] || return 1
  local root n=1 d
  ensure_private_state
  root="$(state_dir)/restores"
  mkdir -p "$root" && chmod 700 "$root" 2>/dev/null
  d="$root/restore-$STAMP"
  while [ -e "$d" ]; do n=$((n + 1)); d="$root/restore-$STAMP-$n"; done
  mkdir -p "$d/backup" || { fail "cannot create $d"; return 1; }
  chmod 700 "$d" "$d/backup" 2>/dev/null
  JOURNAL="$d/journal.tsv"
  if ! : 2>>"$LOG" > "$JOURNAL"; then
    fail "cannot create the undo journal in $d, so nothing will be changed in this run"
    rmdir "$d/backup" "$d" 2>/dev/null
    JOURNAL=""; JOURNAL_OK=0
    return 1
  fi
  RUN_DIR="$d"
  BACKUP="$d/backup"
}

confirm() {
  [ "$PLAN" = "1" ] && return 0
  [ "$ASSUME_YES" = "1" ] && return 0
  local a=""
  printf '%s [y/N] ' "$1"
  read -r a || true
  case "$a" in [yY]|[yY][eE][sS]) return 0 ;; *) return 1 ;; esac
}

should_run() { [ -z "$ONLY" ] || [ "$ONLY" = "$1" ]; }

plan_line() { printf '  %-4s %s%s\n' "$1" "$2" "${3:+  $3}" | tee -a "$LOG"; }

# ----------------------------------------------------------------------------
# The engine: place SRC at DEST, never losing what is already there.
# ----------------------------------------------------------------------------
same_content() {
  if [ -L "$1" ]; then
    [ -L "$2" ] && [ "$(readlink "$1")" = "$(readlink "$2")" ]
    return
  fi
  # A script that lost its executable bit is not "already restored", even when its
  # bytes match, and neither is a key or credential that other users can read here
  # but could not on the old Mac. Both must appear in the plan.
  [ -f "$2" ] && [ ! -L "$2" ] && cmp -s "$1" "$2" && same_exec "$1" "$2" && no_wider_access "$1" "$2"
}

# no_wider_access SRC DEST -> 0 unless DEST lets group or others do something SRC did not.
no_wider_access() {
  local s d
  s="$(placed_mode "$1" "$2")"; d="$(mode_of "$2")"
  [ -n "$s" ] && [ -n "$d" ] || return 0
  [ $(( 8#$d & 8#077 & ~8#$s )) -eq 0 ]
}

# dir_deny DIR -> the group/other permission bits DIR keeps out (no x for them), as a number.
dir_deny() {
  local m d=0
  m="$(mode_of "$1")"
  if [ -n "$m" ]; then
    [ $(( 8#$m & 8#010 )) -eq 0 ] && d=$(( d | 8#070 ))
    [ $(( 8#$m & 8#001 )) -eq 0 ] && d=$(( d | 8#007 ))
  fi
  echo "$d"
}

# placed_mode SRC [DEST] -> the mode SRC is placed with at DEST. In the secrets phase a
# file inside a folder that group or others could not enter was private on the old Mac
# whatever its own mode. When the matching folder here is already there and open
# (restore does not change a folder that exists), the file itself loses those bits.
# A folder restore creates copies its counterpart's limits, so it keeps them out too.
placed_mode() {
  local m s d x deny=0 have=0
  # Set permissions on the staged copy, never on unrelated destination files.
  case "${2:-}" in
    "$HOME"/.ssh/*.pub) printf '644'; return ;;
    "$HOME"/.ssh/known_hosts*) ;;
    "$HOME"/.ssh/*|"$HOME"/.gnupg/*|"$HOME"/.netrc|"$HOME"/.git-credentials|"$HOME"/.npmrc|"$HOME"/.pypirc|"$HOME"/.aws/credentials)
      printf '600'; return ;;
  esac
  m="$(mode_of "$1")"
  if [ "$KEEP_DIR_MODES" = "1" ] && [ -n "$m" ] && [ -n "$BUNDLE_ROOT" ] && [ -n "${2:-}" ]; then
    s="$(dirname "$1")"; d="$(dirname "$2")"
    while [ "${s#"$BUNDLE_ROOT"/}" != "$s" ]; do
      x="$(dir_deny "$s")"; deny=$(( deny | x ))
      if [ -d "$d" ] && [ ! -L "$d" ]; then have=$(( have | $(dir_deny "$d") ))
      elif [ ! -e "$d" ] && [ ! -L "$d" ]; then have=$(( have | x )); fi
      s="$(dirname "$s")"; d="$(dirname "$d")"
    done
    m="$(printf '%o' $(( 8#$m & ~(deny & ~have) )))"
  fi
  printf '%s' "$m"
}

# plan_detail SRC DEST -> "+N -M lines" for text files (never prints content).
plan_detail() {
  local src="$1" dest="$2" adds dels
  [ ! -L "$src" ] && [ ! -L "$dest" ] && [ -f "$src" ] && [ -f "$dest" ] || return 0
  if cmp -s "$src" "$dest"; then printf '(permissions only)'; return 0; fi
  grep -qI . "$src" 2>/dev/null || { printf '(binary)'; return 0; }
  adds="$(diff "$dest" "$src" 2>/dev/null | grep -c '^>')"
  dels="$(diff "$dest" "$src" 2>/dev/null | grep -c '^<')"
  printf '(+%s -%s lines)' "$adds" "$dels"
}

# make_parent SRC DEST -> create DEST's missing parent folders. In the secrets phase
# SRC sits at the same depth below the opened bundle as DEST does below the home
# folder, so each new folder copies its counterpart's limits for group and others:
# a folder that was private on the old Mac is not created world-readable here.
make_parent() {
  if [ "$KEEP_DIR_MODES" = "1" ]; then mkdir_like "$(dirname "$1")" "$(dirname "$2")"
  else mkdir -p "$(dirname "$2")"; fi
}

# mkdir_like SRC_DIR DEST_DIR -> mkdir -p, where each folder it creates gets
# rwx for the owner plus SRC's group/other bits, never more than the umask allows.
mkdir_like() {
  local s="$1" d="$2" m um
  if [ -e "$d" ] || [ -L "$d" ]; then return 0; fi
  mkdir_like "$(dirname "$s")" "$(dirname "$d")" || return 1
  mkdir -m 700 "$d" || return 1
  case "$d/" in "$HOME"/.aws/|"$HOME"/.gnupg/*) return 0 ;; esac
  um="$(umask)"
  if [ -d "$s" ] && m="$(mode_of "$s")" && [ -n "$m" ]; then
    chmod "$(printf '%o' $(( 8#700 | (8#$m & 8#077 & ~8#$um) )))" "$d"
  else
    chmod "$(printf '%o' $(( 8#777 & ~8#$um )))" "$d"
  fi
}

# keep_private SRC TMP DEST -> give the copy SRC's placed mode at DEST (see placed_mode).
keep_private() {
  [ -L "$2" ] && return 0
  local m
  m="$(placed_mode "$1" "$3")"
  [ -z "$m" ] || [ "$m" = "$(mode_of "$2")" ] || chmod "$m" "$2" 2>>"$LOG"
}

# Never edit the capture. Rewrite only complete home prefixes in new, known
# text settings. The journal hashes the final bytes, not the source.
rewrite_config() {
  local file="$1" dest="$2" rc=0
  [ -n "$OLD_HOME" ] && [ "$OLD_HOME" != "$HOME" ] && [ ! -L "$file" ] || return 0
  case "${dest#"$HOME"/}" in
    .zshrc|.zprofile|.zshenv|.bashrc|.bash_profile|.profile|.gitconfig|.tmux.conf|.vimrc|.ideavimrc|.wezterm.lua|\
    .config/nvim/*.lua|.config/nvim/*.vim|.config/starship.toml|.config/helix/*.toml|\
    "Library/Application Support/Code/User/settings.json"|"Library/Application Support/Cursor/User/settings.json"|"Library/Application Support/VSCodium/User/settings.json") ;;
    *) return 0 ;;
  esac
  perl -e '
    use strict;
    use warnings;
    my ($file, $old, $new, $plan) = @ARGV;
    open my $in, "<:raw", $file or die "$!\n";
    exit 0 if -s $in > 4*1024*1024;
    my $text = "";
    while (1) {
      my $n = read($in, $text, 65536, length($text));
      die "$!\n" unless defined $n;
      last if !$n;
      exit 0 if length($text) > 4*1024*1024;
    }
    close $in or die "$!\n";
    exit 0 if index($text, "\0") >= 0;
    exit 0 unless $text =~ s{(?<![A-Za-z0-9_./-])\Q$old\E(?=/|[\s"\x27:;,)]|$)}{$new}g;
    if (!$plan) {
      # cp -p may have made this private staging copy read-only. keep_private
      # reapplies the destination mode before the file is linked into place.
      chmod 0600, $file or die "$!\n";
      open my $out, ">:raw", $file or die "$!\n";
      print {$out} $text or die "$!\n";
      close $out or die "$!\n";
    }
    exit 10;
  ' -- "$file" "$OLD_HOME" "$HOME" "$PLAN" 2>>"$LOG" || rc=$?
  case "$rc" in
    0) return 0 ;;
    10) plan_line PATH "$(tilde "$dest")" "$OLD_HOME -> $HOME" ;;
    *) fail "could not adapt home paths in $(tilde "$dest")"; return 1 ;;
  esac
}

add_file() {
  local src="$1" dest="$2" tmp
  # Both system calls fail if the destination appeared after the initial check.
  if [ -L "$src" ]; then
    perl -e 'my $t = readlink $ARGV[0]; defined($t) && symlink($t, $ARGV[1]) or die "$!\n"' "$src" "$dest"
    return
  fi
  tmp="$(mktemp "$(dirname "$dest")/.migrate.XXXXXX")" || return 1
  if ! { cp -pP "$src" "$tmp" && { [ -z "$COVERAGE_FILE" ] || cmp -s "$src" "$tmp"; } &&
         rewrite_config "$tmp" "$dest" && keep_private "$src" "$tmp" "$dest" &&
         { [ -z "$COVERAGE_FILE" ] || expected_sha="$(sha256_of "$tmp")"; } && link "$tmp" "$dest"; }; then
    rm -f "$tmp"
    return 1
  fi
  rm -f "$tmp" || warn "could not remove the staging file $tmp"
}

place_file() {
  local src="$1" dest="$2" kind b tmp sha rel mode policy="${3:-$FILE_POLICY}"
  case "$dest" in *"$TAB"*|*"$NL"*) warn "skipping a path that contains a tab or newline: $dest"; N_SKIP=$((N_SKIP + 1)); return 0 ;; esac
  # Apply this by destination: extras and the encrypted bundle can carry these too.
  case "$dest/" in
    "$HOME"/.hammerspoon/*|"$HOME"/Library/Application\ Support/Alfred/*|"$HOME"/Library/Application\ Support/espanso/*)
      policy=add ;;
  esac
  if link_above "$HOME" "$dest" >/dev/null; then
    warn "not writing through a linked folder: $(tilde "$dest")"
    N_SKIP=$((N_SKIP + 1)); return 0
  fi
  if [ -d "$dest" ] && [ ! -L "$dest" ]; then
    warn "cannot place $(tilde "$dest"): a folder is in the way"
    N_SKIP=$((N_SKIP + 1))
    return 0
  fi

  if [ ! -e "$dest" ] && [ ! -L "$dest" ]; then kind=NEW
  elif same_content "$src" "$dest"; then kind=SAME
  else kind=CHG; fi

  if [ "$kind" = "SAME" ]; then N_SAME=$((N_SAME + 1)); return 0; fi
  if [ "$policy" = add ] && [ "$kind" = CHG ]; then
    kind=KEEP
    N_KEPT=$((N_KEPT + 1))
    if [ "$PLAN" != 1 ]; then
      log "  KEEP  $(tilde "$dest") (existing file)"
      return 0
    fi
  fi

  if [ "$PLAN" = "1" ]; then
    plan_line "$kind" "$(tilde "$dest")" "$([ "$kind" != NEW ] && plan_detail "$src" "$dest")"
    case "$kind" in
      NEW) N_NEW=$((N_NEW + 1)); rewrite_config "$src" "$dest" || return 1 ;;
      CHG) N_CHG=$((N_CHG + 1)) ;;
    esac
    if [ "$DIFF" = "1" ] && [ "$kind" != NEW ] && [ ! -L "$src" ] && [ ! -L "$dest" ] && [ -f "$src" ] && [ -f "$dest" ] \
       && grep -qI . "$src" 2>/dev/null; then
      if file_has_secret "$src" || file_has_secret "$dest" || plist_has_secret "$src" || plist_has_secret "$dest"; then
        printf '       (diff hidden: one side looks like it holds a credential)\n'
      else
        diff -u "$dest" "$src" 2>/dev/null | sed -n '3,60p' | sed 's/^/       /'
      fi
    fi
    return 0
  fi

  init_run || return 1
  if [ "$JOURNAL_OK" != "1" ]; then N_SKIP=$((N_SKIP + 1)); return 1; fi
  rel="$(home_rel "$dest")"
  if [ "$kind" = "CHG" ]; then
    b="$BACKUP/$rel"
    if [ ! -e "$b" ] && [ ! -L "$b" ]; then
      if ! { mkdir -p "$(dirname "$b")" && cp -pP "$dest" "$b" 2>>"$LOG"; }; then
        fail "could not back up $(tilde "$dest"); left unchanged"
        return 1
      fi
    fi
  fi
  if ! make_parent "$src" "$dest" 2>>"$LOG"; then
    fail "could not create the folder for $(tilde "$dest")"
    return 1
  fi
  tmp="$dest.migrate-tmp.$$"
  if { [ "$kind" = NEW ] && add_file "$src" "$dest" 2>>"$LOG"; } ||
     { [ "$kind" = CHG ] && cp -pP "$src" "$tmp" 2>>"$LOG" && keep_private "$src" "$tmp" "$dest" && swap_in "$tmp" "$dest" 2>>"$LOG"; }; then
    sha="$(sha256_of "$dest")"
    # The mode it ends with is recorded too, so undo can tell a later chmod from no change.
    if [ -L "$dest" ]; then mode=""; else mode="$(mode_of "$dest")"; fi
    if [ "$kind" = "NEW" ]; then
      if ! journal_add "NEW$TAB$sha$TAB$dest$TAB$TAB$mode"; then
        rm -f "$dest" 2>>"$LOG"
        journal_broken "$(tilde "$dest")"
        return 1
      fi
      N_NEW=$((N_NEW + 1))
      if [ -n "${COVERAGE_FILE:-}" ]; then
        if [ -z "$sha" ] || [ "$sha" != "$expected_sha" ]; then
          fail "could not verify $(tilde "$dest") against the staged copy"
          return 1
        fi
        verified_sha="$sha"
      fi
    else
      if ! journal_add "CHG$TAB$sha$TAB$dest$TAB$rel$TAB$mode"; then
        if cp -pP "$b" "$tmp" 2>>"$LOG" && swap_in "$tmp" "$dest" 2>>"$LOG"; then
          journal_broken "$(tilde "$dest")"
        else
          rm -f "$tmp"
          fail "could not write the undo journal ($JOURNAL) and could not put $(tilde "$dest") back; its earlier version is at $b"
        fi
        return 1
      fi
      N_CHG=$((N_CHG + 1))
    fi
    log "  $kind  $(tilde "$dest")"
  else
    [ "$kind" = NEW ] || rm -f "$tmp"
    fail "could not write $(tilde "$dest")"
    return 1
  fi
}

# place SRC DEST: a file, symlink or whole folder (merged file by file).
place() {
  local src="$1" dest="$2" f rel
  if [ ! -e "$src" ] && [ ! -L "$src" ]; then return 0; fi
  if [ -d "$src" ] && [ ! -L "$src" ]; then
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      rel="${f#"$src"/}"
      is_junk_name "$(basename "$f")" && continue
      place_file "$f" "$dest/$rel"
    done < <(find "$src" \( -type f -o -type l \) 2>/dev/null | LC_ALL=C sort)
  else
    place_file "$src" "$dest"
  fi
  return 0
}

ensure_private_dir() {
  [ "$PLAN" = "1" ] && return 0
  [ -e "$1" ] || [ -L "$1" ] || mkdir -m 700 "$1" || fail "could not create $(tilde "$1")"
}

# ----------------------------------------------------------------------------
# Preference domains (defaults import), journaled so undo can put them back.
# ----------------------------------------------------------------------------
plist_key_count() { plutil -p "$1" 2>/dev/null | grep -cE '^  "'; }

# defaults import merges only the outer dictionary. Preserve nested local keys too.
merge_preferences() {
  # Do not launch Apple's Python installer in the middle of a restore.
  if [ "$(command -v python3)" = /usr/bin/python3 ] && [ "$(uname -s)" = Darwin ]; then
    /usr/bin/xcode-select -p >/dev/null 2>&1 || return 1
  fi
  python3 -I - "$@" <<'PY'
import plistlib, sys

def load(path):
    with open(path, 'rb') as f:
        value = plistlib.load(f)
    if not isinstance(value, dict):
        raise ValueError('expected a preferences dictionary')
    return value

def merge(local, incoming):
    for key, value in incoming.items():
        if isinstance(value, dict) and isinstance(local.get(key), dict):
            merge(local[key], value)
        else:
            local[key] = value

backup, source, output, added = sys.argv[1:]
local, incoming = load(backup), load(source)
new_keys = incoming.keys() - local.keys()
merge(local, incoming)
with open(output, 'wb') as f:
    # Leave unrelated keys out of the write, even if the app changed them since export.
    plistlib.dump({key: local[key] for key in incoming}, f, fmt=plistlib.FMT_BINARY)
with open(added, 'wb') as f:
    for key in sorted(new_keys):
        if not key or '\0' in key:
            raise ValueError('cannot journal preference key')
        f.write(key.encode('utf-8') + b'\0')
PY
}

import_domain() {
  local kind="$1" domain="$2" plist="$3" had=0 scratch backup
  if defaults read "$domain" >/dev/null 2>&1; then had=1; fi
  if [ "$PLAN" = "1" ]; then
    plan_line "IMPORT" "$domain" "($(plist_key_count "$plist") keys; $([ "$had" = 1 ] && echo 'merges into existing settings' || echo 'new domain'))"
    N_DEF=$((N_DEF + 1))
    return 0
  fi
  init_run || return 1
  if [ "$JOURNAL_OK" != "1" ]; then N_SKIP=$((N_SKIP + 1)); return 1; fi
  if [ "$had" = "1" ]; then
    mkdir -p "$BACKUP/.defaults"
    backup="$BACKUP/.defaults/$domain.plist"
    if ! make_private_tmp scratch prefs || ! defaults export "$domain" "$scratch/current.plist" 2>>"$LOG"; then
      fail "could not back up the current '$domain' preferences; not importing it"
      return 1
    fi
    if [ ! -f "$backup" ] && ! cp "$scratch/current.plist" "$backup"; then
      fail "could not save the original '$domain' preferences"
      return 1
    fi
    if ! merge_preferences "$scratch/current.plist" "$plist" "$scratch/merged.plist" "$scratch/added" 2>/dev/null ||
       ! cat "$scratch/added" >> "$backup.added"; then
      fail "could not merge '$domain'; settings left unchanged. Check both preference files and Python 3."
      return 1
    fi
    plist="$scratch/merged.plist"
  fi
  if defaults import "$domain" "$plist" 2>>"$LOG"; then
    if ! journal_add "DEF$TAB$kind$TAB$domain$TAB$had"; then
      if [ "$had" = "1" ]; then put_back_preferences "$domain" "$backup"
      else defaults delete "$domain" 2>>"$LOG"; fi
      journal_broken "the '$domain' preferences"
      return 1
    fi
    N_DEF=$((N_DEF + 1))
    log "  imported $domain"
  else
    warn "could not import '$domain' ($plist)"
  fi
}

# ----------------------------------------------------------------------------
# PHASE: Homebrew + Brewfile
# ----------------------------------------------------------------------------

phase_brew() {
  should_run brew || return 0
  section "Homebrew + packages"
  if [ ! -f "$MANIFEST/Brewfile" ]; then
    if [ -f "$MANIFEST/brew-version.txt" ]; then
      fail "the capture saw Homebrew but there is no Brewfile in the data folder, so no packages can be installed. Re-run capture on the old Mac."
    else
      log "No Brewfile in the data folder (the old Mac had no Homebrew); skipping."
    fi
    return 0
  fi
  local entries
  # shellcheck source=brew-apps.sh
  . "$LIB_DIR/brew-apps.sh"
  prepare_brewfile "$MANIFEST/Brewfile" || return 1
  if brewfile_empty; then
    log "No Brewfile entries left to install."
    return 0
  fi
  entries="$(grep -cE '^(tap|brew|cask|mas|vscode|whalebrew) ' "$BREW_FILE")"
  brew_env

  if [ "$PLAN" = "1" ]; then
    if has_cmd brew; then
      plan_line "BREW" "$entries entries in the Brewfile"
      brew bundle check --file="$BREW_FILE" --no-upgrade --verbose 2>/dev/null | sed 's/^/       /' | head -40
    else
      plan_line "BREW" "would install Homebrew, then $entries entries from the Brewfile"
    fi
    return 0
  fi

  confirm "Install Homebrew (if missing) and the remaining Brewfile entries ($entries)?" || { log "Skipped."; return 0; }
  if ! has_cmd brew; then
    # Homebrew's installer needs your password: admin.sh lists it, asks once, and
    # forgets the password again when it is done.
    if ! /bin/bash "$LIB_DIR/admin.sh" --step homebrew; then
      fail "Homebrew could not be installed. Run: migrate admin homebrew, then: migrate restore --only brew"
      return 1
    fi
    brew_env
  fi
  if ! has_cmd brew; then
    fail "Homebrew is installed but not on PATH. Open a new terminal and run: migrate restore --only brew"
    return 1
  fi
  log "  Running brew bundle (this can take a while)..."
  brew bundle install --file="$BREW_FILE" --no-upgrade 2>&1 | tee -a "$LOG"
  if [ "${PIPESTATUS[0]}" -ne 0 ]; then
    fail "brew bundle did not finish cleanly: some packages failed to install (see above). Re-run: migrate restore --only brew"
  else
    log "  All Brewfile entries are installed."
  fi
}

# ----------------------------------------------------------------------------
# PHASE: dotfiles
# ----------------------------------------------------------------------------
phase_dotfiles() {
  should_run dotfiles || return 0
  section "Dotfiles"
  [ -d "$PAYLOAD/dotfiles" ] || { log "No dotfiles captured; skipping."; return 0; }
  confirm "Restore shell/git/etc dotfiles into your home folder?" || { log "Skipped."; return 0; }

  local item
  for item in "$PAYLOAD"/dotfiles/.[!.]*; do
    [ -e "$item" ] && place "$item" "$HOME/$(basename "$item")"
  done

  if [ -d "$PAYLOAD/dotfiles/ssh" ]; then
    ensure_private_dir "$HOME/.ssh"
    place "$PAYLOAD/dotfiles/ssh/config"      "$HOME/.ssh/config"
    place "$PAYLOAD/dotfiles/ssh/known_hosts" "$HOME/.ssh/known_hosts"
  fi
  place "$PAYLOAD/shell-frameworks/custom" "$HOME/.oh-my-zsh/custom"
}

# ----------------------------------------------------------------------------
# PHASE: ~/.config
# ----------------------------------------------------------------------------
phase_config() {
  should_run config || return 0
  section "Tool configs under ~/.config"
  [ -d "$PAYLOAD/config" ] || { log "No ~/.config captured; skipping."; return 0; }
  confirm "Restore ~/.config tool directories?" || { log "Skipped."; return 0; }
  local item
  for item in "$PAYLOAD"/config/*; do
    [ -e "$item" ] && place "$item" "$HOME/.config/$(basename "$item")"
  done
}

# ----------------------------------------------------------------------------
# PHASE: editors
# ----------------------------------------------------------------------------
restore_editor() {
  local appdir="$1" cli="$2" userdir listfile ext have="" missing=0 done_n=0 skip_n=0 bad=0
  userdir="$HOME/Library/Application Support/$appdir/User"
  if [ -d "$PAYLOAD/editors/$appdir" ]; then
    place "$PAYLOAD/editors/$appdir/settings.json"    "$userdir/settings.json"
    place "$PAYLOAD/editors/$appdir/keybindings.json" "$userdir/keybindings.json"
    place "$PAYLOAD/editors/$appdir/snippets"         "$userdir/snippets"
  fi
  listfile="$MANIFEST/$cli-extensions.txt"
  [ -s "$listfile" ] || return 0
  if ! has_cmd "$cli"; then
    warn "$appdir extensions not installed: the '$cli' command is not on PATH. Install $appdir (the Brewfile may do it), then: migrate restore --only editors"
    return 0
  fi
  have="$("$cli" --list-extensions 2>/dev/null | tr '[:upper:]' '[:lower:]')"
  while IFS= read -r ext || [ -n "$ext" ]; do
    [ -z "$ext" ] && continue
    if printf '%s\n' "$have" | grep -qxF "$(printf '%s' "$ext" | tr '[:upper:]' '[:lower:]')"; then
      skip_n=$((skip_n + 1)); continue
    fi
    missing=$((missing + 1))
    if [ "$PLAN" = "1" ]; then
      plan_line "EXT" "$cli: $ext"
    elif "$cli" --install-extension "$ext" >>"$LOG" 2>&1; then
      done_n=$((done_n + 1)); log "  ext $ext"
    else
      bad=$((bad + 1)); warn "could not install $cli extension $ext"
    fi
  done < "$listfile"
  [ "$PLAN" = "1" ] || log "  $appdir: $done_n installed, $skip_n already present, $bad failed"
  return 0
}

phase_editors() {
  should_run editors || return 0
  section "Editors (VS Code / Cursor / VSCodium / Sublime)"
  confirm "Restore editor settings and reinstall extensions?" || { log "Skipped."; return 0; }
  restore_editor "Code"     "code"
  restore_editor "Cursor"   "cursor"
  restore_editor "VSCodium" "codium"
  place "$PAYLOAD/editors/sublime/User" "$HOME/Library/Application Support/Sublime Text/Packages/User"
}

# ----------------------------------------------------------------------------
# PHASE: app preferences
# ----------------------------------------------------------------------------
phase_apps() {
  should_run apps || return 0
  section "App preferences"
  confirm "Import third-party app preference domains?" || { log "Skipped."; return 0; }

  local plist domain
  for plist in "$MANIFEST"/app-prefs-*.plist; do
    [ -e "$plist" ] || continue
    domain="$(basename "$plist")"; domain="${domain#app-prefs-}"; domain="${domain%.plist}"
    import_domain app "$domain" "$plist"
  done
  # copy_dir appends the source basename to the staging directory.
  place "$PAYLOAD/app-support/Alfred/Alfred"           "$HOME/Library/Application Support/Alfred"
  place "$PAYLOAD/app-support/hammerspoon/.hammerspoon" "$HOME/.hammerspoon"
  place "$PAYLOAD/app-support/espanso/espanso"          "$HOME/Library/Application Support/espanso"
  [ "$PLAN" = "1" ] || log "  Note: quit an app before importing its prefs, or it may overwrite them on quit."
}

# ----------------------------------------------------------------------------
# PHASE: macOS defaults
# ----------------------------------------------------------------------------
phase_macos() {
  should_run macos || return 0
  section "macOS system defaults"
  [ -d "$MANIFEST/macos-defaults" ] || { log "No macOS defaults captured; skipping."; return 0; }
  confirm "Import macOS system defaults (Dock, Finder, keyboard, etc.)?" || { log "Skipped."; return 0; }

  local plist domain
  for plist in "$MANIFEST"/macos-defaults/*.plist; do
    [ -e "$plist" ] || continue
    domain="$(basename "$plist")"; domain="${domain%.plist}"
    import_domain sys "$domain" "$plist"
  done
  if [ "$PLAN" != "1" ]; then
    log "  Restarting Dock, Finder, SystemUIServer to apply..."
    killall Dock Finder SystemUIServer 2>/dev/null
    log "  Some settings only take effect after logout/restart."
  fi
  return 0
}

# ----------------------------------------------------------------------------
# PHASE: browsers
# ----------------------------------------------------------------------------
phase_browser() {
  should_run browser || return 0
  section "Browsers"
  [ -d "$PAYLOAD/browser" ] || { log "No browser files captured; skipping."; return 0; }
  log "Tip: signing into Chrome/Arc/Firefox restores bookmarks, history and extensions"
  log "more reliably. This phase only restores bookmark files."
  confirm "Restore captured browser bookmark files?" || { log "Skipped."; return 0; }

  place "$PAYLOAD/browser/chrome/Default/Bookmarks" "$HOME/Library/Application Support/Google/Chrome/Default/Bookmarks"
  place "$PAYLOAD/browser/brave/Default/Bookmarks"  "$HOME/Library/Application Support/BraveSoftware/Brave-Browser/Default/Bookmarks"
  place "$PAYLOAD/browser/edge/Default/Bookmarks"   "$HOME/Library/Application Support/Microsoft Edge/Default/Bookmarks"
  place "$PAYLOAD/browser/safari/Bookmarks.plist"   "$HOME/Library/Safari/Bookmarks.plist"
  [ -f "$MANIFEST/chrome-extension-ids.txt" ] && \
    log "  Chrome extension IDs are in manifest/chrome-extension-ids.txt (reinstall via sign-in or the Web Store)."
  return 0
}

# ----------------------------------------------------------------------------
# PHASE: fonts
# ----------------------------------------------------------------------------
phase_fonts() {
  should_run fonts || return 0
  section "Fonts"
  [ -d "$PAYLOAD/fonts/Fonts" ] || { log "No fonts captured; skipping."; return 0; }
  confirm "Install captured user fonts?" || { log "Skipped."; return 0; }
  place "$PAYLOAD/fonts/Fonts" "$HOME/Library/Fonts"
}

# ----------------------------------------------------------------------------
# PHASE: extras (IDE settings and anything listed in capture-extra-paths.txt)
# ----------------------------------------------------------------------------
phase_extras() {
  should_run extras || return 0
  section "Extra settings (Xcode, JetBrains, build tools, your own paths)"
  [ -d "$PAYLOAD/extra" ] || { log "No extra settings captured; skipping."; return 0; }
  confirm "Restore the extra captured settings into your home folder?" || { log "Skipped."; return 0; }
  place "$PAYLOAD/extra" "$HOME"
}

# ----------------------------------------------------------------------------
# PHASE: language toolchains (read back from manifest/toolchains/)
# ----------------------------------------------------------------------------
# tc_install LABEL ITEM... : run the remaining args, count a failure as a warning.
tc_run() {
  local label="$1"; shift
  if "$@" >>"$LOG" 2>&1; then log "  + $label"; return 0; fi
  warn "could not install $label (see $LOG)"
  return 1
}

find_nvm_sh() {
  local d p
  for d in "${NVM_DIR:-}" "$HOME/.nvm"; do
    [ -n "$d" ] && [ -s "$d/nvm.sh" ] && { printf '%s\n' "$d/nvm.sh"; return 0; }
  done
  if has_cmd brew; then
    p="$(brew --prefix nvm 2>/dev/null)"
    [ -n "$p" ] && [ -s "$p/nvm.sh" ] && { printf '%s\n' "$p/nvm.sh"; return 0; }
  fi
  return 1
}

# tc_list FILE -> the non-empty, non-comment lines of a toolchain list.
tc_list() { [ -s "$1" ] && grep -vE '^[[:space:]]*(#|$)' "$1"; }

phase_toolchains() {
  should_run toolchains || return 0
  section "Language toolchains"
  local t="$MANIFEST/toolchains" any=0 f
  for f in nvm-node pyenv rbenv npm-global pipx cargo asdf-plugins; do
    [ -s "$t/$f.txt" ] && any=1
  done
  [ "$any" = "1" ] || { log "No toolchain lists captured; skipping."; return 0; }
  confirm "Reinstall the captured language toolchains (node, python, ruby, global packages)?" || { log "Skipped."; return 0; }
  brew_env

  local v nvmsh nvmdir have missing nvm_default="" npm_bin="" npm_path="$PATH"

  # Node via nvm. It is always loaded with --no-use: otherwise it first switches to the
  # version a .nvmrc in the current folder names, and fails when that is not installed.
  # Every nvm call gets NVM_DIR set to the folder checked here: without it, nvm keeps
  # its versions beside nvm.sh, which for Homebrew's nvm is the formula's own folder.
  if [ -s "$t/nvm-node.txt" ]; then
    if nvmsh="$(find_nvm_sh)"; then
      nvmdir="${NVM_DIR:-$HOME/.nvm}"
      while IFS= read -r v; do
        # Versions live under $NVM_DIR/versions/node (older nvm: $NVM_DIR/v*).
        if [ -d "$nvmdir/versions/node/v$v" ] || [ -d "$nvmdir/v$v" ]; then
          log "  node v$v is already installed"; continue
        fi
        if [ "$PLAN" = "1" ]; then plan_line "NODE" "v$v via nvm"; continue; fi
        # shellcheck disable=SC2016
        tc_run "node v$v (nvm)" env NVM_DIR="$nvmdir" /bin/bash -c '. "$1" --no-use && nvm install "$2"' _ "$nvmsh" "$v"
      done < <(tc_list "$t/nvm-node.txt")
      if [ -s "$t/nvm-default.txt" ]; then
        nvm_default="$(cat "$t/nvm-default.txt")"
        if [ "$PLAN" != "1" ]; then
          # shellcheck disable=SC2016
          NVM_DIR="$nvmdir" /bin/bash -c '. "$1" --no-use && nvm alias default "$2"' _ "$nvmsh" "$nvm_default" >>"$LOG" 2>&1 && log "  + nvm default = $nvm_default"
        fi
        # Global npm packages belong to one node version, and a new terminal starts
        # nvm's default, which was set above in a child shell only. This process may
        # still run another node, so the npm globals below go through the default's
        # own npm instead.
        # shellcheck disable=SC2016
        v="$(NVM_DIR="$nvmdir" /bin/bash -c '. "$1" --no-use >/dev/null 2>&1; nvm which "$2" 2>/dev/null' _ "$nvmsh" "$nvm_default" | tail -1)"
        case "$v" in /*) [ -x "$v" ] && npm_bin="$(dirname "$v")" ;; esac
      fi
    else
      warn "node versions were captured but nvm is not installed. Install nvm (brew install nvm), then: migrate restore --only toolchains"
    fi
  fi

  # Python / Ruby via pyenv / rbenv
  local tool
  for tool in pyenv rbenv; do
    [ -s "$t/$tool.txt" ] || continue
    if ! has_cmd "$tool"; then
      warn "$tool versions were captured but $tool is not installed (brew install $tool), then: migrate restore --only toolchains"
      continue
    fi
    have="$("$tool" versions --bare 2>/dev/null)"
    while IFS= read -r v; do
      if printf '%s\n' "$have" | grep -qxF "$v"; then log "  $tool $v is already installed"; continue; fi
      if [ "$PLAN" = "1" ]; then plan_line "${tool%env}" "$v via $tool"; continue; fi
      tc_run "$tool $v" "$tool" install -s "$v"
    done < <(tc_list "$t/$tool.txt")
  done

  # npm globals
  if [ -s "$t/npm-global.txt" ]; then
    [ -n "$npm_bin" ] && PATH="$npm_bin:$PATH"
    if [ -n "$nvm_default" ] && [ -z "$npm_bin" ]; then
      if [ "$PLAN" = "1" ]; then
        plan_line "NPM" "install -g $(tc_list "$t/npm-global.txt" | paste -sd' ' -) (into node $nvm_default, once nvm has it)"
      else
        warn "nvm could not find node $nvm_default (the captured default), so the npm global packages were not installed: they would land in another node version. Fix nvm, then: migrate restore --only toolchains"
      fi
    elif has_cmd npm; then
      have="$(npm_read ls -g --depth=0 --parseable 2>/dev/null | sed 's#.*/node_modules/##')"
      missing=""
      while IFS= read -r v; do
        printf '%s\n' "$have" | grep -qxF "$v" || missing="$missing $v"
      done < <(tc_list "$t/npm-global.txt")
      if [ -z "$missing" ]; then log "  npm global packages: all present${npm_bin:+ (node $nvm_default)}"
      elif [ "$PLAN" = "1" ]; then plan_line "NPM" "install -g$missing${npm_bin:+ (into node $nvm_default)}"
      else
        # shellcheck disable=SC2086
        tc_run "npm global packages:$missing${npm_bin:+ (into node $nvm_default)}" npm install -g $missing
      fi
    else
      warn "npm global packages were captured but npm is not installed (install node first), then: migrate restore --only toolchains"
    fi
    PATH="$npm_path"
  fi

  # pipx
  if [ -s "$t/pipx.txt" ]; then
    if has_cmd pipx; then
      have="$(pipx list --short 2>/dev/null | awk '{print $1}')"
      while IFS= read -r v; do
        printf '%s\n' "$have" | grep -qxF "$v" && continue
        if [ "$PLAN" = "1" ]; then plan_line "PIPX" "$v"; continue; fi
        tc_run "pipx $v" pipx install "$v"
      done < <(tc_list "$t/pipx.txt")
    else
      warn "pipx tools were captured but pipx is not installed (brew install pipx), then: migrate restore --only toolchains"
    fi
  fi

  # cargo (compiles from source: slow, so it is reported clearly)
  if [ -s "$t/cargo.txt" ]; then
    if has_cmd cargo; then
      have="$(cargo install --list 2>/dev/null | awk '/^[^ ]/ {print $1}')"
      while IFS= read -r v; do
        printf '%s\n' "$have" | grep -qxF "$v" && continue
        if [ "$PLAN" = "1" ]; then plan_line "CARGO" "$v (compiles from source)"; continue; fi
        tc_run "cargo $v (compiling, this can be slow)" cargo install "$v"
      done < <(tc_list "$t/cargo.txt")
    else
      warn "cargo installs were captured but cargo is not installed (install rustup), then: migrate restore --only toolchains"
    fi
  fi

  # asdf: plugins only; versions come from ~/.tool-versions (run: asdf install)
  if [ -s "$t/asdf-plugins.txt" ]; then
    if has_cmd asdf; then
      have="$(asdf plugin list 2>/dev/null)"
      while IFS= read -r v; do
        printf '%s\n' "$have" | grep -qxF "$v" && continue
        if [ "$PLAN" = "1" ]; then plan_line "ASDF" "plugin $v"; continue; fi
        tc_run "asdf plugin $v" asdf plugin add "$v"
      done < <(tc_list "$t/asdf-plugins.txt")
      [ "$PLAN" = "1" ] || log "  asdf plugins added. Run 'asdf install' in your home folder to fetch the versions in ~/.tool-versions."
    else
      warn "asdf plugins were captured but asdf is not installed (brew install asdf), then: migrate restore --only toolchains"
    fi
  fi
  return 0
}

# ----------------------------------------------------------------------------
# PHASE: secrets (open the encrypted bundle privately and restore missing files)
# ----------------------------------------------------------------------------

# Preference exports that capture withheld because they hold a credential travel in
# the bundle under .migration-machine/withheld/manifest/. They are imported through
# the same journaled importer as every other domain, so undo can put them back; a
# domain that could not be imported counts as skipped.
restore_withheld_prefs() {
  local dir="$1" plist domain kind before
  [ -d "$dir" ] || return 0
  for plist in "$dir"/app-prefs-*.plist "$dir"/macos-defaults/*.plist; do
    [ -f "$plist" ] || continue
    domain="$(basename "$plist")"
    case "$plist" in
      */macos-defaults/*) kind=sys; domain="${domain%.plist}" ;;
      *)                  kind=app; domain="${domain#app-prefs-}"; domain="${domain%.plist}" ;;
    esac
    before="$N_DEF"
    import_domain "$kind" "$domain" "$plist"
    [ "$N_DEF" -gt "$before" ] || N_SKIP=$((N_SKIP + 1))
  done
  return 0
}

# Everything under .migration-machine/ in the bundle is placed as it is, except the
# repositories (the repos phase rebuilds them) and the preference exports above, which restore_withheld_prefs imports instead of leaving
# them lying in the home folder where nothing would ever apply them.
place_bundle_meta() {
  local mnt="$1" item="$2" f rel
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    rel="${f#"$mnt"/}"
    case "$rel" in
      .migration-machine/withheld/manifest/app-prefs-*.plist|.migration-machine/withheld/manifest/macos-defaults/*.plist) continue ;;
      .migration-machine/repos/*) continue ;;   # the repos phase rebuilds these
      .migration-machine/home-coverage.txt) continue ;;
      .migration-machine/selected/*) if [ -f "$MANIFEST/included-files" ]; then continue; fi ;;
    esac
    is_junk_name "$(basename "$f")" && continue
    place_file "$f" "$HOME/$rel"
  done < <(find "$item" \( -type f -o -type l \) 2>/dev/null | LC_ALL=C sort)
}

# open_bundle -> the encrypted bundle, opened at BUNDLE_MNT once per run, so the secrets
# and the repositories ask for its passphrase once.
# 0 open | 1 no passphrase | 2 could not be opened | 3 hdiutil is missing | 4 no mount point
open_bundle() {
  local arc=0
  if [ -n "$BUNDLE_MNT" ] && [ -d "$BUNDLE_MNT" ]; then return 0; fi
  BUNDLE_MNT=""
  has_cmd hdiutil || return 3
  attach_bundle "$SECRETS_DIR/secrets.dmg" BUNDLE_MNT || arc=$?
  [ "$arc" -eq 0 ] || { BUNDLE_MNT=""; return "$arc"; }
  if [ -z "$BUNDLE_MNT" ] || [ ! -d "$BUNDLE_MNT" ]; then BUNDLE_MNT=""; return 4; fi
  return 0
}

close_bundle() {
  [ -n "$BUNDLE_MNT" ] || return 0
  detach_bundle "$BUNDLE_MNT" || warn "could not detach the bundle; it will be retried on exit"
  BUNDLE_MNT=""
}

save_home_report() {
  local src="$1" digest="$2" target
  target="$(state_dir)/home-$digest.txt"
  if ! ensure_private_state || [ -L "$target" ] || [ -d "$target" ] ||
     ! mv -f "$src" "$target"; then
    fail "could not save the private home report"
    return 1
  fi
  log "Home report: $target"
  log "Check REVIEW and UNRESOLVED entries before erasing the old Mac."
}

phase_secrets() {
  should_run secrets || return 0
  section "Secrets (encrypted bundle)"
  local dmg="$SECRETS_DIR/secrets.dmg" state
  state="$(bundle_state "$MANIFEST")"
  if [ "$state" = "failed" ]; then
    fail "$(bundle_failed_reason "$MANIFEST" "$dmg")"
    return 0
  fi
  if [ ! -f "$dmg" ]; then
    if [ "$state" = "ok" ]; then
      fail "the capture made an encrypted bundle but $dmg is missing. Copy the whole data folder (including secrets/) and try again."
    else
      log "No secrets bundle found; skipping."
    fi
    return 0
  fi
  if [ "$PLAN" = "1" ]; then
    if [ -f "$MANIFEST/included-files" ]; then
      plan_line "SELECTED" "$(cat "$MANIFEST/included-files") file(s) in the encrypted bundle; existing files stay"
    fi
    plan_line "SECRETS" "encrypted bundle $(human_size "$dmg"); you will be asked for its passphrase; its contents are listed only after it is opened"
    return 0
  fi
  local prompt="Open the encrypted secrets bundle and restore keys/credentials?"
  if [ -f "$MANIFEST/selected-files" ]; then
    prompt="Add missing selected files without replacing existing files?"
  elif [ -f "$MANIFEST/included-files" ]; then
    prompt="Open the encrypted bundle to add missing selected files and restore keys/credentials?"
  fi
  confirm "$prompt" || { log "Skipped."; return 0; }

  local mnt item errs_before="$N_ERROR" skips_before="$N_SKIP" arc=0
  open_bundle || arc=$?
  case "$arc" in
    0) ;;
    1) fail "no passphrase was provided; secrets NOT restored"; return 1 ;;
    3) fail "hdiutil is not available (this needs macOS); the secrets bundle was NOT restored"; return 1 ;;
    4) fail "internal error: the opened bundle has no mount point; nothing was restored"; return 1 ;;
    *) fail "could not open the secrets bundle (wrong passphrase, or the file is damaged). Nothing was restored from it."; return 1 ;;
  esac
  mnt="$BUNDLE_MNT"
  local COVERAGE_FILE="" coverage_dir="" fingerprint="" expected_sha="" verified_sha="" outcome
  if grep -qx 'home_coverage=1' "$MANIFEST/machine.txt" 2>/dev/null; then
    local source_report="$mnt/.migration-machine/home-coverage.txt"
    if ! fingerprint="$(integrity_fingerprint "$BASE")" || ! [[ "$fingerprint" =~ ^[0-9a-f]{64}$ ]] ||
       [ -L "$mnt/.migration-machine" ] || [ -L "$source_report" ] || [ ! -f "$source_report" ] ||
       ! make_private_tmp coverage_dir migcoverage ||
       ! (umask 077; cat "$source_report" > "$coverage_dir/report" && printf '\n--- Destination files ---\n' >> "$coverage_dir/report"); then
      fail "cannot read the home coverage report"; return 1
    fi
    COVERAGE_FILE="$coverage_dir/report"
  fi
  if [ -f "$MANIFEST/selected-files" ] || [ -f "$MANIFEST/included-files" ]; then
    local list rel selected="$mnt/selected" count_file="$MANIFEST/selected-files"
    if [ -f "$MANIFEST/included-files" ]; then
      selected="$mnt/.migration-machine/selected"
      count_file="$MANIFEST/included-files"
    fi
    # shellcheck source=helper.sh
    . "$LIB_DIR/helper.sh"
    if link_above "$mnt" "$selected" >/dev/null || ! make_private_tmp list selected || ! find_link ||
       ! "$LINK_BIN" list-selected "$selected" "$(cat "$count_file")" "$BASE" "$(state_dir)" "$MIGRATE_ROOT" > "$list/files"; then
      fail "could not validate the selected files; nothing from the bundle was restored"; return 1
    fi
    KEEP_DIR_MODES=1; BUNDLE_ROOT="$selected"
    while IFS= read -r -d '' rel; do
      local old_same="$N_SAME" old_kept="$N_KEPT"
      verified_sha=""; expected_sha=""
      place_file "$BUNDLE_ROOT/$rel" "$HOME/$rel" add
      if [ -n "$COVERAGE_FILE" ]; then
        outcome=UNRESOLVED
        if [ -n "$verified_sha" ]; then outcome=VERIFIED
        elif [ "$N_KEPT" -gt "$old_kept" ]; then outcome=KEPT
        elif [ "$N_SAME" -gt "$old_same" ]; then
          if verified_sha="$(sha256_of "$BUNDLE_ROOT/$rel")" && [ -n "$verified_sha" ]; then outcome=IDENTICAL
          else fail "could not verify the existing copy of $rel"; fi
        fi
        printf '%s\t%s\t%s\n' "$outcome" "${verified_sha:--}" "$rel" >> "$COVERAGE_FILE" ||
          { fail "could not record the outcome for $rel"; return 1; }
      fi
    done < "$list/files"
    KEEP_DIR_MODES=0; BUNDLE_ROOT=""
    if [ -f "$MANIFEST/selected-files" ]; then return 0; fi
  fi
  if [ -n "$COVERAGE_FILE" ]; then
    save_home_report "$COVERAGE_FILE" "$fingerprint" || return 1
    COVERAGE_FILE=""
  fi
  log "  Bundle opened. Restoring secret material into your home folder..."
  local kept_before="$N_KEPT"
  ensure_private_dir "$HOME/.ssh"
  KEEP_DIR_MODES=1; BUNDLE_ROOT="$mnt"
  for item in "$mnt"/.[!.]* "$mnt"/*; do
    [ -e "$item" ] || [ -L "$item" ] || continue
    is_junk_name "$(basename "$item")" && continue
    if [ "$(basename "$item")" = ".migration-machine" ]; then
      place_bundle_meta "$mnt" "$item"
    else
      place "$item" "$HOME/$(basename "$item")"
    fi
  done
  KEEP_DIR_MODES=0; BUNDLE_ROOT=""
  restore_withheld_prefs "$mnt/.migration-machine/withheld/manifest"

  # The repos phase reads the same bundle; it is closed once that is done.
  should_run repos && [ -s "$MANIFEST/repos.tsv" ] || close_bundle
  if [ "$N_SKIP" -gt "$skips_before" ]; then
    fail "$((N_SKIP - skips_before)) secret item(s) were skipped (see the warnings above), so the secrets step is NOT marked as done. Fix the cause and run: migrate restore --only secrets"
  elif [ "$N_ERROR" -eq "$errs_before" ] && [ "$N_KEPT" -gt "$kept_before" ]; then
    rm -f "$(receipt_dir)/secrets" || fail "could not clear the previous secrets receipt"
    warn "Kept existing files from the secrets step. Review the KEEP lines; the bundle is not marked fully restored."
  elif [ "$N_ERROR" -eq "$errs_before" ]; then
    receipt_write secrets "$(sha256_of "$dmg") restored from $dmg"
    if [ -n "$JOURNAL" ] && ! journal_add "REC${TAB}secrets"; then
      rm -f "$(receipt_dir)/secrets"
      fail "could not write the undo journal ($JOURNAL), so the secrets step is NOT marked as done (undo could not clear the mark). Fix the cause and run: migrate restore --only secrets"
    else
      log "  Secrets restored. Verify with: ssh-add -l   and   gpg --list-secret-keys"
    fi
  else
    fail "some secret files could not be restored (see the errors above)"
  fi
}

# ----------------------------------------------------------------------------
# PHASE: repos (clone each repository again, then put back what only the old Mac had)
# ----------------------------------------------------------------------------
# repo_settled DEST CAPTURED -> 0 (and says so) when DEST is this capture's repository,
# restored here before, or a copy with the same work. Its state now decides the word:
# SAME, or changed since.
repo_settled() {
  local dest="$1" want="$2" now was
  [ -d "$dest/.git" ] || return 1
  now="$(repo_digest "$dest")"
  if was="$(repo_restored_as "$dest" "$want")"; then
    if [ "$now" = "$want" ] || [ "$now" = "$was" ]; then plan_line SAME "$(tilde "$dest")" "already restored"
    else plan_line SAME "$(tilde "$dest")" "restored earlier and changed since, so it is left as it is"; fi
  elif [ "$now" = "$want" ]; then
    # Its hooks and settings are in the encrypted bundle, which a plan does not open.
    plan_line SAME "$(tilde "$dest")" "a copy with the old Mac's work is already there; it is left alone (restore says so if it lacks the old Mac's hooks or settings)"
  else
    return 1
  fi
  N_REPO_SAME=$((N_REPO_SAME + 1))
}

plan_repos() {
  local rel from c s f want dest what
  log "  Each repository is cloned again from its remote, then gets back what only the old Mac had."
  log "  That work is in the encrypted bundle: you will be asked for its passphrase (once, for the secrets too)."
  while IFS="$TAB" read -r rel from c s f want; do
    [ -n "$rel" ] || continue
    repo_rel_ok "$rel" || { plan_line SKIP "$rel" "not a plain path inside your home folder"; continue; }
    dest="$HOME/$rel"
    repo_settled "$dest" "$want" && continue
    if [ -e "$dest/.git" ] || [ -L "$dest" ] || { [ -e "$dest" ] && [ ! -d "$dest" ]; }; then
      plan_line KEEP "$(tilde "$dest")" "something else is already there; it is left alone"
      N_REPO_KEPT=$((N_REPO_KEPT + 1)); continue
    fi
    if [ "$from" = "-" ]; then what="create it with its whole history (it had no remote)"
    else
      what="clone from $from"
      [ "$c" -gt 0 ] && what="$what, then add $c commit(s) that are on no remote"
      [ "$s" -gt 0 ] && what="$what, $s stash(es)"
      [ "$f" -gt 0 ] && what="$what, $f changed or untracked file(s)"
    fi
    [ -d "$dest" ] && [ -n "$(ls -A "$dest" 2>/dev/null)" ] && what="$what (the files already in its folder are kept if they match)"
    plan_line REPO "$(tilde "$dest")" "$what"
    N_REPO_NEW=$((N_REPO_NEW + 1))
  done < "$MANIFEST/repos.tsv"
}

phase_repos() {
  should_run repos || return 0
  section "Your code (git repositories)"
  local dmg="$SECRETS_DIR/secrets.dmg" list="$MANIFEST/repos.tsv" index arc=0 errs_before="$N_ERROR"
  local id rel item dest want rc scratch line kept=0
  if [ ! -s "$list" ]; then log "No repositories were captured; skipping."; return 0; fi
  if [ ! -f "$dmg" ] || [ "$(bundle_state "$MANIFEST")" != "ok" ]; then
    fail "the capture lists $(grep -c . "$list") repositories, but their work travels in the encrypted bundle, and this data folder has no usable one (see the secrets step). Re-run capture on the old Mac and copy the whole data folder again."
    return 1
  fi
  if ! git --version >/dev/null 2>&1; then
    fail "git does not work on this Mac yet, so no repository was restored. Install the Command Line Tools (xcode-select --install) or run 'brew install git', then run: migrate restore --only repos"
    return 1
  fi
  if [ "$PLAN" = "1" ]; then plan_repos; return 0; fi
  confirm "Clone your repositories and put back the work that only the old Mac had?" || { log "Skipped."; return 0; }

  open_bundle || arc=$?
  case "$arc" in
    0) ;;
    1) fail "no passphrase was provided; repositories NOT restored"; return 1 ;;
    3) fail "hdiutil is not available (this needs macOS); repositories NOT restored"; return 1 ;;
    *) fail "could not open the encrypted bundle (wrong passphrase, or the file is damaged); repositories NOT restored"; return 1 ;;
  esac
  index="$BUNDLE_MNT/.migration-machine/repos/index.tsv"
  if [ ! -f "$index" ]; then
    fail "the encrypted bundle holds no repositories, although the capture lists them. Re-run capture on the old Mac."
    close_bundle; return 1
  fi
  make_private_tmp scratch migrepo || { fail "could not create a temporary folder; repositories NOT restored"; close_bundle; return 1; }
  log "  Cloning each repository from its remote, then putting back what only the old Mac had..."
  while IFS="$TAB" read -r id rel; do
    [ -n "$id" ] || continue
    case "$id" in *[!a-z0-9]*) fail "the bundle's repository list is damaged (entry '$id')"; continue ;; esac
    if ! repo_rel_ok "$rel"; then fail "a repository in the bundle has an unsafe path ($rel); it was not restored"; continue; fi
    item="$BUNDLE_MNT/.migration-machine/repos/$id"; dest="$HOME/$rel"
    want="$(cat "$item/digest" 2>/dev/null)"
    [ "$JOURNAL_OK" = "1" ] || break
    # The run folder (and its undo journal) is made only when a repository is about to
    # be built: a re-run that finds them all restored changes nothing and leaves none.
    if [ ! -e "$dest/.git" ] && [ ! -L "$dest/.git" ] && [ ! -L "$dest" ] && { [ ! -e "$dest" ] || [ -d "$dest" ]; }; then
      init_run || break
    fi
    rm -rf "$scratch/w" && mkdir "$scratch/w"
    repo_restore "$item" "$dest" "$scratch/w"; rc=$?
    case "$rc" in
      0|3)
        N_REPO_NEW=$((N_REPO_NEW + 1))
        printf '%s\t%s\t%s\n' "$dest" "$want" "$REPO_DIGEST" >> "$(repos_record)" 2>>"$LOG"
        if [ "$rc" -eq 0 ]; then log "  + $(tilde "$dest"): $REPO_MSG"
        else warn "$(tilde "$dest"): $REPO_MSG"; fi
        while IFS= read -r line; do [ -n "$line" ] && log "      $line"; done <<EOF
$REPO_NOTES
EOF
        if ! journal_add "REPO$TAB$REPO_DIGEST$TAB$dest"; then
          fail "could not write the undo journal ($JOURNAL), so undo will not remove $(tilde "$dest") (it is complete; delete it by hand if you do not want it). Nothing else will be changed in this run."
          break
        fi
        ;;
      4) N_REPO_SAME=$((N_REPO_SAME + 1)); log "  = $(tilde "$dest"): $REPO_MSG" ;;
      5)
        if [ -d "$dest/.git" ] && { line="$(repo_restored_as "$dest" "$want")"; } && [ -n "$line" ]; then
          N_REPO_SAME=$((N_REPO_SAME + 1))
          if [ "$(repo_digest "$dest")" = "$line" ]; then log "  = $(tilde "$dest"): already restored"
          else log "  = $(tilde "$dest"): restored earlier and changed since, so it was left as it is"; fi
        else
          N_REPO_KEPT=$((N_REPO_KEPT + 1)); kept=1
          warn "$(tilde "$dest"): $REPO_MSG"
        fi
        ;;
      *) fail "$(tilde "$dest"): $REPO_MSG" ;;
    esac
  done < "$index"
  close_bundle
  if [ "$N_ERROR" -eq "$errs_before" ] && [ "$kept" -eq 0 ]; then
    receipt_write repos "$(sha256_of "$dmg") restored from $dmg"
    if [ -n "$JOURNAL" ] && ! journal_add "REC${TAB}repos"; then
      rm -f "$(receipt_dir)/repos"
      fail "could not write the undo journal ($JOURNAL), so the repos step is NOT marked as done. Fix the cause and run: migrate restore --only repos"
    else
      log "  Repositories restored. Remote branches come from each remote as it is today; other remotes than the one cloned from are fetched with: git fetch --all"
    fi
  elif [ "$kept" -eq 1 ]; then
    log "  Some repositories were left alone (see above), so the repos step is not marked as done."
  fi
}

# ----------------------------------------------------------------------------
# Is the data folder complete and unchanged? Checked before anything is touched.
# ----------------------------------------------------------------------------
verify_data_folder() {
  local rc=0
  if [ -n "$FINGERPRINT" ] && ! integrity_fp_match "$BASE" "$FINGERPRINT"; then
    fail "the data folder's fingerprint does not match '$FINGERPRINT'. It is not the capture you noted (or SHA256SUMS is missing). Nothing was restored."
    return 1
  fi
  if [ "${MIGRATE_VERIFIED:-0}" = "1" ]; then return 0; fi
  if [ "$SKIP_VERIFY" = "1" ]; then
    warn "the data folder was NOT checked against SHA256SUMS (--skip-verify)"
    return 0
  fi
  if integrity_incomplete "$BASE"; then
    fail "a capture into this folder never finished (.capture-in-progress is present). Run 'migrate capture' again on the old Mac. Nothing was restored."
    return 1
  fi
  integrity_check "$BASE" || rc=$?
  case "$rc" in
    0) log "Data folder verified: all $INT_N files match SHA256SUMS." ;;
    2) warn "no SHA256SUMS in the data folder (captured by an older version), so it cannot be proven complete. Run 'migrate capture' again to get one." ;;
    *)
      fail "the data folder does not match SHA256SUMS ($INT_MISSING missing, $INT_CHANGED changed, $INT_EXTRA not in the list). Nothing was restored."
      printf '%s' "$INT_REPORT" | tee -a "$LOG" >&2
      hint "Wait for any sync to finish and copy the whole folder again, then run: migrate verify"
      hint "To restore from it anyway (not advised): migrate restore --skip-verify"
      return 1 ;;
  esac
  return 0
}

# ----------------------------------------------------------------------------
# MAIN
# ----------------------------------------------------------------------------
main() {
  log "Migration restore started $(date)"
  log "Data folder: $BASE"
  if [ ! -d "$BASE" ]; then
    fail "the data folder does not exist: $BASE (run: migrate --data PATH restore, or copy it here first)"
    exit "$EXIT_FAIL"
  fi
  if [ ! -d "$PAYLOAD" ] && [ ! -d "$MANIFEST" ]; then
    fail "nothing to restore: $BASE has no payload/ or manifest/ folder. Run 'migrate capture' on the old Mac first."
    exit "$EXIT_FAIL"
  fi
  verify_data_folder || exit "$EXIT_FAIL"
  if grep -qx 'scope=home' "$MANIFEST/machine.txt" 2>/dev/null; then
    log "Home capture: local files, agent settings and browser bookmarks are in the encrypted step. Quit affected apps before restoring."
  fi
  if [ -f "$MANIFEST/included-files" ] && { [ -f "$MANIFEST/selected-files" ] ||
     [ "$(bundle_state "$MANIFEST")" != ok ] || [ ! -s "$SECRETS_DIR/secrets.dmg" ] ||
     ! grep -Eq '^[1-9][0-9]*$' "$MANIFEST/included-files"; }; then
    fail "selected files require a valid combined capture and encrypted bundle"
    exit "$EXIT_FAIL"
  fi
  if [ "$PLAN" = "1" ]; then
    log "*** PLAN ONLY: nothing will be changed ***"
  elif [ "$FILE_POLICY" = replace ]; then
    log "Replacement requested. Files are backed up on this Mac before replacement."
  else
    log "Keeping existing files. Preference imports merge settings separately."
  fi

  if [ -f "$MANIFEST/selected-files" ]; then
    if ! should_run secrets || [ "$(bundle_state "$MANIFEST")" != ok ]; then
      fail "selected files require the encrypted bundle; run migrate restore without --only on a verified selected capture"
      exit "$EXIT_FAIL"
    fi
    ALL_PHASES=secrets
    log "Selected files only: existing files stay on this Mac."
  fi
  for ph in $ALL_PHASES; do
    "phase_$ph"
  done
  close_bundle

  section "Summary"
  [ "$N_KEPT" -eq 0 ] || log "Keeping $N_KEPT existing file(s) on this Mac."
  if [ "$PLAN" = "1" ]; then
    log "Plan: $N_NEW new file(s), $N_CHG changed, $N_SAME already identical, $N_DEF preference domain(s) to import."
    [ $((N_REPO_NEW + N_REPO_SAME + N_REPO_KEPT)) -gt 0 ] && log "Repositories: $N_REPO_NEW to restore, $N_REPO_SAME already restored, $N_REPO_KEPT left alone."
    log "No changes were made. Run again without --plan to apply."
  else
    log "Applied: $N_NEW new file(s), $N_CHG changed, $N_SAME already identical, $N_DEF preference domain(s) imported."
    [ "$N_SKIP" -gt 0 ] && log "Skipped: $N_SKIP file(s) could not be placed (see the warnings above)."
    [ $((N_REPO_NEW + N_REPO_SAME + N_REPO_KEPT)) -gt 0 ] && log "Repositories: $N_REPO_NEW restored, $N_REPO_SAME already restored, $N_REPO_KEPT left alone."
    if [ -n "$RUN_DIR" ]; then
      log "Backups and undo journal: $RUN_DIR"
      log "Undo this run with: migrate undo"
    fi
    log "Result: $(result_word)  ($N_WARN warning(s), $N_ERROR error(s))"
    log "Next: migrate finish walks you through what only you can do here (app permissions"
    log "      and sign-ins), and checks each one. Open a new terminal window so shell and"
    log "      brew changes take effect."
  fi
  log "Full log: $LOG"
  finish_code
  exit $?
}

main
