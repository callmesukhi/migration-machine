#!/usr/bin/env bash
#
# survey.sh - map everything in your home folder and what a move to a new Mac
# would do with each item: move it, make it again, leave it, or ask you. It reads
# names and sizes only, never opens cloud folders, and changes nothing.
#
# Usage:
#   migrate scan [--all] [--json]
#   migrate scan --preview [--home]
#   migrate scan --move PATH | --skip PATH | --reset PATH | --reset all
#
#   --all          list every item, not just the biggest in each group
#   --json         print the map as JSON instead of the report
#   --preview      list the files and bytes selected by saved moves and skips
#   --home         preview supported home folders plus saved choices
#   --move PATH    move PATH (a file or folder in your home folder) to the new Mac
#   --skip PATH    leave PATH on this Mac
#   --reset PATH   forget your choice for PATH; --reset all forgets every choice
#
# --move, --skip and --reset only record your choice, and can be repeated. Run
# migrate scan again to see the map with them. A choice also covers everything
# inside PATH, unless you choose differently for something inside it.
#
# Your choices are kept in ~/.migration-machine-state/scan/choices.txt and the
# last map in ~/.migration-machine-state/scan/latest.json, readable only by you.
#
# macOS may ask whether this terminal may see your files or other apps' data.
# Allow it for a complete map: what could not be read is listed.
#
# capture and send apply saved choices to the usual backup. Use capture
# --selected with a new data folder for only the files marked --move.
#
# Exit codes: 0 everything is decided | 1 failed | 2 refused, nothing was done
#             | 3 a choice, unreadable path or cloud upload needs review
#
set -o pipefail

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${MIGRATE_ROOT:=$(cd "$LIB_DIR/.." && pwd)}"
: "${MIGRATION_DATA:=$HOME/migration-data}"

# shellcheck source=common.sh
. "$LIB_DIR/common.sh"
# shellcheck source=integrity.sh
. "$LIB_DIR/integrity.sh"
# shellcheck source=helper.sh
. "$LIB_DIR/helper.sh"

usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }

TAB="$(printf '\t')"
NL='
'

refuse() { printf 'ERROR: %s\n' "$*" >&2; exit "$EXIT_USAGE"; }

need_value() {
  [ -n "${2:-}" ] || refuse "$1 needs a path (see migrate scan --help)"
}

