#!/usr/bin/env bash
#
# repos.sh - git repositories: find them, carry what only this Mac has, rebuild them.
#
# Sourced after common.sh by audit, capture, restore, undo and doctor.
#
# A repository is not copied as a folder. The new Mac clones it again from its remote,
# and only what the remote does not have travels, inside the encrypted bundle:
#   - commits that are on no branch of that remote (a git bundle), and stashes;
#   - every ref of its own (branches, tags, notes, any other but what it knows of its
#     remotes), and where HEAD points;
#   - the staged changes (a patch), and the working files that differ from the last
#     commit or are untracked, byte for byte, plus files git ignores that look like
#     secrets (.env, *.pem, ...);
#   - the repository's own .git/config, and what is in its .git/info and .git/hooks.
# A repository with no remote travels whole. One whose git folder is kept apart (its
# .git is a file) is read from there and rebuilt with that folder inside it. Reading a
# repository never changes it: no lock is taken and the index is not refreshed.
#
# The state of a repository (HEAD, its own refs, stashes, status, the changes to its
# tracked files and the content of its untracked files) is summed up in one digest.
# Capture records it, restore checks the rebuilt repository against it, and undo
# uses it to tell whether you changed the repository after it was restored.
#
# macOS bash 3.2 compatible.

# Names of files that usually hold credentials.
SECRET_NAMES='(^|/)(\.env(\.[A-Za-z0-9_.-]+)?|\.envrc|\.npmrc|\.pypirc|\.netrc|local\.properties|terraform\.tfvars|[A-Za-z0-9_.-]+\.tfvars|[A-Za-z0-9_.-]+\.(pem|p12|pfx|key|jks|keystore)|id_(rsa|dsa|ecdsa|ed25519)|credentials(\.json)?|service-account[A-Za-z0-9_.-]*\.json|secrets?\.(json|ya?ml|toml))$'

# Folders of third-party code inside a repository. Their files are not yours, so they
# are neither reported nor carried as local-only credentials.
DEPENDENCY_DIRS='(^|/)(node_modules|vendor|Pods|bower_components|site-packages|venv|\.venv|\.tox|\.terraform|\.cache|\.gradle)/'

# Where repositories are looked for, unless more folders are given.
default_roots() {
  local d found=0
  for d in "$HOME/code" "$HOME/src" "$HOME/dev" "$HOME/projects" "$HOME/work" "$HOME/Developer" \
           "$HOME/repos" "$HOME/git" "$HOME/GitHub" "$HOME/workspace" "$HOME/Documents/GitHub"; do
    [ -d "$d" ] && { printf '%s\n' "$d"; found=1; }
  done
  [ "$found" = "1" ] || printf '%s\n' "$HOME"
}

# find_repos ERRFILE DEPTH ROOT... -> one repository folder per line, unique. What find
# could not read is appended to ERRFILE: after an error its results are not complete,
# and a repository in a folder it could not enter is simply missing from them.
find_repos() {
  local err="$1" depth="$2" r; shift 2
  for r in "$@"; do
    [ -d "$r" ] || continue
    # -H: a root that is a link (~/code kept on another disk) is searched where it
    # points; links inside it are still not followed.
    find -H "$r" -maxdepth "$depth" \
      \( -name node_modules -o -name Library -o -name .Trash -o -name .cache -o -name .cargo \
         -o -name .rustup -o -name .nvm -o -name .pyenv -o -name .rbenv -o -name .npm -o -name .gem \
         -o -name .oh-my-zsh -o -name Pods -o -name vendor -o -name .terraform -o -name venv -o -name .venv \) -prune \
      -o -name .git \( -type d -o -type f \) -print 2>>"$err" \
      || printf 'find: %s: the search did not finish\n' "$r" >> "$err"
  done | sed 's#/\.git$##' | LC_ALL=C sort -u
}

# rgit DIR ARGS... -> git on DIR, for reading: no optional lock (so no index refresh is
# written), raw path names, no colour.
rgit() {
  local d="$1"; shift
  GIT_OPTIONAL_LOCKS=0 git -C "$d" -c core.quotepath=false -c color.ui=false "$@"
}

# The diff options capture and the digest share: a patch `git apply` takes whatever the
# user's git config says about prefixes, external diff tools or text conversion. Each use
# says how submodules count: what is inside one never travels with this repository, but
# a staged change to the commit it points at is part of this repository's index.
REPO_DIFF_OPTS="--binary --full-index --no-renames --no-ext-diff --no-textconv --no-color --src-prefix=a/ --dst-prefix=b/"
REPO_CR="$(printf '\r')"

# repo_untracked DIR -> its untracked files (not ignored), NUL-separated. A nested
# repository shows up as "name/": it is found and carried on its own, so it is left out.
repo_untracked() {
  local p
  while IFS= read -r -d '' p; do
    case "$p" in */) ;; *) printf '%s\0' "$p" ;; esac
  done < <(rgit "$1" ls-files -z --others --exclude-standard 2>/dev/null)
}

# repo_flagged DIR -> its tracked files git is told to look past (assume-unchanged or
# skip-worktree, often set to keep local edits to a config file out of git), as
# "TAG MODE ID STAGE<tab>PATH", NUL-separated. Local edits to them do not show in git.
repo_flagged() {
  local r
  while IFS= read -r -d '' r; do
    case "$r" in [hsS]\ *) printf '%s\0' "$r" ;; esac
  done < <(rgit "$1" ls-files -v -s -z 2>/dev/null)
}

# repo_ignored_secrets DIR -> its git-ignored files that look like secrets, outside
# third-party code folders, NUL-separated. They are carried, so they are part of its state.
repo_ignored_secrets() {
  local p
  while IFS= read -r -d '' p; do
    case "$p" in */) continue ;; esac
    [[ "$p" =~ $DEPENDENCY_DIRS ]] && continue
    [[ "$p" =~ $SECRET_NAMES ]] || continue
    printf '%s\0' "$p"
  done < <(rgit "$1" ls-files -z --others --ignored --exclude-standard 2>/dev/null)
}

# _repo_own_refs < "SHA<TAB>REF" lines -> those of the repository's own refs: branches,
# tags, notes and any other, but not what it knows of its remotes (refs/remotes,
# refs/prefetch) and not the stash (it travels as stashes).
_repo_own_refs() {
  awk -F'\t' '$2 !~ /^refs\/(remotes|prefetch)\// && $2 != "refs/stash"'
}

# repo_digest DIR -> one line that changes whenever the repository's state does.
repo_digest() {
  local d="$1"
  {
    rgit "$d" symbolic-ref -q HEAD || rgit "$d" rev-parse -q --verify HEAD || echo '(no commit yet)'
    rgit "$d" for-each-ref --format='%(objectname)%09%(refname)' | _repo_own_refs
    rgit "$d" stash list --format='%H %gs'
    rgit "$d" status --porcelain=v2 -z --untracked-files=all --ignore-submodules=all --no-renames \
      | tr '\0' '\n' | grep -v '^? .*/$'
    # shellcheck disable=SC2086  # the options are words on purpose
    # With no commit yet, what the files hold beyond the index (status has the index).
    if rgit "$d" rev-parse -q --verify HEAD >/dev/null; then rgit "$d" diff $REPO_DIFF_OPTS --ignore-submodules=all HEAD
    else rgit "$d" diff $REPO_DIFF_OPTS --ignore-submodules=all; fi
    echo '(submodules)'
    rgit "$d" ls-files -s | grep '^160000 '
    repo_untracked "$d" | _repo_path_sums "$d" modes
    echo '(ignored secrets)'
    repo_ignored_secrets "$d" | _repo_path_sums "$d" modes
    echo '(flagged)'
    repo_flagged "$d" | tr '\0' '\n'
    repo_flagged "$d" | while IFS= read -r -d '' r; do
      r="${r#*$TAB}"; [ -e "$d/$r" ] || [ -L "$d/$r" ] && printf '%s\0' "$r"
    done | _repo_path_sums "$d"
  } 2>/dev/null | _sha256_stdin
}

