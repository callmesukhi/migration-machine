#!/usr/bin/env bash
#
# checklist.sh - what only you can do on the new Mac: app permissions and sign-ins.
# Sourced, never executed (by capture and finish). Needs common.sh first.
# macOS bash 3.2 compatible.
#
# Apple does not let a script grant Full Disk Access, Accessibility, Screen Recording
# or Input Monitoring, and sign-ins whose tokens live in the Keychain do not move. So
# capture writes manifest/finish-list.tsv, the list of those things the old Mac had,
# and finish walks you through each one on the new Mac and checks it.
#
# finish-list.tsv, one item per line (TAB separated):
#   perm    SERVICE  CLIENT_TYPE  CLIENT  NAME   an app permission (CLIENT_TYPE 0 = bundle id, 1 = path)
#   signin  gh       HOST         USER           the GitHub CLI was signed in to HOST
#   signin  aws      KEY          START_URL      KEY is sso-session:NAME or profile:NAME
#   signin  docker   REGISTRY                    Docker kept this login in the Keychain
#   note    permissions-unread                   the old Mac's permission list could not be read
#   note    keychain-review                      review passwords and certificate identities manually
#   note    browser-review                       verify imported profiles in the browser
#
# It never holds a token or a password: only names, hosts and URLs.

# shellcheck disable=SC2088  # "~/" is how a path in your home folder is kept in the list

CL_SERVICES="kTCCServiceSystemPolicyAllFiles kTCCServiceAccessibility kTCCServiceScreenCapture kTCCServiceListenEvent"
CL_LIST_HEADER="# migration-machine finish list v1"

# The values a list may hold. Anything else is dropped, so a changed list cannot slip
# a command option, a control character or a shell word into what finish runs or prints.
CL_RE_BUNDLE='^[A-Za-z0-9][A-Za-z0-9.-]*$'
CL_RE_HOST='^[A-Za-z0-9][A-Za-z0-9.-]*$'
CL_RE_USER='^[A-Za-z0-9][A-Za-z0-9-]*$'
CL_RE_AWSNAME='^[A-Za-z0-9][A-Za-z0-9._-]*$'
CL_RE_URL='^https://[A-Za-z0-9.-]+(/[A-Za-z0-9._~/#-]*)?$'
CL_RE_REGISTRY='^(https://)?[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]+)?(/[A-Za-z0-9._/-]*)?$'

# cl_ok REGEX VALUE -> 0 when VALUE is one line of printable text that matches REGEX.
cl_ok() {
  case "$2" in ""|*[[:cntrl:]]*) return 1 ;; esac
  [[ $2 =~ $1 ]]
}

# cl_name_ok VALUE -> an app name or a path that is safe to print and keep in a TSV.
cl_name_ok() {
  case "$1" in ""|*[[:cntrl:]]*) return 1 ;; esac
  return 0
}

cl_service_known() { case " $CL_SERVICES " in *" $1 "*) return 0 ;; esac; return 1; }

# ----------------------------------------------------------------------------
# App permissions (the TCC databases)
# ----------------------------------------------------------------------------
# cl_tcc_dbs -> the per-user and the system permission databases, one per line.
cl_tcc_dbs() {
  printf '%s\n' "$HOME/Library/Application Support/com.apple.TCC/TCC.db" \
    "${MIGRATE_TEST_SYSTEM_ROOT:-}/Library/Application Support/com.apple.TCC/TCC.db"
}

# cl_tcc_query DB -> "service<TAB>client_type<TAB>client" for each permission turned
# on in DB; 1 when DB cannot be read (reading it needs Full Disk Access). Read-only.
cl_tcc_query() {
  local in out
  has_cmd sqlite3 || return 1
  in="'kTCCServiceSystemPolicyAllFiles','kTCCServiceAccessibility','kTCCServiceScreenCapture','kTCCServiceListenEvent'"
  # macOS 11 and later say auth_value = 2; older ones said allowed = 1.
  out="$(sqlite3 -readonly -separator "$TAB" "$1" "SELECT service, client_type, client FROM access WHERE auth_value = 2 AND service IN ($in);" 2>/dev/null)" \
    || out="$(sqlite3 -readonly -separator "$TAB" "$1" "SELECT service, client_type, client FROM access WHERE allowed = 1 AND service IN ($in);" 2>/dev/null)" \
    || return 1
  printf '%s\n' "$out" | awk -F'\t' -v svc=" $CL_SERVICES " 'NF == 3 && index(svc, " " $1 " ") && ($2 == "0" || $2 == "1") && $3 != ""'
}

