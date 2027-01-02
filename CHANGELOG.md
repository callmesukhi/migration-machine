# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/), and this project adheres to
[Semantic Versioning](https://semver.org/).

## [Unreleased]

### Changed
- The one-line installer and Homebrew formula now install v0.8.0 from the
  verified release archive for Apple silicon and Intel.

## [0.8.0] - 2027-01-02

Use v0.8.0 on both Macs. Home mode is optional: review the additional files
with `migrate scan --preview --home` before running `migrate send --home`.
Quit affected apps first. This is not a live snapshot. Check `migrate doctor`
and `migrate finish` before erasing the old Mac.

### Added
- Home mode includes browser spelling dictionaries and more app assets.
  Restore records file outcomes privately. `doctor` rechecks restored
  content and `finish` links the coverage report to the capture fingerprint.
- Home mode includes portable Chromium display and download settings by
  profile. Existing profile files stay untouched. Home-path rewriting now
  handles read-only settings without changing the source or final permissions.
- `scan --preview --home`, `capture --home` and `send --home` use the scan
  catalog to add supported local files, app assets, bookmarks by profile and
  agent instructions to the regular backup. Home mode requires encryption.
- `restore --rewrite-home /Users/oldname` adjusts paths in newly added text
  settings. `certificate --export NAME` exports one personal public certificate
  on an unmanaged Mac. `finish` guides the manual Keychain and identity checks.
- `migrate scan --all` lists local app storage by bundle ID or name and
  offers individual folders of templates, presets, snippets, themes, palettes
  and brushes for encrypted transfer without replacing existing files.
- Select local home folders such as `~/Clients` with `migrate scan --move`.
  `migrate scan --preview` lists the selected files and their total size
  before capture. Restore adds missing files and keeps local versions.

## [0.7.0] - 2027-01-01

Use v0.7.0 on both Macs. Before sending, run `migrate scan` to review saved
choices. They now apply to regular captures and transfers. On the new Mac,
`migrate restore --yes` keeps existing files by default.

### Added
- Scan and capture flag unfinished iCloud uploads visible to macOS and warn
  when cloud sync cannot be verified. Capture still saves local files.
- `migrate scan --all` lists selectable developer settings and local coding
  agent skills. Selected restore checks every path and the count before writing.
- `migrate --data NEW_DIR capture --selected` encrypts personal files, developer settings and skills
  explicitly chosen with `scan --move`, respecting nested skips. Restore adds
  missing files only. Use `send --skip-capture` to send this separate capture.
- `migrate scan`: a read-only map of the old Mac. It labels everything in your
  home folder: move it, make it again (`node_modules`, `.venv`, caches of
  package managers), cloud-managed (iCloud Drive, Dropbox, OneDrive,
  Google Drive, recognised by what the cloud app says, not by the folder name),
  leave it (caches, logs), or you decide (shell history, an old cloud folder
  that no longer syncs). It sizes what would be copied, lists your apps and
  where each came from, and says what it could not read and how to fix that.
  It reads metadata without walking cloud folders. `--move`, `--skip` and `--reset`
  record your choices; `--json` prints the map. The map and your choices are
  kept in `~/.migration-machine-state/scan/`, readable only by you.
  See [docs/SCAN.md](docs/SCAN.md).

### Changed
- Restore keeps existing files and links by default, including with `--yes`.
  `--plan --diff` compares kept files. Use `--replace-existing` to opt in to
  backed-up replacements. Selected files and protected app data stay add-only.
- Regular `capture` and `send` apply saved scan choices. Selected files join
  the encrypted bundle and restore only when missing. `capture --selected`
  still makes a separate transfer without the usual backup.
- Capture records app identities alongside matching Brewfile entries. Restore,
  early install, provision and doctor keep apps already present by bundle ID.
  Audit now identifies casks from Homebrew metadata instead of looking for
  app bundles that Homebrew moved out of the Caskroom.
- Restore keeps existing files in the Alfred, Hammerspoon and espanso data
  folders. App and macOS preference imports preserve new-Mac-only settings
  inside nested dictionaries. Undo removes the top-level keys the import added.
- The code that finds or builds `mm-link` moved from `lib/link.sh` to
  `lib/helper.sh`, so `scan`, `send` and `receive` share it. Messages call it
  "the helper" instead of "the transfer helper".

## [0.6.0] - 2026-12-30

### Added
- `migrate finish`: the steps only you can do on the new Mac, one at a time.
  Capture now records which apps had Full Disk Access, Accessibility, Screen
  Recording and Input Monitoring, and which GitHub CLI, AWS SSO and Docker
  sign-ins live in the Keychain (names only, never a token), in
  `manifest/finish-list.tsv`. On the new Mac, `finish` opens the right System
  Settings page or runs the tool's own login, shows the command first, then
  checks that it worked. iCloud and the App Store are on the list too. It
  remembers what you did or skipped, waits for apps that are not installed yet,
  and saves a report of what moved, what you skipped and what is still to do.
  `finish --list` only shows the list. A GitHub CLI sign-in counts as done
  only when GitHub still accepts it (`--offline` skips that check). A list
  that changed after the capture is refused.
- `doctor` shows the same items in a new section, "Only you can do these".
  `doctor --online` also asks GitHub whether the GitHub CLI sign-ins work.

### Changed
- `restore`, `receive` and `provision` end by pointing to `migrate finish`
  instead of the manual checklist, which now covers only what finish does not.
- The one-line installer and the Homebrew formula install v0.5.0, so a fresh
  install can use `migrate receive --install` to install your tools while the
  files arrive from the old Mac.

## [0.5.0] - 2026-12-29

### Added
- `migrate receive --install`: installs while the files arrive. The new Mac
  installs the Command Line Tools and Homebrew in the background (your password
  is asked once, before the Macs pair), asks the old Mac for the Brewfile before
  everything else, and runs `brew bundle` with it as soon as it is proven to be
  the old Mac's, while the rest of the data folder is still arriving. `brew
  bundle` runs only after the password is forgotten, and with no terminal, so
  nothing it installs can ask for the password; a package that needs it is named
  at the end and left for `migrate restore`. Stopping `receive` stops the
  installs. It works with an older `migrate send`, since the new Mac picks the
  order. Leave it out if the old Mac used MacPorts.
- `mm-link detach -- COMMAND` runs a command on its own, with no terminal.
- `lib/admin.sh --quiet-after FILE` sends the admin steps' output to FILE once
  the password is given.

### Changed
- The one-line installer and the Homebrew formula install v0.4.0, so a fresh
  install asks for your password once and can undo the system files it changes.

## [0.4.0] - 2026-12-29

### Added
- Your password, once. The steps that need admin rights (Command Line Tools,
  Homebrew or MacPorts and its ports, Touch ID for sudo, `/etc/hosts` entries)
  now run first, together, through one file, `lib/admin.sh`, the only part of
  the tool that runs anything as root. You see what each will change, then type
  your password one time. It is forgotten when they finish (`sudo -k`), even on
  failure or Ctrl-C, so the rest of the run, your dotfiles installer and
  Brewfile included, never runs with admin rights. Nothing saves the password.
- `migrate admin` lists those steps and which are done, `migrate admin --plan`
  shows what would run as root, and `migrate admin STEP...` runs them on their
  own. `provision --no-admin` skips them.
- The old Mac's own `/etc/hosts` entries move too. Capture writes them to
  `manifest/hosts.txt` (the macOS defaults are left out), a new optional `hosts`
  step adds them in a marked block, and `doctor` reports any still missing.
- System files the admin steps change (`/etc/hosts`, `/etc/pam.d`) are backed
  up first, and `migrate undo` puts them back. A file changed again since (its
  content or its permissions) is kept unless you pass `--force`. When several
  runs changed the same file and your version cannot be saved first, undo
  leaves that file alone in every run.
  A change that cannot be recorded for undo is put back at once, and plain
  `migrate undo` takes the newest run by time, whether a restore or an admin
  run. A warning from the admin steps (MacPorts unable to update its port list,
  for example) ends `provision` with exit 3, listed as "admin". A step whose
  validation already passes has its admin steps left out of the batch. An admin
  run in which every change failed leaves nothing behind for undo to trip over.
- Touch ID for sudo goes before the first rule in `/etc/pam.d/sudo_local` that
  decides, so lines you already have there, such as `pam_reattach`, keep
  working.
- A port counts as installed only when it is active with the variants your port
  list asks for, and the MacPorts step checks that again after installing.
- A step never asks for your password in the middle of a run. If its admin step
  was not in the batch at the start, it stops and prints the `migrate admin`
  command to run. `--no-admin` holds however a step's path is written in the
  manifest.
- On a Mac without the Command Line Tools, the manifest is read with the
  built-in `osascript`, because the `python3` there only offers to install
  them.

### Changed
- The one-line installer and the Homebrew formula install v0.3.0, so a fresh
  install carries your git repositories when you move to a new Mac.
- The MacPorts and swiftDialog installers are downloaded and checked before you
  are asked for the password, and run only if Apple confirms who signed them
  (the MacPorts project, swiftDialog's developer) and that they are notarized.
  The guided setup used to install swiftDialog with `sudo installer` without
  checking who signed the package.
- A `provision` with a required step that cannot be done (for example MacPorts
  with no `macportsPkgUrl`) now stops before changing anything, and `--dry-run`
  says so and exits 3.
- The shipped manifests check the Command Line Tools, the package manager and
  Touch ID for sudo with each step's own `--check`, and the manifest builder
  writes the same.

## [0.3.0] - 2026-12-29

### Added
- Your code moves with you. Capture finds the git repositories in your code
  folders (`~/code`, `~/src`, `~/Developer` and similar, plus any folder listed
  in `repo-roots.txt` in the data folder) and carries what only this Mac has:
  commits on no remote, branches, tags, notes and other refs of its own,
  stashes, staged and unstaged changes, untracked files, git-ignored secret
  files such as `.env`, `.git/config`, and what is in `.git/hooks` (helper
  files included) and `.git/info`. It travels in the encrypted bundle; the
  plaintext `manifest/repos.tsv` lists each repository, with its remote shown
  without credentials. To know what a remote lacks, capture asks it what it has
  now (a fetch into a temporary folder, leaving your repositories unchanged),
  so a branch merged and deleted there still travels. A repository whose remote
  cannot be reached travels with its whole history. One in the middle of a
  merge, rebase, cherry-pick, revert or bisect is not carried: capture says how
  to finish or stop it first. The Git LFS file contents the carried commits and
  staged files point at travel with them. A repository whose git folder is kept
  apart (`git init --separate-git-dir`) is carried too, and comes back with that
  folder inside it. Linked worktrees and submodules are not carried on their own
  (their uncommitted changes, and a submodule's unpushed commits, stay behind).
- `restore` has a new last phase, `repos`: each repository is cloned again from
  its remote, gets that work back, and is checked against the old Mac's state.
  `--plan` shows what it will do, a re-run leaves restored repositories alone,
  and a failure leaves nothing half-built. A repository carried with its whole
  history is rebuilt from it when its remote cannot be reached, and one with no
  commit yet is created without it. A copy already in place is left alone, and
  one cloned by hand counts as restored only when it also has the old Mac's
  hooks, `.git/info` files, `.git/config` settings and the Git LFS contents
  only the old Mac had.
- `undo` moves a restored repository aside to the run's `undone-repos/` folder
  (it never deletes one), and keeps one you changed unless you add `--force`.
  `doctor` checks the repositories are there and unchanged, and warns about one
  that restore could not rebuild exactly.
- The example manifests and the wizard have a "Your code" step
  (`steps/repos.sh`).
- Capture options: `CAPTURE_REPOS=0` (carry no repositories),
  `CAPTURE_REPOS_FULL=1` (whole histories, for a remote that may be rewritten
  before you restore) and `CAPTURE_REPOS_DEPTH` (default 5).

### Changed
- `audit` and `capture` find repositories with the same search, and audit's
  advice now says that capture carries repository work.
- The one-line installer and the Homebrew formula install v0.2.1 from its
  release asset, which includes the prebuilt transfer helper (`bin/mm-link`),
  so `migrate send` and `receive` work without Go.

## [0.2.1] - 2026-12-28

### Fixed
- From a release, `migrate send` and `receive` asked for Go instead of using the
  prebuilt helper on a Mac whose language setting sorts file names in C order
  (for example `LANG=C.UTF-8`). The helper's source stamp is now computed in the
  same order everywhere, and the release workflow checks, before publishing,
  that a Mac without Go uses the packaged helper under several settings.

## [0.2.0] - 2026-12-28

### Security
- The installer (`site/install.sh`) now installs a pinned release instead of the
  moving `main` branch and verifies its sha256 before extracting anything. A
  mismatch installs nothing. Custom refs still work via
  `MIGRATION_MACHINE_REF`, with a warning unless `MIGRATION_MACHINE_SHA256` is set.
- Manifest safety: a step's `run` must be a relative script inside the install
  folder (no absolute paths, `..`, or symlinks that escape), and every step is
  checked before any step runs. Config keys must be plain names, and a newline in
  a config value can no longer inject an extra environment variable.
- A manifest from outside the install or data folder is refused unless you pass
  `--trust` (or set `MIGRATE_TRUST=1`), including for `--dry-run`.

### Changed
- `capture` now suggests `migrate send` as the next step (moving the folder
  yourself still works), and the installer can pin a release asset (`PINNED_URL`),
  so the next pinned release installs the prebuilt transfer helper.
- **Exit codes now tell the truth** (all commands): 0 worked, 1 failed, 2 bad usage
  or an unsafe input refused, 3 finished with warnings or findings. Before, a failed
  capture still printed "Done" and exited 0. A step script may exit 3 to say "ok, with
  warnings".
- Credentials are no longer copied in plaintext. Capture scans what it stages and
  withholds any file that holds a token, key or password; withheld files go into the
  encrypted bundle (if you set a passphrase) or are named in the report so you can
  decide. `CAPTURE_SCAN=0` turns the scan off.
- Capture is published atomically: it stages privately, verifies the bundle opens,
  then moves everything into the data folder. An interrupt (Ctrl-C) or a failure
  leaves no plaintext staging behind and no half-written folder that looks complete.
- Restore never overwrites silently. A replaced file is backed up first, on this
  Mac (`~/.migration-machine-state/restores/<run>/backup`, a folder separate from the install folder so an update cannot delete it), never in the data folder
  (which may sync to the cloud). Identical files are left alone, so a re-run does
  only what is left.
- The secrets step is "done" only when the bundle was restored (a receipt in
  `~/.migration-machine-state/receipts/secrets`), not when some `~/.ssh/id_*` exists.
- `restore --plan` no longer lists node, python or ruby versions that are already
  installed as work still to do, and restore no longer reinstalls them.
- CI now runs the engine tests on real macOS (Apple silicon and Intel, system
  bash 3.2), dry-runs both shipped manifests there, and shellchecks `site/install.sh`.

### Added
- **`migrate send` and `migrate receive`**: move the data folder straight to the
  new Mac over the local network, with no drive or cloud folder. Run `receive` on
  the new Mac, then `send` on the old one: `send` captures, verifies and finds the
  new Mac (Bonjour, or `--to HOST:PORT`); both Macs show a 6-digit code that you
  type into the other one; the folder moves encrypted (X25519, HKDF-SHA256,
  AES-256-GCM) and resumes after a dropped connection; the new Mac checks every
  file against the old Mac's fingerprint before the folder appears, then runs
  `verify` and `restore --plan`. Powered by `mm-link`, a standard-library-only Go
  helper in `link/`, built on first use in a clone or shipped prebuilt in a
  release. See `docs/TRANSFER.md`.
- Release workflow: a `v*` tag builds a universal `mm-link` and publishes a release
  tarball with a sha256 and a build provenance attestation. The Homebrew formula
  installs that prebuilt helper (a `--HEAD` install builds it with Go).
- **`migrate verify`** (read-only): checks a data folder before you trust it:
  complete (no in-progress marker), unchanged since capture (`SHA256SUMS`), the
  Brewfile matches the Homebrew version noted, the bundle exists and is encrypted
  (`--secrets` also opens it with the passphrase), and no plaintext credentials.
  `--fingerprint ID` pins the exact capture you noted down.
- **`migrate audit`** (old Mac, read-only): finds what a capture cannot save:
  uncommitted files, commits on no remote, repositories with no remote, stashes,
  git-ignored files that look like secrets (names only, never contents), apps that
  are in no Brewfile, personal launch agents, crontab lines and Docker volumes.
- **`migrate doctor`** (new Mac, read-only): compares the machine with the capture
  instead of trusting that "restore finished" means "it works": packages, every
  restore phase, git identity, login shell, key repeat, and the modes of `~/.ssh`,
  `~/.gnupg` and private keys. `--online` also tests your GitHub SSH login.
- **`migrate undo`**: rolls a restore back from its journal. Added files are
  removed, replaced files get their original back, imported preference domains are
  put back (or deleted when they did not exist). A file you edited after the
  restore is kept unless you pass `--force`, which saves your version first.
  `--list`, `--dry-run`, `--all` and run ids are supported. Packages, extensions
  and language versions that the restore installed are not undone.
- `migrate restore --plan` and `--plan --diff`: look before you leap. Lists every
  new (`NEW`) and changed (`CHG`) file and every preference domain, changes nothing
  (diffs of anything that looks like a credential are hidden).
- Restore and `provision` check the data folder against `SHA256SUMS` before any
  phase runs, and refuse a folder that is incomplete or was changed. `--skip-verify`
  turns this off (a missing `SHA256SUMS` only warns).
- A **language toolchains** step: node (nvm), python (pyenv), ruby (rbenv), global
  npm packages, pipx, cargo and asdf plugins are captured as lists and reinstalled.
- `capture-extra-paths.txt` and `secrets-extra-paths.txt` in the data folder add
  your own files to the capture or to the encrypted bundle.
- Tests: `tests/lifecycle.sh` (hermetic capture, restore, secrets round trip,
  integrity, audit, doctor and undo, with fake `brew`, `defaults`, `code`, `pyenv`,
  `crontab` and `killall`) and `tests/e2e-macos.sh` with `.github/workflows/e2e.yml`
  (the same path with the real Homebrew, `defaults` and `hdiutil` on macOS runners,
  on pull requests that touch the engine and nightly).
- Tests for the new safety checks, installer checksum verification, and that the
  `osascript` and `python3` manifest parsers agree.
- Redesigned project site (see `site/`): a manifest **Builder** (build and preview a
  manifest in the browser; nothing is uploaded), a clearly labelled simulated **Demo**
  of a run, site-wide search (⌘K), light/dark themes, a mobile menu, and a Safety
  section in the docs. The Demo is an illustration, not output from the real engine.
- Site look rebuilt around a freight-document identity: Archivo and IBM Plex Mono
  (self-hosted, SIL OFL), Phosphor icons as a local SVG sprite (MIT), no external
  requests, one orange accent, square corners. The home page now shows real captured
  output (a dry run, the installer refusing a bad checksum, the engine refusing an
  outside manifest). Licences are in `site/third-party-licenses.txt`.

### Fixed
- `brew bundle dump --describe` is a hard error on current Homebrew, so capture
  produced no Brewfile and still said it was done. It now writes a Brewfile without
  `--describe`, falls back to `brew leaves`/`brew list --cask` if the dump fails, and
  exits 1 if no package list could be made.
- nvm node versions were never detected; they are now read from nvm's folder.
- A failed `hdiutil attach` could leave the encrypted bundle attached with no mount
  point, which a detach by mount point cannot find. Capture and restore now eject
  the image by its file on a failed attach and again on exit.
- Read-only `npm ls -g` calls no longer write a debug log under `$HOME` or make a
  network version check, so `restore --plan` leaves no npm files behind.
- A relative `--data` path made the checksum list come out empty while capture still
  exited 0. Paths are made absolute first and any hashing failure now fails the run.
- `audit` collapsed ignored folders, so a secret in `private/.env` was never seen. It
  now lists ignored files individually and skips only dependency folders
  (`node_modules`, `vendor`, `.venv` and similar).
- `audit` now checks commits made on a detached HEAD, and uses full ref names so a
  branch and a tag with the same name cannot make a check fail silently as "0
  commits". A check that cannot run is reported, not counted as clean.
- `provision --fingerprint` is checked even when the data folder holds no payload or
  manifest, so a wrong folder can no longer slip past it.
- Restore and undo no longer move a file into the folder a symlink points at when the
  destination is a symlink to a directory; the link itself is replaced.
- Preference exports with a few keys (a binary plist can be 56 to 63 bytes) are no
  longer dropped as "empty"; only a plist with no keys is.
- Preference exports withheld because they hold a credential are now imported on
  restore through the journaled importer (so undo covers them) instead of being left
  under `~/.migration-machine/`.
- The secrets receipt is no longer written when a bundled secret file or preference
  domain was skipped; the run fails and says what was skipped.
- `audit` reads git's raw (`-z`) file list, so an ignored credential under a
  non-ASCII folder name (git quotes those) is no longer missed.
- `audit` reports commits that only a local tag keeps, which no branch check sees.
- `verify` converts binary preference plists before scanning them, like capture
  does, instead of reporting "no credentials found" for a token inside one.
- Restore no longer treats a file as already restored when only its executable bit
  differs; the change is journaled and undo puts the old permissions back.
- Retrying undo (`undo --force RUN_ID`) no longer replays preference rollbacks that
  already succeeded, so it cannot delete settings an app wrote in between.
- A credential file inside a read-only folder (capture copies folder modes) stayed in
  the plaintext copy while capture reported it withheld. Capture now opens the folder
  to take the file out, checks that it is gone, and publishes nothing if it is not.
  A read-only staging copy is also removed on exit, and a withheld file left in plaintext
  by an earlier capture is removed from a read-only folder too.
- The secrets restore created folders with the default umask, so a folder that was
  private on the old Mac (700) came back as 755. Folders it creates now keep the
  bundle's limits for group and others (never looser than the umask).
- The secrets receipt now records the sha256 of the bundle it restored. The shipped
  manifests validate with `steps/secrets.sh --check` and `doctor` compares the receipt
  with the bundle in the data folder, so a newer capture, or another data folder, is no
  longer taken as already restored.
- Undoing an older restore no longer throws away the preferences a later restore
  imported into the same domain: the domain is kept until the later run is undone
  (`undo --all` goes newest first), or `--force` replaces it after exporting the
  current settings. Undo already worked this way for files.
- With nvm, restore installed the npm global packages into whichever node the restore
  process happened to run, not the captured default a new terminal starts. They now go
  through the default's own npm, and are not installed at all if nvm cannot find it.
- `audit` read `git status` through the user's git config, so
  `status.showUntrackedFiles=no` (or a submodule's `ignore` setting) hid local-only work
  and the repository was called safe. It now asks for untracked files and submodule
  changes explicitly, and reports a status that fails instead of reading it as clean.
- Exit cleanup ejected any attached image whose path ended in `secrets/secrets.dmg`, so
  it could force-detach another capture's open bundle. It now matches the full path
  (symlinks resolved), and a bundle that opened is closed by its own mount point only.
- When the Mac was busy, `hdiutil create` could return while its helper still held the
  new bundle attached. Capture then read the failed `isencrypted` check as "NOT
  encrypted", threw a good bundle away, and left the image attached, so unlocked, after
  it exited. Capture now detaches the new image before checking it and asks again, says
  "could not confirm" when hdiutil never answers, and its exit cleanup detaches the
  image whatever happened.
- A capture whose encrypted bundle failed still publishes the rest of the data folder,
  and restore treated the missing bundle as "none was made": `restore --only secrets`
  skipped the step and reported COMPLETE while the keys and withheld credential files
  were never carried. Restore, `verify`, `doctor` and the provision step now tell a
  failed bundle apart from an absent one and report it as a failure.
- On a busy Mac, closing the opened secrets bundle could unmount its volume but leave its
  disk, already unlocked, attached. Restore then warned, and since the bundle was only
  ever detached by mount point, it stayed attached after the command ended. Restore,
  `verify --secrets` and capture's own check now remember which disk the bundle opened
  as and eject that disk too, while it is still the same image.
- A recapture into a folder that already held a secrets bundle, and that made no new
  bundle (it failed, found no secret files, or secrets were off), left the earlier
  bundle in place and checksummed it, so restore brought back the older keys and said
  COMPLETE. Capture now moves the earlier bundle to
  `~/.migration-machine-state/earlier-bundles/` on the old Mac, and a capture report
  that says the bundle failed is a failure even if a bundle file is present.
- `undo --all --dry-run` checked each older run against the files as they are now,
  not as undoing the newer runs would leave them, so a file two restores changed was
  previewed as kept (exit 3) although the real undo restores it. The preview now
  carries what each run's undo would leave into the older runs.
- Capture with a linked `~/.ssh` (or another linked secret path) staged the link
  itself: the bundle could not be built or held no keys, and moving a credential-bearing
  `~/.ssh/config` into the staging copy wrote through the link into the live folder.
  Secret paths are now staged from where their link points, parents before what is
  inside them, and nothing is ever written through a link inside the staging copy; a
  credential under such a link is left out with a warning that says how to carry it.
- A key or credential whose bytes already matched but which other users could read
  on the new Mac was counted as already restored and left readable. A file that grants
  group or others more than the captured file now goes through the journaled replace.
- A restore whose undo journal could not be written (disk full, permissions) still
  counted the change as done, so undo could not reverse it. Every journal write is
  checked: the unrecorded change is put back and nothing else is changed in that run.
- A captured file whose name contained a line break was split into names that do not
  exist by the credential scan, so a token in it was published in plaintext. Capture
  now leaves out (and names) every file whose name has a line break or a tab, removes
  any an earlier capture left in the data folder, and stops publication if the scan
  flags a file it cannot find.
- Undo called a file "already as before" when a restore had changed only its
  permissions (a dotfile made private, same bytes), so the old permissions stayed
  lost. Undo now compares the whole mode and puts the backup back.
- Doctor read the permissions of a link instead of what it points to, so a `~/.ssh`,
  `~/.gnupg` or key kept elsewhere and linked in failed with a `chmod` that would not
  help. It now checks the target.
- Audit did not search a folder of code that is a link (`~/code` on another disk, or
  a linked `--root`), so its uncommitted and unpushed work was never reported. Links
  given as roots are now followed; links inside them still are not.
- A secret restored into a folder that already existed here and was open to other
  users (a `~/.private-service` at 755 where the old Mac's was 700) kept its own mode,
  so a 644 credential became readable. Such a file now loses the group and other
  access its folder on the old Mac kept out; a folder that is already there is not
  changed, and one restore creates still copies the old folder's limits.
- Undo replaced or removed a file whose permissions you changed after the restore
  (same content), without `--force` and without saving your version. The journal now
  records the mode each file was left with (and any later change the restore itself
  made, like `fix_secret_permissions`), and a different mode counts as an edit.
- Recapturing into a data folder where an earlier capture had published a link
  (`init.lua` linked into a dotfiles repo) wrote through that link when the file had
  become a regular one, changing the live file. Publishing no longer copies into the
  earlier capture's folders (see below).
- `restore --plan --diff` printed a password from an XML plist on this Mac, because its
  credential check did not know the plist `<key>Password</key><string>...` shape. Both
  sides now get the plist check too, which also reads XML plists where `plutil` is
  missing.
- Audit said "Nothing at risk was found" (exit 0) when a code folder, or one inside
  it, could not be read, so a repository with unpushed work there was never looked
  at. A search that could not read everything, and a `--root` that is not a folder,
  are now failures (exit 1) that name what was missed.
- Capture merged into the data folder an earlier capture had filled, so a dotfile or a
  Python, Ruby or Node version removed from the old Mac since stayed in it and restore
  brought it back. Merging also deleted through a folder the earlier capture had
  published as a link (removing its old plaintext copy of a now-withheld credential
  deleted the live file). `payload/` and `manifest/` are now built beside the old ones
  and swapped in, and the old copies are deleted without following links; if that
  fails, capture says where the old copy is and fails.
- Restore loaded nvm the plain way, which first switches to the version a `.nvmrc` in
  the current folder names and fails when that is not installed, so no Node version was
  installed, on every retry. nvm is now loaded with `--no-use` for installs and the
  default alias.
- With Homebrew's nvm and no `NVM_DIR` set, restore checked `~/.nvm` for installed Node
  versions but nvm installed them, and set the default alias, in Homebrew's formula
  folder (where nvm.sh is), so a new terminal kept the old default and every restore
  installed the same versions again. Every nvm call now gets the folder the check uses.
- Retrying undo (`undo --force RUN_ID`, to finish the files it kept) also replayed the
  files the first attempt had already put back, removed or found as before, so an edit
  made to one since was replaced. Those files are now recorded and left alone, as
  preference domains already were.
- The site's links pointed at `index.html` and `docs.html`, so clicking the logo left
  `/index.html` in the address bar. Links now use the clean URLs GitHub Pages already
  serves (`/`, `/docs`, `/builder`, `/demo`, `/manifest`), each page names its clean
  URL as canonical, an old `.html` link is shown as the clean URL, and
  `tests/check-site.sh` refuses a `.html` page link.

## [0.1.0] - 2026-05-27

First tagged release.

### Added
- `migrate` entrypoint with `capture`, `provision`, `restore`, and `bootstrap` commands.
- Manifest-driven provisioning engine with per-step validation, required/optional
  steps, dry-run, and single-step (`--only`) execution.
- Progress UI that auto-detects swiftDialog (GUI) and falls back to a CLI list.
- Modular step scripts: Xcode CLT, package manager (Homebrew or MacPorts),
  packages, secrets, dotfiles, macOS defaults, config restore, TouchID-for-sudo.
- `capture`/`restore` for exporting and reapplying config, with an AES-256
  encrypted secrets bundle.
- Tool/data decoupling via `MIGRATION_DATA` (or `--data`).
- Example manifests for Homebrew and MacPorts machines.
- `tests/run.sh` engine test harness with fixtures, covering validation
  skip/confirm, dry-run, `--only`, and optional vs. required failure.
- GitHub Actions CI: engine tests (gating) and shellcheck (advisory).
- README "Status & testing" section with a "Tested on" table.
- Project website under `site/`, deployed to GitHub Pages at
  migration-machine.callmesukhi.com via the `pages` workflow.
- `site` workflow and `tests/check-site.sh`: validate that each page parses and
  that all `href`/`src` links and assets resolve, on PRs touching `site/`.
- README banner and CI/site/pages status badges.
- Guided GUI setup: `migrate wizard`, a swiftDialog front-end over the engine
  that builds a manifest from a few prompts and previews it before applying.
- One-line installer (`site/install.sh`, served from the site) for a no-git
  bootstrap that downloads the tool and launches the wizard.
- Homebrew formula under `packaging/homebrew/` for `brew install` distribution.