# _repo_path_sums DIR [modes] < PATHS -> for the NUL-separated paths in DIR: each file's
# name and content id (with "modes", its permissions too: they travel with the files that
# are carried), or for a link where it points (as git records links). Names end in a NUL,
# so no name can pass for two. A file that cannot be read still gets its own line, so one
# such file never hides the ones after it.
_repo_path_sums() {
  local d="$1" f out files=() batch=() one=()
  while IFS= read -r -d '' f; do
    if [ -L "$d/$f" ]; then printf 'link %s\0%s\0' "$f" "$(readlink "$d/$f")"; else files+=("$f"); fi
  done
  [ "${#files[@]}" -gt 0 ] || return 0
  printf 'file %s\0' "${files[@]}"
  if [ "${2:-}" = "modes" ]; then
    for f in "${files[@]}"; do printf '%s\0' "$d/$f"; done | _repo_modes
  fi
  # git reads one name per line, drops a carriage return at its end and unquotes one that
  # starts with a quote, so those names are hashed one at a time.
  for f in "${files[@]}"; do
    case "$f" in \"*|*"$NL"*|*"$REPO_CR") one+=("$f") ;; *) batch+=("$f") ;; esac
  done
  if [ "${#batch[@]}" -gt 0 ]; then
    if out="$(printf '%s\n' "${batch[@]}" | rgit "$d" hash-object --no-filters --stdin-paths 2>/dev/null)"; then
      printf '%s\n' "$out"
    else
      one=("${batch[@]}" ${one[@]+"${one[@]}"})
    fi
  fi
  for f in ${one[@]+"${one[@]}"}; do
    rgit "$d" hash-object --no-filters -- "$f" 2>/dev/null || printf 'unreadable %s\0' "$f"
  done
}

# _repo_modes < PATHS -> the permissions of each NUL-separated path, one per line.
_repo_modes() {
  case "$(uname)" in
    Darwin|*BSD) xargs -0 stat -f '%Lp' ;;
    *)           xargs -0 stat -c '%a' ;;
  esac
}

# url_display URL -> URL without credentials: no user name or password in a URL with a
# scheme (https://TOKEN@host is common), no password in scp-style user:pass@host:path.
# The user name of scp-style git@host:path is kept: it is part of the address.
url_display() {
  printf '%s\n' "$1" | sed -E -e 's#^([A-Za-z][A-Za-z0-9+.-]*://)[^/@]*@#\1#' -e 's#^([^/:@]+):[^/@]*@([^:/]+:)#\1@\2#'
}

# _repo_in_progress GITDIR -> what git is in the middle of in the repository whose git
# folder is GITDIR (and how to finish or stop it), if anything. git keeps that in files a
# new clone does not have, so carrying the rest would turn it into ordinary changes: a
# merge would lose its second parent, a rebase the commits it has yet to apply.
_repo_in_progress() {
  local g="$1"
  if [ -e "$g/rebase-apply/applying" ]; then
    echo "it is in the middle of a git am: finish it (git am --continue) or stop it (git am --abort)"
  elif [ -e "$g/rebase-merge" ] || [ -e "$g/rebase-apply" ]; then
    echo "it is in the middle of a rebase: finish it (git rebase --continue) or stop it (git rebase --abort)"
  elif [ -e "$g/MERGE_HEAD" ]; then
    echo "it is in the middle of a merge: finish it (git commit) or stop it (git merge --abort)"
  elif [ -e "$g/CHERRY_PICK_HEAD" ]; then
    echo "it is in the middle of a cherry-pick: finish it (git cherry-pick --continue) or stop it (git cherry-pick --abort)"
  elif [ -e "$g/REVERT_HEAD" ]; then
    echo "it is in the middle of a revert: finish it (git revert --continue) or stop it (git revert --abort)"
  elif [ -e "$g/sequencer" ]; then
    echo "it is in the middle of a cherry-pick or revert of several commits: finish it (git cherry-pick --continue) or stop it (git cherry-pick --abort)"
  elif [ -e "$g/BISECT_LOG" ]; then
    echo "it is in the middle of a git bisect: end it (git bisect reset)"
  else
    return 1
  fi
}

# _repo_lfs_oids PROBE < OBJECT-IDS -> the Git LFS content id of each object that is an
# LFS pointer: a blob under 1 KB that starts with the LFS spec line.
_repo_lfs_oids() {
  _pgit "$1" cat-file --batch-check='%(objecttype) %(objectname) %(objectsize)' 2>/dev/null \
    | awk '$1 == "blob" && $3 < 1024 { print $2 }' \
    | _pgit "$1" cat-file --batch='OBJ %(objectname) %(objectsize)' 2>/dev/null \
    | LC_ALL=C awk '
        left <= 0 { if ($1 == "OBJ") { left = $3 + 1; first = 1; lfs = 0 } next }
        { left -= length($0) + 1
          if (first) { lfs = ($0 == "version https://git-lfs.github.com/spec/v1"); first = 0 }
          else if (lfs && length($0) == 75 && $0 ~ /^oid sha256:[0-9a-f]+$/) print substr($0, 12) }'
}

# repo_clone_remote DIR -> the remote a new clone should come from: the one the current
# branch tracks, else origin, else the first one. Nothing when there is none.
repo_clone_remote() {
  local d="$1" b r
  if b="$(rgit "$d" symbolic-ref -q --short HEAD)"; then
    r="$(rgit "$d" config --get "branch.$b.remote" 2>/dev/null)"
    if [ -n "$r" ] && [ "$r" != "." ] && rgit "$d" config --get "remote.$r.url" >/dev/null 2>&1; then
      printf '%s\n' "$r"; return 0
    fi
  fi
  if rgit "$d" config --get remote.origin.url >/dev/null 2>&1; then echo origin; return 0; fi
  for r in $(rgit "$d" remote 2>/dev/null); do
    rgit "$d" config --get "remote.$r.url" >/dev/null 2>&1 && { printf '%s\n' "$r"; return 0; }
  done
  return 0
}

# The record of the repositories restore rebuilt on this Mac, in its state folder:
# "folder<TAB>digest captured<TAB>digest once restored", one line per restore. With it a
# repository restored and then changed is left alone without a warning on the next run,
# and one restored here is told apart from one you cloned yourself.
repos_record() { printf '%s/repos-restored.tsv\n' "$(state_dir)"; }

# repo_restored_as DEST CAPTURED -> the digest DEST had when restore rebuilt it here from
# that capture, if it did.
repo_restored_as() {
  [ -f "$(repos_record)" ] || return 1
  awk -F'\t' -v d="$1" -v w="$2" '$1 == d && $2 == w { r = $3 } END { if (r == "") exit 1; print r }' "$(repos_record)"
}

