#!/usr/bin/env bash
#
# core.sh - shared helpers for the migration machine.
# Sourced by provision.sh and (indirectly) by step scripts via the environment.
#
# macOS bash 3.2 compatible. No associative arrays, no mapfile.

# ----------------------------------------------------------------------------
# Logging
# ----------------------------------------------------------------------------
# Expects MIGRATE_LOG to be set by the caller; falls back to a temp file.
: "${MIGRATE_LOG:=/tmp/migrate-machine.log}"

log()  { printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$MIGRATE_LOG"; }
info() { log "INFO  $*"; }
warn() { log "WARN  $*"; }
err()  { log "ERROR $*"; }

# ----------------------------------------------------------------------------
# Small helpers
# ----------------------------------------------------------------------------
has_cmd() { command -v "$1" >/dev/null 2>&1; }

# Is a real GUI console session present for the current user?
gui_session() {
  has_cmd /usr/sbin/scutil || return 1
  local console
  console=$( echo "show State:/Users/ConsoleUser" | /usr/sbin/scutil 2>/dev/null | awk '/Name :/ { print $3 }' )
  [ -n "$console" ] && [ "$console" != "loginwindow" ] && [ "$console" = "$(id -un)" ]
}

# Run a validation expression. Empty expression => "no validation" => return 1
# (i.e. "not already satisfied", so the step will run).
validate() {
  local expr="$1"
  [ -z "$expr" ] && return 1
  /bin/bash -c "$expr" >/dev/null 2>&1
}

# ----------------------------------------------------------------------------
# Manifest safety
# ----------------------------------------------------------------------------
# A manifest is code in disguise: each step's `run` is executed and each
# `validation` is run with bash -c. These helpers keep a manifest from reaching
# outside the install, and keep its config from injecting environment variables.

# canonical_path <path> -> physical absolute path, resolving symlinks.
# Pure bash (macOS has no GNU realpath); the file or its parent must exist.
# Fails (rc 1) if the symlink chain is longer than 20 hops: an unresolved link
# would otherwise be reported at its own location, not its target's.
canonical_path() {
  local p="$1" link dir n=0
  while [ -h "$p" ] && [ "$n" -lt 20 ]; do
    link="$(readlink "$p")"
    case "$link" in
      /*) p="$link" ;;
      *)  p="$(dirname "$p")/$link" ;;
    esac
    n=$((n + 1))
  done
  [ -h "$p" ] && return 1
  if [ -d "$p" ]; then
    ( cd -P "$p" 2>/dev/null && pwd -P )
    return
  fi
  dir="$(cd -P "$(dirname "$p")" 2>/dev/null && pwd -P)" || return 1
  printf '%s/%s\n' "${dir%/}" "$(basename "$p")"
}

# path_within <path> <dir> -> 0 if <path> is <dir> or inside it (after resolving symlinks).
path_within() {
  local p d
  p="$(canonical_path "$1")" || return 1
  d="$(canonical_path "$2")" || return 1
  case "$p" in
    "$d"|"$d"/*) return 0 ;;
    *) return 1 ;;
  esac
}

# step_run_error <kit_dir> <run> -> prints why a step's `run` is not allowed
# (and returns 1), or prints nothing and returns 0 if it is a script that
# lives inside the kit.
step_run_error() {
  local kit="$1" run="$2"
  if [ -z "$run" ]; then echo "no \"run\" script given"; return 1; fi
  case "$run" in
    /*) echo "\"run\" must be relative to the install folder, not absolute ($run)"; return 1 ;;
  esac
  case "/$run/" in
    */../*) echo "\"run\" must not contain .. ($run)"; return 1 ;;
  esac
  if [ ! -f "$kit/$run" ]; then echo "script not found: $run"; return 1; fi
  if ! path_within "$kit/$run" "$kit"; then
    echo "\"run\" resolves outside the install folder ($run)"; return 1
  fi
  return 0
}

# valid_cfg_name <name> -> 0 if it is exactly CFG_ followed by A-Z, 0-9 or _.
valid_cfg_name() {
  case "$1" in
    CFG_?*) ;;
    *) return 1 ;;
  esac
  case "${1#CFG_}" in
    *[!A-Z0-9_]*) return 1 ;;
  esac
  return 0
}

# ----------------------------------------------------------------------------
# Manifest parsing
# ----------------------------------------------------------------------------
# Two emitters, each tries python3 first (fast, also used in CI/tests), then
# falls back to JavaScriptCore via osascript, which exists on a stock Mac even
# before the Command Line Tools are installed.

# have_python3 -> python3 is there and really runs. On a Mac without the Command
# Line Tools, /usr/bin/python3 is only a stub that opens Apple's install window,
# so it does not count (bootstrap installs the tools after the manifest is read).
XCODE_SELECT=/usr/bin/xcode-select
have_python3() {
  local d
  has_cmd python3 || return 1
  [ "$(command -v python3)" = /usr/bin/python3 ] && [ "$(uname -s)" = Darwin ] || return 0
  d="$("$XCODE_SELECT" -p 2>/dev/null)" && [ -n "$d" ] && [ -d "$d" ]
}

# emit_config <manifest> -> lines "CFG_<UPPERKEY>=value"
# Values are flattened to a single line so one config value can never spill
# into a second "KEY=value" line.
emit_config() {
  local manifest="$1"
  if have_python3; then
    MANIFEST="$manifest" python3 - "$manifest" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
def one_line(x): return str(x).replace("\r", " ").replace("\n", " ")
for k, v in (d.get("config") or {}).items():
    print("CFG_%s=%s" % (one_line(k).upper(), one_line(v)))
PY
  elif has_cmd osascript; then
    /usr/bin/osascript -l JavaScript -e '
      function run(argv){
        var app = Application.currentApplication(); app.includeStandardAdditions = true;
        var d = JSON.parse(app.read(Path(argv[0])));
        var c = d.config || {}; var out = [];
        function oneLine(x){ return (x == null ? "" : x.toString()).replace(/[\r\n]/g, " "); }
        Object.keys(c).forEach(function(k){ out.push("CFG_" + oneLine(k).toUpperCase() + "=" + oneLine(c[k])); });
        return out.join("\n");
      }' "$manifest"
  else
    err "No JSON parser available (need python3 or osascript)."
    return 1
  fi
}

# emit_steps <manifest> -> one line per step, fields separated by ASCII Unit
# Separator (\x1f): id, title, subtitle, run, validation, required(0/1).
# A non-whitespace separator is required so that empty fields (e.g. blank
# subtitle or validation) are preserved by `read` instead of being collapsed.
emit_steps() {
  local manifest="$1"
  if have_python3; then
    python3 - "$manifest" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
def clean(x): return str(x).replace("\t", " ").replace("\n", " ").replace("\x1f", " ")
for s in (d.get("steps") or []):
    row = [clean(s.get(k, "")) for k in ("id", "title", "subtitle", "run", "validation")]
    row.append("1" if s.get("required") else "0")
    print("\x1f".join(row))
PY
  elif has_cmd osascript; then
    /usr/bin/osascript -l JavaScript -e '
      function run(argv){
        var app = Application.currentApplication(); app.includeStandardAdditions = true;
        var d = JSON.parse(app.read(Path(argv[0])));
        function clean(x){ return (x == null ? "" : x.toString()).replace(/\t/g," ").replace(/\n/g," ").replace(/\x1f/g," "); }
        var out = [];
        (d.steps || []).forEach(function(s){
          var row = ["id","title","subtitle","run","validation"].map(function(k){ return clean(s[k]); });
          row.push(s.required ? "1" : "0");
          out.push(row.join("\x1f"));
        });
        return out.join("\n");
      }' "$manifest"
  else
    err "No JSON parser available (need python3 or osascript)."
    return 1
  fi
}