# cl_tcc_load -> CL_TCC_ROWS (all rows from every database) and CL_TCC_OK (1 when
# every database that exists could be read, and at least one exists).
CL_TCC_ROWS=""
CL_TCC_OK=0
cl_tcc_load() {
  local db rows seen=0 bad=0
  CL_TCC_ROWS=""; CL_TCC_OK=0
  while IFS= read -r db; do
    [ -e "$db" ] || continue
    seen=1
    if rows="$(cl_tcc_query "$db")"; then
      [ -n "$rows" ] && CL_TCC_ROWS="$CL_TCC_ROWS$rows$NL"
    else
      bad=1
    fi
  done <<EOF
$(cl_tcc_dbs)
EOF
  [ "$seen" = 1 ] && [ "$bad" = 0 ] && CL_TCC_OK=1
  return 0
}

# cl_tcc_has SERVICE TYPE CLIENT -> 0 when that permission is on (after cl_tcc_load).
cl_tcc_has() {
  printf '%s' "$CL_TCC_ROWS" | awk -F'\t' -v s="$1" -v t="$2" -v c="$3" '$1 == s && $2 == t && $3 == c { f = 1 } END { exit !f }'
}

# ----------------------------------------------------------------------------
# Installed apps, by bundle id
# ----------------------------------------------------------------------------
cl_app_roots() {
  local r="${MIGRATE_TEST_SYSTEM_ROOT:-}"
  printf '%s\n' "$r/Applications" "$r/Applications/Utilities" "$HOME/Applications" \
    "$r/System/Applications" "$r/System/Applications/Utilities"
}

# cl_app_index -> CL_APPS: "bundle_id<TAB>path" for every app in the usual folders
# (and one folder below /Applications, where suites keep theirs).
CL_APPS=""
CL_APPS_DONE=0
cl_app_index() {
  local root app plists=() xml
  [ "$CL_APPS_DONE" = 1 ] && return 0
  CL_APPS_DONE=1; CL_APPS=""
  while IFS= read -r root; do
    [ -d "$root" ] || continue
    for app in "$root"/*.app "$root"/*/*.app; do
      [ -f "$app/Contents/Info.plist" ] || continue
      case "$app" in *"$TAB"*|*"$NL"*) continue ;; esac
      plists+=("$app/Contents/Info.plist")
    done
  done <<EOF
$(cl_app_roots)
EOF
  [ "${#plists[@]}" -gt 0 ] || return 0
  # Most apps keep Info.plist as XML: one awk run reads them all. The rest are binary
  # plists, which plutil reads one at a time.
  xml="$(awk '
    FNR == 1 { want = 0 }
    (FILENAME in done) { next }
    want && /<string>/ { s = $0; sub(/.*<string>/, "", s); sub(/<\/string>.*/, "", s); print FILENAME "\t" s; done[FILENAME] = 1; next }
    /<key>CFBundleIdentifier<\/key>/ {
      s = $0
      if (s ~ /<key>CFBundleIdentifier<\/key>[ \t]*<string>/) {
        sub(/.*<key>CFBundleIdentifier<\/key>[ \t]*<string>/, "", s); sub(/<\/string>.*/, "", s)
        print FILENAME "\t" s; done[FILENAME] = 1
      } else want = 1
    }' "${plists[@]}" 2>/dev/null)"
  local p id found=""
  while IFS="$TAB" read -r p id; do
    [ -n "$p" ] || continue
    found="$found$p$NL"
    cl_ok "$CL_RE_BUNDLE" "$id" || continue
    CL_APPS="$CL_APPS$id$TAB${p%/Contents/Info.plist}$NL"
  done <<EOF
$xml
EOF
  has_cmd plutil || return 0
  for p in "${plists[@]}"; do
    case "$NL$found" in *"$NL$p$NL"*) continue ;; esac
    id="$(plutil -extract CFBundleIdentifier raw -o - "$p" 2>/dev/null)"
    cl_ok "$CL_RE_BUNDLE" "$id" || continue
    CL_APPS="$CL_APPS$id$TAB${p%/Contents/Info.plist}$NL"
  done
  return 0
}