# repo_rel_ok REL -> 0 when REL is a plain path inside the home folder.
repo_rel_ok() {
  case "$1" in ""|/*|*"$NL"*) return 1 ;; esac
  case "/$1/" in */../*|*/./*|*//*) return 1 ;; esac
  return 0
}

# Results for the caller (the functions below run in the caller's shell, so they can
# register temporary folders for cleanup): REPO_MSG says what happened in one line,
# REPO_NOTES holds extra lines (one per line), REPO_DIGEST the digest, REPO_SUMMARY the
# counts as "commits<TAB>stashes<TAB>files", REPO_FROM where it is cloned from.
REPO_MSG=""; REPO_NOTES=""; REPO_DIGEST=""; REPO_SUMMARY=""; REPO_FROM=""; REPO_ONLY=0

_repo_note() { REPO_NOTES="$REPO_NOTES$1$NL"; }

# _git_err FILE -> the line of git's error output that says what went wrong (git ends
# many errors with advice, so the last line is often not it), without credentials.
_git_err() {
  local l
  l="$(grep -m 1 -E '^(fatal|error): ' "$1" 2>/dev/null)" || l="$(grep -m 1 -v '^[[:space:]]*$' "$1" 2>/dev/null)"
  l="${l#fatal: }"; l="${l#error: }"
  # A URL in it loses any user name or password, as in url_display.
  printf '%s' "$l" | sed -E 's#([A-Za-z][A-Za-z0-9+.-]*://)[^/@[:space:]'"'"']*@#\1#g'
}

# _pgit PROBE ARGS... -> git on the scratch repository that capture bundles from.
_pgit() {
  local p="$1"; shift
  GIT_OPTIONAL_LOCKS=0 git --git-dir="$p" -c gc.auto=0 -c maintenance.auto=false -c core.hooksPath=/dev/null "$@"
}

# _repo_probe_init DIR GITDIR FORMAT PROBE -> PROBE: a new bare repository that reads
# DIR's objects (through alternates) and has DIR's own refs, stash and HEAD. GITDIR is
# DIR's git folder. Nothing is written to DIR.
_repo_probe_init() {
  local d="$1" g="$2" fmt="$3" p="$4" objs h
  objs="$(cd "$g/objects" 2>/dev/null && pwd -P)" || { echo "its .git/objects folder cannot be read" >&2; return 1; }
  git init -q --bare --object-format="${fmt:-sha1}" "$p" || return 1
  printf '%s\n' "$objs" > "$p/objects/info/alternates" || return 1
  if [ -f "$g/shallow" ]; then cp "$g/shallow" "$p/shallow" || return 1; fi
  { rgit "$d" for-each-ref --format='%(objectname)%09%(refname)' | _repo_own_refs
    rgit "$d" for-each-ref --format='%(objectname)%09%(refname)' refs/stash
  } | awk -F'\t' '{ print "create " $2 " " $1 }' | _pgit "$p" update-ref --stdin || return 1
  if h="$(rgit "$d" symbolic-ref -q HEAD)"; then _pgit "$p" symbolic-ref HEAD "$h"
  elif h="$(rgit "$d" rev-parse -q --verify HEAD)"; then _pgit "$p" update-ref --no-deref HEAD "$h"
  fi
}

# _repo_probe_fetch DIR PROBE URL -> the remote's branches and tags as they are now, in
# PROBE (refs/remote/heads/*, refs/remote/tags/*). Only objects DIR lacks are
# downloaded. Nothing waits for a password: a remote that wants one, or cannot be
# reached, fails, and then the whole history is carried instead.
_repo_probe_fetch() {
  local d="$1" p="$2" url="$3" cmd
  cmd="$(rgit "$d" config --get core.sshCommand 2>/dev/null)"
  (
    cd "$d" || exit 1
    if [ -z "${GIT_SSH_COMMAND:-}" ] && [ -z "${GIT_SSH:-}" ]; then
      if [ -n "$cmd" ]; then export GIT_SSH_COMMAND="$cmd"
      else export GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=20"; fi
    fi
    GIT_TERMINAL_PROMPT=0 GIT_LFS_SKIP_SMUDGE=1 _pgit "$p" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 \
      fetch -q --no-tags --no-recurse-submodules "$url" '+refs/heads/*:refs/remote/heads/*' '+refs/tags/*:refs/remote/tags/*'
  )
}

# _repo_tar_git_dir GITDIR NAME OUT SCRATCH -> OUT/NAME.tar: the files and links in
# GITDIR/NAME at any depth (a hook's helpers, say), but not git's *.sample hooks.
_repo_tar_git_dir() {
  local g="$1" n="$2" out="$3" scratch="$4"
  [ -d "$g/$n" ] || return 0
  ( cd "$g/$n" && find . \( -type f -o -type l \) ! -name '*.sample' -print0 ) > "$scratch/gitdir" || return 1
  [ -s "$scratch/gitdir" ] || return 0
  COPYFILE_DISABLE=1 tar -c -f "$out/$n.tar" -C "$g/$n" --no-recursion --null -T "$scratch/gitdir"
}

# repo_capture DIR OUT SCRATCH -> write into OUT what DIR has that its remote does not.
# 0 done | 1 failed | 2 left out on purpose (a linked worktree, a submodule, or a bare
# repository its .git file points at). DIR is only read. SCRATCH is an empty private
# folder for temporary files.
# With CAPTURE_REPOS_FULL=1 the whole history travels, not only what the remote lacks.
repo_capture() {
  local d="$1" out="$2" scratch="$3" fmt h remote url nc p f nf=0 ng=0 ni=0 nl=0 nr ns nt=0 reach=0 probe why=""
  local pos=() cnt=() neg=() s gd="$1/.git" c
  REPO_MSG=""; REPO_NOTES=""; REPO_DIGEST=""; REPO_SUMMARY=""; REPO_FROM=""; REPO_ONLY=0
  if [ -f "$d/.git" ]; then
    # A .git file points at a git folder kept elsewhere. That folder belongs to another
    # repository when this is a linked worktree or a submodule; otherwise it is this
    # repository's own (git init --separate-git-dir), and it is read from there.
    gd="$(rgit "$d" rev-parse --absolute-git-dir 2>/dev/null)" && [ -n "$gd" ] && gd="$(cd "$gd" && pwd -P)" \
      && c="$(rgit "$d" rev-parse --git-common-dir 2>/dev/null)" && [ -n "$c" ] && c="$(cd "$d" && cd "$c" && pwd -P)" \
      || { REPO_MSG="git cannot read it as a repository (its .git file points at a git folder git cannot open)"; return 1; }
    if [ "$c" != "$gd" ]; then
      if [ "$(git --git-dir="$c" config --bool core.bare 2>/dev/null)" = "true" ]; then
        REPO_MSG="it is a linked worktree of a bare repository ($(tilde "$c")), which is not carried: push its branch, or copy it by hand"
      else
        REPO_MSG="it is a linked worktree of $(tilde "${c%/.git}"): its branches move with that repository, its uncommitted changes do not"
      fi
      return 2
    fi
    if [ -n "$(rgit "$d" rev-parse --show-superproject-working-tree 2>/dev/null)" ]; then
      REPO_MSG="it is a submodule: 'git submodule update --init' in the repository it belongs to brings it back from its own remote; its unpushed commits and uncommitted changes do not travel"
      return 2
    fi
    if [ "$(rgit "$d" rev-parse --is-bare-repository 2>/dev/null)" = "true" ]; then
      REPO_MSG="its .git file points at a bare repository ($(tilde "$gd")), which is not carried: push its branches, or copy it by hand"
      return 2
    fi
    _repo_note "its git folder is kept apart, at $(tilde "$gd"): on the new Mac it is put inside the repository, as .git"
  fi
  if [ "$(rgit "$d" rev-parse --is-bare-repository 2>/dev/null)" != "false" ]; then
    REPO_MSG="git cannot read it as a repository"
    return 1
  fi
  if REPO_MSG="$(_repo_in_progress "$gd")"; then return 1; fi
  REPO_MSG=""
  mkdir -p "$out" || { REPO_MSG="could not create a folder for it in the staging area"; return 1; }

  fmt="$(rgit "$d" rev-parse --show-object-format 2>/dev/null)" || fmt=sha1
  printf '%s\n' "${fmt:-sha1}" > "$out/format"
  if h="$(rgit "$d" symbolic-ref -q HEAD)"; then
    printf 'ref %s\n' "$h" > "$out/head"
  elif h="$(rgit "$d" rev-parse -q --verify HEAD)"; then
    printf 'sha %s\n' "$h" > "$out/head"
  else
    REPO_MSG="git cannot tell where its HEAD points"; return 1
  fi
  rgit "$d" for-each-ref --format='%(objectname)%09%(refname)' > "$scratch/refs" 2>"$scratch/err" \
    || { REPO_MSG="could not list its branches and tags: $(tail -n 1 "$scratch/err")"; return 1; }
  _repo_own_refs < "$scratch/refs" > "$out/refs.tsv"
  # Its refs other than branches and tags (notes, say) always travel.
  nr="$(awk -F'\t' '$2 !~ /^refs\/(heads|tags)\//' "$out/refs.tsv" | grep -c .)"
  rgit "$d" stash list --format='%H%x09%gs' > "$out/stash.tsv" 2>"$scratch/err" \
    || { REPO_MSG="could not list its stashes: $(tail -n 1 "$scratch/err")"; return 1; }
  ns="$(grep -c . "$out/stash.tsv")"

  remote="$(repo_clone_remote "$d")"
  if [ -n "$remote" ]; then
    url="$(rgit "$d" remote get-url "$remote" 2>/dev/null)" || url="$(rgit "$d" config --get "remote.$remote.url")"
    printf '%s\t%s\n' "$remote" "$url" > "$out/remote"
    REPO_FROM="$(url_display "$url")"
  fi

  # What is carried is decided by what the remote has now, not by this Mac's
  # remote-tracking branches: those can be out of date (a branch squash-merged and then
  # deleted on the remote still looks pushed here). The remote's branches and tags are
  # fetched into a scratch repository that reads this one's objects, so only what is new
  # there is downloaded, and this repository is not changed.
  probe="$scratch/probe.git"
  _repo_probe_init "$d" "$gd" "$fmt" "$probe" 2>"$scratch/err" \
    || { REPO_MSG="could not prepare its commits for the bundle: $(tail -n 1 "$scratch/err")"; return 1; }
  if [ -n "$remote" ] && [ "${CAPTURE_REPOS_FULL:-0}" != "1" ]; then
    if _repo_probe_fetch "$d" "$probe" "$url" 2>"$scratch/err"; then reach=1
    else why="$(_git_err "$scratch/err")"; fi
  fi

  # Every commit one of its own refs, HEAD or a stash needs, and every tag object, minus
  # what the remote has. refs/stash names the newest stash, so a bundle that holds only
  # stashes still has a ref; the older stashes are plain commits, carried as well.
  pos=('--exclude=refs/remote/*' --exclude=refs/stash --all)
  cnt=(--branches --tags)
  rgit "$d" rev-parse -q --verify HEAD >/dev/null && cnt+=(HEAD)
  if rgit "$d" rev-parse -q --verify refs/stash >/dev/null; then
    pos+=(refs/stash)
    while IFS="$TAB" read -r s _; do [ -n "$s" ] && pos+=("$s"); done < "$out/stash.tsv"
  fi
  [ "$reach" = "1" ] && neg=(--not '--glob=refs/remote/*')
  if ! LC_ALL=C _pgit "$probe" bundle create "$out/objects.bundle" "${pos[@]}" ${neg[@]+"${neg[@]}"} >/dev/null 2>"$scratch/err"; then
    rm -f "$out/objects.bundle"
    grep -q 'empty bundle' "$scratch/err" || { REPO_MSG="git could not bundle its commits: $(tail -n 1 "$scratch/err")"; return 1; }
  fi
  # Only a bundle with nothing subtracted can rebuild the repository without its remote,
  # and a shallow one needs to know where its history was cut off.
  [ "$reach" = "1" ] || : > "$out/whole"
  if [ -f "$gd/shallow" ]; then
    cp -p "$gd/shallow" "$out/shallow" 2>"$scratch/err" || { REPO_MSG="could not copy .git/shallow: $(tail -n 1 "$scratch/err")"; return 1; }
  fi

  # What you are told: your commits that are on no branch or tag of the remote (all of
  # them when there is no remote) and your tags it does not have. The commits git makes
  # for a stash are not counted. Without an answer from the remote, this Mac's
  # remote-tracking branches are the best guess.
  if [ "$reach" = "1" ] || [ -z "$remote" ]; then
    nc="$(_pgit "$probe" rev-list --count "${cnt[@]}" ${neg[@]+"${neg[@]}"} 2>"$scratch/err")" \
      || { REPO_MSG="could not work out which commits are on no remote: $(tail -n 1 "$scratch/err")"; return 1; }
  else
    nc="$(rgit "$d" rev-list --count "${cnt[@]}" --not "--remotes=$remote" 2>/dev/null)" || nc=0
  fi
  if [ "$reach" = "1" ]; then
    _pgit "$probe" for-each-ref --format='%(refname:lstrip=3)%09%(objectname)' refs/remote/tags > "$scratch/rtags"
    nt="$(_pgit "$probe" for-each-ref --format='%(refname:lstrip=2)%09%(objectname)' refs/tags \
      | awk -F'\t' -v rt="$scratch/rtags" 'BEGIN { while ((getline l < rt) > 0) { split(l, a, "\t"); have[a[1]] = a[2] } }
          have[$1] != $2 { n++ } END { print n + 0 }')"
  fi

  cp -p "$gd/config" "$out/config" 2>"$scratch/err" || { REPO_MSG="could not copy .git/config: $(tail -n 1 "$scratch/err")"; return 1; }
  for p in info hooks; do
    _repo_tar_git_dir "$gd" "$p" "$out" "$scratch" 2>"$scratch/err" \
      || { REPO_MSG="could not copy its .git/$p: $(tail -n 1 "$scratch/err")"; return 1; }
  done

  # shellcheck disable=SC2086  # the options are words on purpose
  rgit "$d" diff --cached $REPO_DIFF_OPTS --ignore-submodules=dirty > "$out/staged.patch" 2>"$scratch/err" \
    || { REPO_MSG="could not read its staged changes: $(tail -n 1 "$scratch/err")"; return 1; }
  [ -s "$out/staged.patch" ] || rm -f "$out/staged.patch"

  # The working files: what differs from the last commit (staged or not), untracked
  # files, and ignored files that look like secrets. They are taken as they are on
  # disk; a deleted one is listed instead.
  : > "$scratch/paths"
  if rgit "$d" rev-parse -q --verify HEAD >/dev/null; then
    rgit "$d" diff --name-only -z --no-renames --ignore-submodules=all HEAD >> "$scratch/paths" 2>"$scratch/err" \
      || { REPO_MSG="could not list its changed files: $(tail -n 1 "$scratch/err")"; return 1; }
  else
    rgit "$d" ls-files -z >> "$scratch/paths" 2>/dev/null
  fi
  repo_untracked "$d" >> "$scratch/paths"
  # Files git is told to look past: their flags travel, and their content when it is not
  # what git has for them.
  while IFS= read -r -d '' p; do
    printf '%s\0' "$p" >> "$out/flagged.z"
    f="${p#*$TAB}"; p="${p%%$TAB*}"; p="${p#* * }"; p="${p%% *}"
    [ -f "$d/$f" ] && [ ! -L "$d/$f" ] || continue
    [ "$(rgit "$d" hash-object -- "$f" 2>/dev/null)" = "$p" ] || printf '%s\0' "$f" >> "$scratch/paths"
  done < <(repo_flagged "$d")
  : > "$scratch/keep"; : > "$out/gone.z"
  while IFS= read -r -d '' p; do
    [ -n "$p" ] || continue
    # A file replaced by a folder is gone; what is in the folder is untracked and listed.
    if [ -L "$d/$p" ] || { [ -e "$d/$p" ] && [ ! -d "$d/$p" ]; }; then printf '%s\0' "$p" >> "$scratch/keep"; nf=$((nf + 1))
    else printf '%s\0' "$p" >> "$out/gone.z"; ng=$((ng + 1)); fi
  done < "$scratch/paths"
  while IFS= read -r -d '' p; do
    printf '%s\0' "$p" >> "$scratch/keep"; ni=$((ni + 1))
  done < <(repo_ignored_secrets "$d")
  [ -s "$out/gone.z" ] || rm -f "$out/gone.z"
  if [ -s "$scratch/keep" ]; then
    if ! COPYFILE_DISABLE=1 tar -c -f "$out/files.tar" -C "$d" --no-recursion --null -T "$scratch/keep" 2>"$scratch/err"; then
      REPO_MSG="could not copy its working files (did one change during the capture?): $(tail -n 1 "$scratch/err")"; return 1
    fi
  fi

  # Git LFS keeps file contents in .git/lfs/objects; commits hold only small pointers to
  # them, and the remote's LFS store has only what was pushed. So the contents that the
  # carried commits and stashes, and the staged files, point at travel too.
  if [ -d "$gd/lfs/objects" ]; then
    { _pgit "$probe" rev-list --objects --filter=blob:limit=1024 "${pos[@]}" ${neg[@]+"${neg[@]}"} 2>/dev/null | cut -d' ' -f1
      rgit "$d" diff --cached --raw --no-abbrev --no-renames --ignore-submodules=all 2>/dev/null | awk '{ print $4 }'
    } | _repo_lfs_oids "$probe" | LC_ALL=C sort -u | while IFS= read -r p; do
      f="${p:0:2}/${p:2:2}/$p"
      [ -f "$gd/lfs/objects/$f" ] && [ ! -L "$gd/lfs/objects/$f" ] && printf '%s\0' "$f"
    done > "$scratch/lfs"
    if [ -s "$scratch/lfs" ]; then
      nl="$(tr -cd '\0' < "$scratch/lfs" | wc -c | tr -d ' ')"
      COPYFILE_DISABLE=1 tar -c -f "$out/lfs.tar" -C "$gd/lfs/objects" --no-recursion --null -T "$scratch/lfs" 2>"$scratch/err" \
        || { REPO_MSG="could not copy its Git LFS files: $(tail -n 1 "$scratch/err")"; return 1; }
    fi
  fi

  rgit "$d" status --porcelain=v2 -z --untracked-files=all --ignore-submodules=all --no-renames > "$out/status.z" 2>/dev/null
  REPO_DIGEST="$(repo_digest "$d")"
  printf '%s\n' "$REPO_DIGEST" > "$out/digest"
  # shellcheck disable=SC2034  # read by capture
  REPO_SUMMARY="$nc$TAB$ns$TAB$((nf + ng + ni))"

  # shellcheck disable=SC2034  # REPO_ONLY is read by capture
  if [ -z "$remote" ]; then
    REPO_MSG="it has no remote, so its whole history is carried"; REPO_ONLY=1
  elif [ "$reach" != "1" ] && [ "${CAPTURE_REPOS_FULL:-0}" != "1" ]; then
    REPO_MSG="its remote could not be asked what it has (${why:-no answer}), so its whole history is carried, with $ns stash(es) and $((nf + ng)) changed or untracked file(s)"
    [ "$ni" -gt 0 ] && REPO_MSG="$REPO_MSG, $ni git-ignored secret file(s)"
    REPO_ONLY=1
  elif [ "$nc" -eq 0 ] && [ "$ns" -eq 0 ] && [ "$nt" -eq 0 ] && [ "$((nf + ng + ni + nl + nr))" -eq 0 ]; then
    REPO_MSG="nothing exists only here: it is cloned again from $REPO_FROM"
  else
    REPO_ONLY=1
    REPO_MSG="cloned again from $REPO_FROM; carries $nc commit(s) on no remote, $ns stash(es), $((nf + ng)) changed or untracked file(s)"
    [ "$nt" -gt 0 ] && REPO_MSG="$REPO_MSG, $nt tag(s) the remote does not have"
    [ "$nr" -gt 0 ] && REPO_MSG="$REPO_MSG, $nr other ref(s) of its own (notes, say)"
    [ "$ni" -gt 0 ] && REPO_MSG="$REPO_MSG, $ni git-ignored secret file(s)"
  fi
  [ -n "$remote" ] && [ "${CAPTURE_REPOS_FULL:-0}" = "1" ] && REPO_MSG="$REPO_MSG (its whole history is carried: CAPTURE_REPOS_FULL=1)"
  [ "$nl" -gt 0 ] && REPO_MSG="$REPO_MSG; with the contents of $nl Git LFS file(s) it points at"
  [ -f "$d/.gitmodules" ] && _repo_note "it has submodules: after the restore, run 'git submodule update --init --recursive' in it (their own unpushed work is not carried)"
  [ "$(rgit "$d" worktree list --porcelain 2>/dev/null | grep -c '^worktree ')" -gt 1 ] \
    && _repo_note "it has linked worktrees: their branches are carried, their uncommitted changes are not"
  grep -qs 'filter=lfs' "$d/.gitattributes" && _repo_note "it uses Git LFS: after the restore, install git-lfs and run 'git lfs pull' in it"
  return 0
}

# repo_restore ITEM DEST SCRATCH -> rebuild the repository captured in ITEM at DEST.
# It is built in a new folder beside DEST and moved there only when it is complete, so
# a failure leaves nothing behind. When DEST is a folder that is not a repository (an
# earlier phase put back a .env inside it), the repository is built around what is
# there, as long as each file there is identical to the rebuilt one or not in it.
# 0 restored and identical | 3 restored, but not identical (REPO_MSG says how) |
# 4 already restored | 5 something else is at DEST, left alone | 1 failed
restore_git() { GIT_TERMINAL_PROMPT=0 GIT_LFS_SKIP_SMUDGE=1 git -C "$@"; }

repo_restore() {
  local item="$1" dest="$2" scratch="$3" tmp merge=0 rc want what
  REPO_MSG=""; REPO_NOTES=""; REPO_DIGEST=""
  if [ -L "$dest" ] || { [ -e "$dest" ] && [ ! -d "$dest" ]; }; then
    REPO_MSG="a file or link is in its place, so it was left alone. Move that aside, then run: migrate restore --only repos"
    return 5
  fi
  if [ -e "$dest/.git" ] || [ -L "$dest/.git" ]; then
    if [ "$(repo_digest "$dest")" = "$(cat "$item/digest" 2>/dev/null)" ]; then
      # The digest leaves out hooks, .git/info, .git/config and Git LFS contents, so a
      # copy cloned by hand can match it without them.
      if what="$(_repo_meta_lacks "$item" "$dest" "$scratch")"; then
        REPO_MSG="a copy of it is already there with the old Mac's work, but not with the old Mac's $what, so it was left alone. To get those too, move that folder aside and run: migrate restore --only repos"
        return 5
      fi
      REPO_MSG="already restored: it matches the old Mac"; return 4
    fi
    REPO_MSG="a copy of it is already there and differs from the old Mac's (cloned by hand, or restored earlier and changed since), so it was left alone. To get the old Mac's version, move that folder aside and run: migrate restore --only repos"
    return 5
  fi
  if [ -d "$dest" ]; then
    if [ -z "$(ls -A "$dest" 2>/dev/null)" ]; then
      rmdir "$dest" 2>/dev/null || { REPO_MSG="an empty folder is in its place and could not be removed"; return 1; }
    else
      merge=1
    fi
  fi
  mkdir -p "$(dirname "$dest")" 2>"$scratch/err" || { REPO_MSG="could not create its parent folder: $(tail -n 1 "$scratch/err")"; return 1; }
  tmp="$(mktemp -d "$(dirname "$dest")/.$(basename "$dest").migrate.XXXXXX" 2>"$scratch/err")" \
    || { REPO_MSG="could not create a folder beside it to build it in: $(tail -n 1 "$scratch/err")"; return 1; }
  cleanup_dir "$tmp"
  _repo_build "$item" "$tmp" "$scratch"; rc=$?
  if [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ]; then
    if [ "$merge" = "1" ]; then _repo_merge_into "$dest" "$tmp" "$scratch" || rc=$?
    elif ! mv "$tmp" "$dest" 2>"$scratch/err"; then
      REPO_MSG="it was rebuilt but could not be moved into place: $(tail -n 1 "$scratch/err")"; rc=1
    fi
  fi
  [ -e "$tmp" ] && rm -rf "$tmp" 2>/dev/null
  [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ] || return "$rc"
  REPO_DIGEST="$(repo_digest "$dest")"
  # Files its folder already held were kept in it, so it is checked again as it is now.
  want="$(cat "$item/digest" 2>/dev/null)"
  if [ "$rc" -eq 0 ] && [ -n "$want" ] && [ "$REPO_DIGEST" != "$want" ]; then
    rc=3
    REPO_MSG="restored, but it does not match the old Mac exactly"
    _repo_diff_notes "$item" "$dest" "$scratch"
  fi
  [ "$rc" -eq 0 ] && REPO_MSG="restored; it matches the old Mac"
  return "$rc"
}

# _repo_meta_lacks ITEM DEST SCRATCH -> which of the repository's own git files carried
# in ITEM (hooks, .git/info, .git/config, Git LFS contents) DEST does not have as the old
# Mac did; 1 (and nothing) when it has them all. Hooks and .git/info files are compared
# by content, executable bit and link target; DEST may have more. Settings are compared
# as git reads them, except core.worktree (restore drops it). A Git LFS content is
# named by its sha256, which it must have.
_repo_meta_lacks() {
  local item="$1" dest="$2" scratch="$3" n l f a b what=""
  for n in hooks info; do
    [ -f "$item/$n.tar" ] || continue
    l=hooks; [ "$n" = info ] && l=".git/info files"
    rm -rf "$scratch/meta" && mkdir -p "$scratch/meta" && tar -x -p -f "$item/$n.tar" -C "$scratch/meta" 2>/dev/null \
      || { what="$what, $l"; continue; }
    while IFS= read -r -d '' f; do
      a="$scratch/meta/$f"; b="$dest/.git/$n/$f"
      if [ -L "$a" ]; then
        [ -L "$b" ] && [ "$(readlink "$a")" = "$(readlink "$b")" ] && continue
      elif [ -f "$b" ] && [ ! -L "$b" ] && cmp -s "$a" "$b" \
           && [ "$([ -x "$a" ] && echo x)" = "$([ -x "$b" ] && echo x)" ]; then
        continue
      fi
      what="$what, $l"; break
    done < <(cd "$scratch/meta" && find . \( -type f -o -type l \) -print0)
  done
  if [ -f "$item/config" ]; then
    git config -f "$item/config" -l 2>/dev/null | grep -v '^core\.worktree=' | LC_ALL=C sort > "$scratch/cfg.then"
    git config -f "$dest/.git/config" -l 2>/dev/null | grep -v '^core\.worktree=' | LC_ALL=C sort > "$scratch/cfg.now"
    cmp -s "$scratch/cfg.then" "$scratch/cfg.now" || what="$what, .git/config settings"
  fi
  if [ -f "$item/lfs.tar" ]; then
    if tar -t -f "$item/lfs.tar" > "$scratch/lfs.list" 2>/dev/null; then
      while IFS= read -r f; do
        f="${f#./}"; b="$dest/.git/lfs/objects/$f"
        [ -n "$f" ] || continue
        [ -f "$b" ] && [ ! -L "$b" ] && [ "$(sha256_of "$b")" = "${f##*/}" ] && continue
        what="$what, Git LFS file contents"; break
      done < "$scratch/lfs.list"
    else
      what="$what, Git LFS file contents"
    fi
  fi
  rm -rf "$scratch/meta" "$scratch/cfg.then" "$scratch/cfg.now" "$scratch/lfs.list"
  [ -n "$what" ] || return 1
  what="${what#, }"
  case "$what" in *", "*) what="${what%, *} and ${what##*, }" ;; esac
  printf '%s\n' "$what"
}