# norm_path PATH -> PATH made absolute (from the current folder), with "." and ".."
# worked out by name. Links are not followed: ~/Desktop may be a link, and the
# choice is about ~/Desktop, not where it points.
norm_path() {
  local p="$1" out="" part IFS=/
  case "$p" in /*) ;; *) p="$PWD/$p" ;; esac
  set -f
  # shellcheck disable=SC2086  # split on "/" on purpose
  set -- $p
  set +f
  for part in "$@"; do
    case "$part" in
      ''|.) ;;
      ..) out="${out%/*}" ;;
      *) out="$out/$part" ;;
    esac
  done
  printf '%s\n' "${out:-/}"
}

# choice_rel PATH MUST_EXIST -> sets REL to PATH relative to the home folder, or
# refuses: the path must be inside the home folder (not the folder itself).
choice_rel() {
  local raw="$1" p h hp
  case "$raw" in *"$TAB"*|*"$NL"*) refuse "a path with a tab or a line break cannot be recorded" ;; esac
  # shellcheck disable=SC2088  # a "~" the shell did not expand (it was quoted)
  case "$raw" in
    "~") raw="$HOME" ;;
    "~/"*) raw="$HOME/${raw#"~/"}" ;;
  esac
  p="$(norm_path "$raw")"
  h="$(norm_path "$HOME")"
  hp="$(cd "$HOME" 2>/dev/null && pwd -P)"
  case "$p" in
    "$h"/*) REL="${p#"$h"/}" ;;
    "$hp"/*) REL="${p#"$hp"/}" ;;
    "$h"|"$hp") refuse "that is your whole home folder: choose a file or folder inside it" ;;
    *) refuse "$raw is not inside your home folder ($(tilde "$h")): only what is in it can move" ;;
  esac
  if [ "$2" = 1 ] && [ ! -e "$p" ] && [ ! -L "$p" ]; then
    refuse "$(tilde "$p") does not exist"
  fi
}

# set_choice WHAT REL -> record "WHAT<TAB>REL" (WHAT empty: forget REL's choice).
set_choice() {
  local what="$1" rel="$2" tmp had=0
  tmp="$(umask 077 && mktemp "$SCAN_DIR/.choices.XXXXXX")" || { fail "cannot write in $(tilde "$SCAN_DIR")"; exit "$EXIT_FAIL"; }
  if [ -f "$CHOICES" ]; then
    grep -qF -x -- "move$TAB$rel" "$CHOICES" && had=1
    grep -qF -x -- "skip$TAB$rel" "$CHOICES" && had=1
    # Compared as strings: as numbers, 01 and 1 would be the same path.
    REL="$rel" awk -F'\t' '($2 "") != (ENVIRON["REL"] "")' "$CHOICES" > "$tmp" || { rm -f "$tmp"; fail "cannot read $(tilde "$CHOICES")"; exit "$EXIT_FAIL"; }
  fi
  [ -n "$what" ] && printf '%s\t%s\n' "$what" "$rel" >> "$tmp"
  mv -f "$tmp" "$CHOICES" || { rm -f "$tmp"; fail "cannot save $(tilde "$CHOICES")"; exit "$EXIT_FAIL"; }
  case "$what" in
    move) log "Recorded: move ~/$rel to the new Mac" ;;
    skip) log "Recorded: leave ~/$rel on this Mac" ;;
    *) if [ "$had" = 1 ]; then log "Forgot your choice for ~/$rel"; else log "There was no choice for ~/$rel"; fi ;;
  esac
}

# make_scan_dir -> the private folder for choices and maps, or exit.
make_scan_dir() {
  if ensure_private_state && (umask 077 && mkdir -p "$SCAN_DIR") && chmod 700 "$SCAN_DIR"; then
    return 0
  fi
  fail "cannot create $(tilde "$SCAN_DIR")"
  exit "$EXIT_FAIL"
}

all=0 json=0 preview=0 whole=()
ops=()
while [ $# -gt 0 ]; do
  case "$1" in
    --all)  all=1 ;;
    --json) json=1 ;;
    --preview) preview=1 ;;
    --home) whole=(--whole-home) ;;
    --move|--skip|--reset)
      need_value "$1" "${2:-}"
      ops+=("$1" "$2"); shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1 (see migrate scan --help)" >&2; exit "$EXIT_USAGE" ;;
  esac
  shift
done

SCAN_DIR="$(state_dir)/scan"
CHOICES="$SCAN_DIR/choices.txt"
if [ "${#whole[@]}" -gt 0 ] && [ "$preview" != 1 ]; then refuse "use --home with --preview"; fi

if [ "$preview" = 1 ]; then
  if [ "$all" = 1 ] || [ "$json" = 1 ] || [ "${#ops[@]}" -gt 0 ]; then
    refuse "use migrate scan --preview on its own after recording choices"
  fi
  find_link >&2 || exit "$EXIT_FAIL"
  exec "$LINK_BIN" stage-selected --preview "${whole[@]}" --home "$HOME" --state "$(state_dir)" \
    --data "$MIGRATION_DATA" --install "$MIGRATE_ROOT"
fi

# Check every path before recording any, so a mistake records nothing.
rels=()
i=0
while [ "$i" -lt "${#ops[@]}" ]; do
  op="${ops[$i]}" arg="${ops[$((i + 1))]}"
  if [ "$op" = "--reset" ] && [ "$arg" = "all" ]; then
    REL=""
  else
    must=1; [ "$op" = "--reset" ] && must=0
    choice_rel "$arg" "$must"
  fi
  rels+=("$REL")
  i=$((i + 2))
done

if [ "${#ops[@]}" -gt 0 ]; then
  if [ "$all" = 1 ] || [ "$json" = 1 ]; then
    refuse "--move, --skip and --reset only record a choice; run migrate scan on its own afterwards"
  fi
  make_scan_dir
  i=0
  while [ "$i" -lt "${#ops[@]}" ]; do
    op="${ops[$i]}" rel="${rels[$((i / 2))]}"
    case "$op" in
      --move) set_choice move "$rel" ;;
      --skip) set_choice skip "$rel" ;;
      --reset)
        if [ -z "$rel" ]; then
          rm -f "$CHOICES" && log "Forgot all your choices"
        else
          set_choice "" "$rel"
        fi ;;
    esac
    i=$((i + 2))
  done
  log "Run migrate scan to see the map with your choices."
  exit "$EXIT_OK"
fi

make_scan_dir
find_link >&2 || exit "$EXIT_FAIL"

args=(scan --home "$HOME" --out "$SCAN_DIR/latest.json" --choices "$CHOICES" --command "migrate scan"
  --own-install "$MIGRATE_ROOT" --own-state "$(state_dir)" --own-data "$MIGRATION_DATA")
[ "$all" = 1 ] && args+=(--all)
[ "$json" = 1 ] && args+=(--json)
rc=0
"$LINK_BIN" "${args[@]}" || rc=$?
exit "$rc"