# cl_app_path BUNDLE_ID -> the installed app with that bundle id; 1 when there is none.
# Call cl_app_index first in the calling shell, so a $(cl_app_path ...) reuses it.
cl_app_path() {
  local p
  cl_app_index
  p="$(printf '%s' "$CL_APPS" | awk -F'\t' -v id="$1" '$1 == id { print $2; exit }')"
  [ -n "$p" ] || return 1
  printf '%s\n' "$p"
}

# A program in your home folder is kept as ~/PATH, so it is found on a new Mac where
# your home folder has another name.
cl_path_store()  { case "$1" in "$HOME"/*) printf '~/%s\n' "${1#"$HOME"/}" ;; *) printf '%s\n' "$1" ;; esac; }
cl_path_expand() { case "$1" in "~/"*) printf '%s/%s\n' "$HOME" "${1#"~/"}" ;; *) printf '%s\n' "$1" ;; esac; }

# cl_path_on_disk PATH -> where a program the permission was given to is on this Mac:
# PATH itself, or the same program under the other Homebrew prefix (an Intel Mac's
# /usr/local, an Apple silicon Mac's /opt/homebrew). 1 when neither is there.
cl_path_on_disk() {
  local r="${MIGRATE_TEST_SYSTEM_ROOT:-}" alt=""
  case "$1" in
    "$HOME"/*) [ -e "$1" ] && { printf '%s\n' "$1"; return 0; }; return 1 ;;
    /usr/local/*)    alt="/opt/homebrew/${1#/usr/local/}" ;;
    /opt/homebrew/*) alt="/usr/local/${1#/opt/homebrew/}" ;;
  esac
  [ -e "$r$1" ] && { printf '%s\n' "$1"; return 0; }
  [ -n "$alt" ] && [ -e "$r$alt" ] && { printf '%s\n' "$alt"; return 0; }
  return 1
}

# cl_path_client_ok PATH -> a program you would have given a permission to yourself:
# under /Applications, your home folder, a Homebrew prefix, or the SSH helper (Full
# Disk Access for Remote Login). macOS's own helpers are left out.
cl_path_client_ok() {
  cl_name_ok "$1" || return 1
  case "$1" in *"$TAB"*|*/../*|*/..) return 1 ;; esac
  case "$1" in
    /Applications/*|"$HOME"/*|/opt/homebrew/*|/usr/local/*|/usr/libexec/sshd-keygen-wrapper) return 0 ;;
  esac
  return 1
}

# ----------------------------------------------------------------------------
# Capture: write the list (on the old Mac)
# ----------------------------------------------------------------------------
# cl_capture_perms -> perm lines for the old Mac's permissions; 1 when unreadable.
cl_capture_perms() {
  local svc t client app name
  cl_tcc_load
  [ "$CL_TCC_OK" = 1 ] || return 1
  # Build the app index here: cl_app_path runs in $(...) below, so an index it built
  # there would be thrown away and built again for every permission.
  cl_app_index
  while IFS="$TAB" read -r svc t client; do
    [ -n "$client" ] || continue
    if [ "$t" = 0 ]; then
      cl_ok "$CL_RE_BUNDLE" "$client" || continue
      app="$(cl_app_path "$client")" || continue
      name="$(basename "$app" .app)"
    else
      cl_path_client_ok "$client" || continue
      cl_path_on_disk "$client" >/dev/null || continue
      name="$(basename "$client")"
      client="$(cl_path_store "$client")"
    fi
    cl_name_ok "$name" || continue
    printf 'perm\t%s\t%s\t%s\t%s\n' "$svc" "$t" "$client" "$name"
  done <<EOF | awk '!seen[$0]++'
$CL_TCC_ROWS
EOF
  return 0
}

# cl_capture_gh -> one line per host the GitHub CLI is signed in to (hosts.yml has
# the host names at the top level and "user:" under each). The token is never read out.
cl_capture_gh() {
  local f="$HOME/.config/gh/hosts.yml" host user
  [ -f "$f" ] || return 0
  while IFS="$TAB" read -r host user; do
    cl_ok "$CL_RE_HOST" "$host" || continue
    cl_ok "$CL_RE_USER" "$user" || user=""
    printf 'signin\tgh\t%s\t%s\n' "$host" "$user"
  done <<EOF
$(awk '
  /^[^ \t#][^:]*:[ \t]*$/ { if (h != "") print h "\t" u; h = $0; sub(/:[ \t]*$/, "", h); u = ""; next }
  /^    user:[ \t]*[^ \t]/ { u = $0; sub(/^    user:[ \t]*/, "", u); sub(/[ \t]+$/, "", u) }
  END { if (h != "") print h "\t" u }' "$f" 2>/dev/null)