# _repo_merge_into DEST BUILT SCRATCH -> DEST becomes the repository built in BUILT,
# keeping what DEST already had. Refused (5, nothing changed) when something there
# differs from, or is in the way of, what the repository has at that path. When a move
# fails part way, what was moved is put back first (1, nothing changed).
_repo_merge_into() {
  local dest="$1" built="$2" scratch="$3" f p n=0 prev orig
  if ! ( cd "$dest" && find . \( ! -type d -o -empty \) -print0 ) > "$scratch/have" 2>"$scratch/err"; then
    REPO_MSG="its folder could not be read in full ($(tail -n 1 "$scratch/err")), so it was left alone. Move it aside, then run: migrate restore --only repos"
    return 5
  fi
  while IFS= read -r -d '' f; do
    f="${f#./}"
    # Each folder on the way to it must be a real folder in the repository as well.
    p="$f"
    while [ "${p%/*}" != "$p" ]; do
      p="${p%/*}"
      if [ -L "$built/$p" ] || { [ -e "$built/$p" ] && [ ! -d "$built/$p" ]; }; then
        REPO_MSG="its folder already holds $f, where the old Mac's repository has the file $p, so it was left alone. Move the folder aside, then run: migrate restore --only repos"
        return 5
      fi
    done
    [ -e "$built/$f" ] || [ -L "$built/$f" ] || continue
    if [ -d "$dest/$f" ] && [ ! -L "$dest/$f" ]; then
      [ -d "$built/$f" ] && [ ! -L "$built/$f" ] && continue
    elif [ -L "$dest/$f" ] || [ -L "$built/$f" ]; then
      [ -L "$dest/$f" ] && [ -L "$built/$f" ] && [ "$(readlink "$dest/$f")" = "$(readlink "$built/$f")" ] && continue
    elif [ -f "$dest/$f" ] && [ -f "$built/$f" ] && cmp -s "$dest/$f" "$built/$f"; then
      continue
    fi
    REPO_MSG="its folder already holds $f, which differs from the old Mac's, so it was left alone. Move the folder aside, then run: migrate restore --only repos"
    return 5
  done < "$scratch/have"
  : > "$scratch/merged"
  while IFS= read -r -d '' f; do
    f="${f#./}"
    { [ -d "$dest/$f" ] && [ ! -L "$dest/$f" ]; } || n=$((n + 1))
    [ -e "$built/$f" ] || [ -L "$built/$f" ] && continue
    if mkdir -p "$(dirname "$built/$f")" 2>"$scratch/err" && mv "$dest/$f" "$built/$f" 2>"$scratch/err"; then
      printf '%s\0' "$f" >> "$scratch/merged"
    else
      REPO_MSG="could not move $f into the rebuilt repository ($(tail -n 1 "$scratch/err")), so its folder was left as it was"
      _repo_unmerge "$dest" "$built" "$scratch/merged"; return 1
    fi
  done < "$scratch/have"
  prev="$built.prev"
  if ! mv "$dest" "$prev" 2>"$scratch/err"; then
    REPO_MSG="it was rebuilt but could not be moved into place ($(tail -n 1 "$scratch/err")), so its folder was left as it was"
    _repo_unmerge "$dest" "$built" "$scratch/merged"; return 1
  fi
  if ! mv "$built" "$dest" 2>"$scratch/err"; then
    REPO_MSG="it was rebuilt but could not be moved into place ($(tail -n 1 "$scratch/err")), so its folder was left as it was"
    orig="$dest"
    if [ -e "$dest" ] || [ -L "$dest" ] || ! mv "$prev" "$dest" 2>/dev/null; then
      orig="$prev"; REPO_MSG="it was rebuilt but could not be moved into place; what its folder held is now in $prev"
    fi
    _repo_unmerge "$orig" "$built" "$scratch/merged"; return 1
  fi
  rm -rf "$prev"
  _repo_note "the $n file(s) already in its folder were kept in it"
  return 0
}

# _repo_unmerge ORIG BUILT LIST -> each path in LIST moved back from BUILT to ORIG.
_repo_unmerge() {
  local f
  while IFS= read -r -d '' f; do
    mkdir -p "$(dirname "$1/$f")" && mv "$2/$f" "$1/$f"
  done < "$3"
}

# _repo_no_history ITEM -> 0 when the repository captured in ITEM had no commit, ref or
# stash: nothing of it is on its remote.
_repo_no_history() {
  [ ! -s "$1/refs.tsv" ] && [ ! -s "$1/stash.tsv" ] && [ ! -f "$1/objects.bundle" ] && grep -q '^ref ' "$1/head"
}

# _repo_build ITEM TMP SCRATCH -> the repository captured in ITEM, built in the empty
# folder TMP. 0 identical to the old Mac | 3 not identical | 1 failed.
_repo_build() {
  local item="$1" tmp="$2" scratch="$3" want got head name url fmt line sha ref
  local i msgs=() shas=() missing="" rc=0 offline="" ssh cl=()
  want="$(cat "$item/digest" 2>/dev/null)"
  fmt="$(cat "$item/format" 2>/dev/null)"
  if [ -f "$item/remote" ]; then
    IFS="$TAB" read -r name url < "$item/remote"
    # The ssh command it sets for itself (a key of its own, say), as capture used.
    ssh="$(git config -f "$item/config" --get core.sshCommand 2>/dev/null)"
    [ -n "$ssh" ] && cl=(-c "core.sshCommand=$ssh")
    # Cloned from inside the folder it is built in, beside its place, so that a remote
    # given as a relative path is found where it was from the old Mac's copy.
    if ! ( cd "$tmp" && GIT_TERMINAL_PROMPT=0 GIT_LFS_SKIP_SMUDGE=1 git ${cl[@]+"${cl[@]}"} clone -q --no-checkout --origin "$name" -- "$url" . ) 2>"$scratch/err"; then
      line="$(_git_err "$scratch/err")"
      offline="could not clone it from $(url_display "$url"): $line. Sign in (for GitHub: gh auth login, or check ssh -T git@github.com), then run: migrate restore --only repos"
      # When its whole history was carried, the repository can be rebuilt without the
      # remote. Otherwise the carried part needs the remote's commits.
      rm -rf "$tmp/.git"
      if [ -f "$item/whole" ] && [ -f "$item/objects.bundle" ] && git init -q --object-format="${fmt:-sha1}" "$tmp" 2>/dev/null \
         && { [ ! -f "$item/shallow" ] || cp "$item/shallow" "$tmp/.git/shallow"; } \
         && restore_git "$tmp" bundle verify "$item/objects.bundle" >/dev/null 2>&1; then
        _repo_note "it could not be cloned from $(url_display "$url") ($line), so it was rebuilt from the history carried for it. Run 'git fetch' in it once that remote can be reached."
      elif _repo_no_history "$item" && git init -q --object-format="${fmt:-sha1}" "$tmp" 2>/dev/null; then
        # With no commit, ref or stash, there is no history to get from the remote.
        _repo_note "it could not be cloned from $(url_display "$url") ($line); it has no commit yet, so it was created without its remote. Run 'git fetch' in it once that remote can be reached."
      else
        REPO_MSG="$offline"
        return 1
      fi
    fi
  else
    git init -q --object-format="${fmt:-sha1}" "$tmp" 2>"$scratch/err" \
      || { REPO_MSG="could not create it: $(tail -n 1 "$scratch/err")"; return 1; }
    if [ -f "$item/shallow" ]; then
      cp "$item/shallow" "$tmp/.git/shallow" 2>"$scratch/err" || { REPO_MSG="could not put back .git/shallow: $(tail -n 1 "$scratch/err")"; return 1; }
    fi
  fi

  if [ -f "$item/objects.bundle" ]; then
    if ! LC_ALL=C restore_git "$tmp" bundle verify "$item/objects.bundle" >/dev/null 2>"$scratch/err"; then
      if grep -q 'prerequisite' "$scratch/err"; then
        REPO_MSG="its remote no longer has commits that the work carried for it builds on (its history was rewritten there). On the old Mac, run capture again with CAPTURE_REPOS_FULL=1 to carry the full history."
      else
        REPO_MSG="the commits carried for it could not be read: $(tail -n 1 "$scratch/err")"
      fi
      return 1
    fi
    restore_git "$tmp" bundle unbundle "$item/objects.bundle" >/dev/null 2>"$scratch/err" \
      || { REPO_MSG="the commits carried for it could not be added: $(tail -n 1 "$scratch/err")"; return 1; }
  fi

  cp "$item/config" "$tmp/.git/config" 2>"$scratch/err" || { REPO_MSG="could not put back its .git/config"; return 1; }
  restore_git "$tmp" config --unset core.worktree 2>/dev/null
  for line in info hooks; do
    [ -f "$item/$line.tar" ] || continue
    { mkdir -p "$tmp/.git/$line" && tar -x -p -f "$item/$line.tar" -C "$tmp/.git/$line"; } 2>"$scratch/err" \
      || { REPO_MSG="could not put back its .git/$line: $(tail -n 1 "$scratch/err")"; return 1; }
  done

  # Its own refs exactly as on the old Mac: the clone's are dropped first, so a branch
  # deleted there, or a tag never fetched there, does not appear here.
  while IFS="$TAB" read -r _ ref; do
    [ -n "$ref" ] || continue
    awk -F'\t' -v r="$ref" '$2 == r { f = 1 } END { exit !f }' "$item/refs.tsv" || restore_git "$tmp" update-ref -d "$ref"
  done < <(restore_git "$tmp" for-each-ref --format='%(objectname)%09%(refname)' | _repo_own_refs)
  while IFS="$TAB" read -r sha ref; do
    [ -n "$ref" ] || continue
    if ! restore_git "$tmp" cat-file -e "$sha" 2>/dev/null; then
      case "$ref" in refs/heads/*|refs/tags/*) missing="$missing ${ref#refs/*/}" ;; *) missing="$missing $ref" ;; esac
      continue
    fi
    restore_git "$tmp" update-ref "$ref" "$sha" 2>"$scratch/err" || { REPO_MSG="could not set $ref: $(tail -n 1 "$scratch/err")"; return 1; }
  done < "$item/refs.tsv"
  if [ -n "$missing" ] && [ -n "$offline" ]; then
    REPO_MSG="$offline"; return 1
  elif [ -n "$missing" ]; then
    REPO_MSG="its remote no longer has the commits of:$missing (they were pushed when it was captured, and are gone from there now). On the old Mac, run capture again with CAPTURE_REPOS_FULL=1."
    return 1
  fi

  read -r head line < "$item/head"
  case "$head" in
    ref) restore_git "$tmp" symbolic-ref HEAD "$line" ;;
    sha) restore_git "$tmp" update-ref --no-deref HEAD "$line" ;;
  esac 2>"$scratch/err" || { REPO_MSG="could not set HEAD: $(tail -n 1 "$scratch/err")"; return 1; }
  if restore_git "$tmp" rev-parse -q --verify HEAD >/dev/null; then
    restore_git "$tmp" reset -q --hard HEAD 2>"$scratch/err" || { REPO_MSG="could not check out its files: $(tail -n 1 "$scratch/err")"; return 1; }
  fi

  # Stashes, oldest first, so the newest ends up as stash@{0} again.
  while IFS="$TAB" read -r sha line; do
    [ -n "$sha" ] && { shas+=("$sha"); msgs+=("$line"); }
  done < "$item/stash.tsv"
  i=${#shas[@]}
  while [ "$i" -gt 0 ]; do
    i=$((i - 1))
    restore_git "$tmp" stash store -m "${msgs[$i]}" "${shas[$i]}" 2>"$scratch/err" \
      || { REPO_MSG="could not put back a stash: $(tail -n 1 "$scratch/err")"; return 1; }
  done

  if [ -f "$item/staged.patch" ] && ! restore_git "$tmp" apply --cached --whitespace=nowarn "$item/staged.patch" 2>"$scratch/err"; then
    _repo_note "its staged changes could not be staged again ($(tail -n 1 "$scratch/err")); they are in its files, unstaged"
  fi
  # Deleted files go first, with the folders that leaves empty, so that a file that
  # replaced a folder of them can take its place.
  if [ -f "$item/gone.z" ]; then
    while IFS= read -r -d '' line; do
      case "/$line/" in */../*|*/./*|//) continue ;; esac
      rm -f "$tmp/$line" 2>/dev/null
      while [ "${line%/*}" != "$line" ]; do line="${line%/*}"; rmdir "$tmp/$line" 2>/dev/null || break; done
    done < "$item/gone.z"
  fi
  if [ -f "$item/files.tar" ]; then
    tar -x -p -f "$item/files.tar" -C "$tmp" 2>"$scratch/err" || { REPO_MSG="could not put back its working files: $(tail -n 1 "$scratch/err")"; return 1; }
  fi
  if [ -f "$item/lfs.tar" ]; then
    { mkdir -p "$tmp/.git/lfs/objects" && tar -x -p -f "$item/lfs.tar" -C "$tmp/.git/lfs/objects"; } 2>"$scratch/err" \
      || { REPO_MSG="could not put back its Git LFS files: $(tail -n 1 "$scratch/err")"; return 1; }
  fi
  if [ -f "$item/flagged.z" ]; then
    : > "$scratch/assume"; : > "$scratch/skip"
    while IFS= read -r -d '' line; do
      case "$line" in [hs]\ *) printf '%s\0' "${line#*$TAB}" >> "$scratch/assume" ;; esac
      case "$line" in [sS]\ *) printf '%s\0' "${line#*$TAB}" >> "$scratch/skip" ;; esac
    done < "$item/flagged.z"
    if [ -s "$scratch/assume" ] && ! restore_git "$tmp" update-index --assume-unchanged -z --stdin < "$scratch/assume" 2>"$scratch/err"; then
      _repo_note "its files marked assume-unchanged could not be marked again ($(tail -n 1 "$scratch/err"))"
    fi
    if [ -s "$scratch/skip" ] && ! restore_git "$tmp" update-index --skip-worktree -z --stdin < "$scratch/skip" 2>"$scratch/err"; then
      _repo_note "its files marked skip-worktree could not be marked again ($(tail -n 1 "$scratch/err"))"
    fi
  fi

  got="$(repo_digest "$tmp")"
  if [ -n "$want" ] && [ "$got" != "$want" ]; then
    rc=3
    REPO_MSG="restored, but it does not match the old Mac exactly"
    _repo_diff_notes "$item" "$tmp" "$scratch"
  fi
  return "$rc"
}

# _repo_diff_notes ITEM DIR SCRATCH -> notes on how DIR's git status differs from the
# one captured with ITEM (the first few lines).
_repo_diff_notes() {
  local line
  [ -f "$1/status.z" ] || return 0
  rgit "$2" status --porcelain=v2 -z --untracked-files=all --ignore-submodules=all --no-renames 2>/dev/null | tr '\0' '\n' > "$3/now"
  tr '\0' '\n' < "$1/status.z" > "$3/then"
  while IFS= read -r line; do _repo_note "$line"; done < <(diff "$3/then" "$3/now" | grep '^[<>]' | head -n 4 \
    | sed -e 's/^< /old Mac: /' -e 's/^> /this Mac: /')
}