EOF
}

# cl_capture_aws -> one line per AWS SSO login: each [sso-session NAME], and each
# profile that names its own sso_start_url (profiles that point at a session log in
# with it).
cl_capture_aws() {
  local f="$HOME/.aws/config" key url
  [ -f "$f" ] || return 0
  while IFS="$TAB" read -r key url; do
    case "$key" in
      sso-session:*) cl_ok "$CL_RE_AWSNAME" "${key#sso-session:}" || continue ;;
      profile:*)     cl_ok "$CL_RE_AWSNAME" "${key#profile:}" || continue ;;
      *) continue ;;
    esac
    cl_ok "$CL_RE_URL" "$url" || url=""
    printf 'signin\taws\t%s\t%s\n' "$key" "$url"
  done <<EOF
$(awk '
  function flush() {
    if (sec == "") return
    if (sec ~ /^sso-session /) { n = sec; sub(/^sso-session[ \t]+/, "", n); print "sso-session:" n "\t" url }
    else if (url != "" && !hassess) {
      n = sec; sub(/^profile[ \t]+/, "", n)
      print "profile:" n "\t" url
    }
  }
  /^[ \t]*\[/ {
    flush(); sec = $0; sub(/^[ \t]*\[[ \t]*/, "", sec); sub(/[ \t]*\].*$/, "", sec)
    url = ""; hassess = 0; next
  }
  /^[ \t]*sso_start_url[ \t]*=/ { url = $0; sub(/^[^=]*=[ \t]*/, "", url); sub(/[ \t]+$/, "", url) }
  /^[ \t]*sso_session[ \t]*=/ { hassess = 1 }
  END { flush() }' "$f" 2>/dev/null)
EOF
}

# cl_capture_docker -> one line per registry Docker signed in to, when it keeps those
# logins in the Keychain ("credsStore"), so they do not travel with config.json.
cl_capture_docker() {
  local f="$HOME/.docker/config.json" reg
  [ -f "$f" ] || return 0
  while IFS= read -r reg; do
    cl_ok "$CL_RE_REGISTRY" "$reg" || continue
    printf 'signin\tdocker\t%s\n' "$reg"
  done <<EOF
$(awk '
  { s = s $0 "\n" }
  END {
    n = length(s); depth = 0; i = 1; top = ""; store = 0; nr = 0
    while (i <= n) {
      c = substr(s, i, 1)
      if (c == "\"") {
        j = i + 1; str = ""
        while (j <= n) {
          d = substr(s, j, 1)
          if (d == "\\") { str = str substr(s, j, 2); j += 2; continue }
          if (d == "\"") break
          str = str d; j++
        }
        i = j + 1
        k = i; while (k <= n && substr(s, k, 1) ~ /[ \t\r\n]/) k++
        if (substr(s, k, 1) == ":") {
          if (depth == 1) {
            top = str
            if (str == "credsStore") {
              m = k + 1; while (m <= n && substr(s, m, 1) ~ /[ \t\r\n]/) m++
              if (substr(s, m, 2) ~ /^"[^"]/) store = 1
            }
          } else if (depth == 2 && top == "auths") reg[++nr] = str
          i = k + 1
        }
        continue
      }
      if (c == "{" || c == "[") depth++
      else if (c == "}" || c == "]") depth--
      i++
    }
    if (store) for (r = 1; r <= nr; r++) print reg[r]
  }' "$f" 2>/dev/null)
EOF
}

# cl_write_list OUT -> write the finish list; fails only when OUT cannot be written.
cl_write_list() {
  local out="$1" perms="" signins=""
  if perms="$(cl_capture_perms)"; then
    [ -z "$perms" ] || perms="$perms$NL"
  else
    perms="note${TAB}permissions-unread$NL"
  fi
  signins="$(cl_capture_gh; cl_capture_aws; cl_capture_docker)"
  if [ -d "$HOME/Library/Keychains" ]; then
    perms="${perms}note${TAB}keychain-review$NL"
  fi
  if [ "${WHOLE:-0}" = 1 ] && [ "${CAPTURE_BROWSER:-1}" = 1 ]; then
    perms="${perms}note${TAB}browser-review$NL"
  fi
  [ -z "$signins" ] || signins="$signins$NL"
  printf '%s\n%s%s' "$CL_LIST_HEADER" "$perms" "$signins" > "$out"
}
