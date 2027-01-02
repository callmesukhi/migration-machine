# Migration runbook

The end-to-end procedure, plus the parts no script can do for you. Read the manual checklist before you start; it is the difference between a smooth first day and a week of "why is this broken".

## The short way: send over your network

Use this when both Macs are awake and on the same Wi-Fi, or joined by a Thunderbolt or USB-C cable. It replaces carrying a folder; everything else in this runbook still applies.

1. On the old Mac, do steps 1 and 2 of section 1 (Full Disk Access, then `audit` until it is quiet).
   To include supported personal files, bookmarks and agent settings, review
   `./migrate scan --preview --home` and use `./migrate send --home` in step 3.
   See [Home mode](SCAN.md#home-mode) for exclusions.
2. On the **new** Mac, start listening:

   ```bash
   git clone https://github.com/callmesukhi/migration-machine.git
   cd migration-machine
   ./migrate receive
   ```

   It says `Waiting for the old Mac`, and prints the address to use if the old Mac cannot find it.

   Using Homebrew? Run `./migrate receive --install` instead. It also installs the Command Line Tools, Homebrew and missing Brewfile entries while the files arrive. It asks your password once, now, before pairing; nothing asks for it after that. Leave `--install` out if the old Mac used MacPorts.
3. On the **old** Mac, send:

   ```bash
   ./migrate send
   ```

   This runs the capture (set the secrets passphrase when asked, section 1 step 4), checks it, then looks for the new Mac. If more than one Mac is waiting, it asks which one.
4. Pair. Each Mac shows `On the new Mac, type this code:  123 456` (or `old Mac`). Type the code from the other screen into each Mac. If the codes do not match after three tries, nothing is sent: stop both and start again. A mismatch you did not cause means some other device answered.
5. The data folder moves, encrypted. The new Mac checks every file against the old Mac's fingerprint, then runs `verify` and shows `restore --plan`. Nothing on the new Mac changes yet, apart from what `--install` installed: it waits for those installs to finish and names anything that did not install, which `restore` installs later.
6. Continue with section 2, step 3. The data is in `~/migration-data`, the default, so you can leave out `--data`.

If the connection drops (a lid closed, Wi-Fi changed), both Macs wait up to 5 minutes and continue where they stopped. If that is not enough, run `migrate receive` and `migrate send` again: what already arrived is kept and is not sent twice. While a transfer runs, neither Mac goes to sleep.

How it works and what it protects against: [TRANSFER.md](TRANSFER.md).

## 1. On the OLD Mac

1. Give your terminal Full Disk Access (System Settings > Privacy & Security > Full Disk Access). Some files (Safari bookmarks, protected folders) are unreadable otherwise and will silently skip. It also lets capture read which apps had Full Disk Access, Accessibility, Screen Recording and Input Monitoring, so `migrate finish` can list them on the new Mac.
2. Clone the repo and **audit** first. It changes nothing; it lists work that exists only on this Mac:

   ```bash
   git clone https://github.com/callmesukhi/migration-machine.git
   cd migration-machine
   ./migrate audit                   # add --root ~/clients for code outside the usual folders
   ```

   Capture carries the work in your git repositories (see "Your code" below), but a push is still the safest copy: commit and push what you can, move the secret-looking files it names into your password manager or into `secrets-extra-paths.txt` (see below), and run it again until it is quiet. Exit code 0 means nothing is at risk; 3 means there are findings.
3. Capture. Each capture replaces `payload/` and `manifest/` as a whole, so the folder always matches this Mac as it is now:

   ```bash
   ./migrate --data ~/Sync/migration capture
   ```

4. Set a strong passphrase for the encrypted secrets bundle when prompted, and store it in your password manager. Losing it makes the bundle unrecoverable.
5. Write down the **fingerprint** capture prints (`Fingerprint: 3fa9c2d1e07b44aa`). It is how you will know on the new Mac that the folder is the one you made and nobody changed it on the way.
6. Read the end of capture's output. It names every file it withheld because it looked like a credential, every optional thing that was skipped, and exits 3 if anything needs a decision. The full report is in `~/Sync/migration/manifest/capture-report.txt`. If uploads need review, check Finder and your sync apps. A verified transfer does not prove that files excluded from it finished uploading.
7. Prove the capture, including that your passphrase really opens the bundle:

   ```bash
   ./migrate --data ~/Sync/migration verify --secrets
   ```

8. Let your transport (cloud sync, drive) finish copying `~/Sync/migration`.

Extra files: list one path per line (`~/...`, or an absolute path inside your home folder) in `~/Sync/migration/capture-extra-paths.txt` to add plain files to the capture, or in `secrets-extra-paths.txt` to put them in the encrypted bundle. Paths outside your home folder, or containing `..`, are refused. Both files live in the data folder, so copy them into a fresh one.

Your code: capture looks for git repositories in `~/code`, `~/src`, `~/dev`, `~/projects`, `~/work`, `~/Developer`, `~/repos`, `~/git`, `~/GitHub`, `~/workspace` and `~/Documents/GitHub`. When none of those exist it searches your whole home folder, except hidden folders (those repositories belong to tools, like editor plugins). List other folders, one per line, in `~/Sync/migration/repo-roots.txt`. On the new Mac each repository is cloned again from the remote its branch tracks (else `origin`), so only what that remote lacks travels, in the encrypted bundle:

- commits on no remote, branches, tags, notes (and any other ref of its own, but not remote-tracking ones) and stashes, with the Git LFS file contents they (and your staged files) point at;
- staged and unstaged changes (a submodule moved to another commit, once staged, too), deleted files and untracked files, with their permissions;
- git-ignored files that look like secrets (`.env`, keys), but not other git-ignored files such as build output, `node_modules` or caches;
- `.git/config`, and what is in `.git/hooks` (helper files in folders of their own too, but not git's `*.sample` hooks) and `.git/info`.

Git LFS files come back as small pointer files: install git-lfs and run `git lfs pull` in the repository to get their contents (the ones that traveled are already in it, the rest come from the remote).

To know what a remote lacks, capture asks it what it has now (a fetch into a temporary folder; your repositories are not changed), so a branch that was merged and deleted there still travels. A repository with no remote, or whose remote cannot be reached or wants a password, travels whole, and on the new Mac that history rebuilds it even if the remote is out of reach. If a remote's history might be rewritten (force-pushed) before you restore, or the new Mac will not be able to reach it, capture with `CAPTURE_REPOS_FULL=1 ./migrate capture` to carry whole histories. `CAPTURE_REPOS=0` carries no repositories, and `CAPTURE_REPOS_DEPTH` (default 5) sets how deep the search goes.

A repository in the middle of a merge, rebase, cherry-pick, revert or bisect is not carried: git keeps that in files a new clone does not have, so on the new Mac a merge would lose its second parent. Capture names it and says how to finish or stop it; do that, then run capture again.

A repository whose git folder is kept apart (`git init --separate-git-dir`, so its `.git` is a file) is carried like any other, and comes back with that folder inside it, as `.git`. Linked worktrees and submodules are not carried on their own: a worktree's branches travel with the repository it belongs to, and `git submodule update --init` in the parent brings a submodule back from its own remote. Their uncommitted changes, and a submodule's unpushed commits, stay behind, and so does a bare repository: push them first.

## 2. On the NEW Mac

1. Clone the repo. Check the folder is complete and is the capture you noted:

   ```bash
   git clone https://github.com/callmesukhi/migration-machine.git
   cd migration-machine
   ./migrate --data ~/Sync/migration verify --fingerprint 3fa9c2d1e07b44aa
   ```

   `verify` refuses a folder that is still syncing, has files missing or changed, or whose fingerprint differs. A missing `SHA256SUMS` (a capture from an older version) only warns.
2. Look before you leap. `--plan` lists files to add (`NEW`), local versions to keep (`KEEP`) and preferences to import. It does not open the encrypted bundle. Add `--diff` to compare text files (anything that looks like a credential is hidden):

   ```bash
   ./migrate --data ~/Sync/migration restore --plan --diff
   ```

   **What `KEEP` means for apps:** Capture records app names, bundle IDs and versions in comments beside matching Brewfile entries. It uses Homebrew's Caskroom metadata for casks and the displayed Brewfile name for App Store apps with receipts. The new Mac checks `/Applications`, `~/Applications` and their immediate subfolders. A matching ID keeps even a renamed app. If the old Mac has a newer numeric version, the tool tells you rather than upgrading it. Preferences are still restored separately.

   `receive --install`, restore, provision and doctor use a temporary filtered list. If the same name has a different ID, or only part of a multi-app cask is present, review the conflict before retrying. Older captures, unmatched entries and custom Brewfiles without identity comments rely on Homebrew's own checks with `--no-upgrade`. This is not a block on dependency upgrades required by Homebrew.

3. Restore. Whatever it replaces is copied to `~/.migration-machine-state/restores/<run>/backup` first, and the run can be undone:

   `--yes` skips confirmations, not conflict checks. To replace ordinary files deliberately, preview with `migrate restore --only dotfiles --replace-existing --plan --diff`, then remove `--plan --diff` to apply. `CHG` marks replacements. Without `--only`, the flag applies across phases. Selected files and the protected Alfred, Hammerspoon and espanso folders always keep existing files. If a regular encrypted file conflicts, restore warns and does not mark the bundle fully restored. Check the `KEEP` lines before retrying.

   If your short username changed, add `--rewrite-home /Users/oldname` to both
   preview and restore. `PATH` lines name the files adjusted. Only missing,
   recognized text settings up to 4 MiB are eligible: common shell startup
   files, Git, Vim, tmux, WezTerm, Neovim, Helix, Starship and VS Code-family
   settings. Not binary files, links, existing files or arbitrary documents.
   Encrypted files can only be reported after unlocking. The original capture
   stays unchanged and undo checks the final file contents.

   For captured app and macOS preferences, matching keys take the old Mac's value. Keys only on the new Mac stay, even inside nested dictionaries. Lists are one value, not combined. Quit the apps first. Merging existing preferences requires Python 3 (included with the Command Line Tools). If a merge fails, restore leaves that domain alone and reports the error.

   ```bash
   ./migrate --data ~/Sync/migration restore            # asks before each phase
   ./migrate --data ~/Sync/migration restore --yes      # or all at once
   ```

   The last phase, `repos`, clones your repositories, so the new Mac needs a network connection and access to your remotes. It runs after the secrets phase, so SSH remotes use the keys that phase restored; for HTTPS remotes, sign in first (`gh auth login`). Each repository is rebuilt beside its folder and moved into place only when it is complete, then checked against the old Mac's state. One that is already there is left alone; if it has the old Mac's work but not its hooks, `.git/info` files, `.git/config` settings or the Git LFS contents only the old Mac had (a copy you cloned by hand, say), restore says so, and moving it aside before running restore again gets them.

   To use a manifest instead (packages, dotfiles repo, macOS settings, Touch ID for sudo, `/etc/hosts` entries), copy and edit one, then:

   ```bash
   cp manifests/example-homebrew.json manifests/local-mymac.json
   $EDITOR manifests/local-mymac.json     # set dotfilesRepo, etc.
   ./migrate --data ~/Sync/migration provision -m local-mymac --dry-run
   ./migrate --data ~/Sync/migration bootstrap -m local-mymac   # installs Xcode CLT first on a bare Mac
   ```

   The steps that need your password (Command Line Tools, Homebrew or MacPorts, Touch ID for sudo, `/etc/hosts` entries) run first, together. You see the list of what each will change, installer packages are checked, and then you type your password once. When they finish the password is forgotten, and the rest of the run goes on without admin rights. To see them on their own first:

   ```bash
   ./migrate admin                              # each admin step and whether it is done; asks nothing
   ./migrate admin --plan hosts touchid-sudo    # what would run as root; changes nothing
   ./migrate admin hosts touchid-sudo           # do them: one password, forgotten at the end
   ```

   `provision --no-admin` skips them and runs everything else.

4. Open a fresh terminal so the new shell and Homebrew environment load.
5. **Check the result** instead of assuming it:

   ```bash
   ./migrate doctor                # packages, dotfiles, toolchains, key permissions, your shell
   ./migrate doctor --online       # also test your GitHub SSH login
   ```

   `doctor` exits 0 when this Mac matches the capture, 3 when it works but needs a look, 1 when something is wrong (for example a private key that other users can read).
6. **Finish what only you can do.** Apple lets only you turn app permissions back on and sign in again, so no script can. `finish` takes you through each one the old Mac had:

   ```bash
   ./migrate finish                # one item at a time: Enter = do it, s = skip, q = stop for now
   ./migrate finish --list         # just the list, and what is done
   ```

   For an app permission it opens the right page of System Settings (Full Disk Access, Accessibility, Screen Recording, Input Monitoring); for a sign-in it runs the tool's own login (`gh auth login`, `aws sso login`, `docker login`). It shows each command before it runs it, then checks that it worked. For a GitHub CLI sign-in that means asking GitHub whether the saved sign-in still works, since a token can expire (`--offline` skips that, and `doctor` asks only with `--online`). iCloud and the App Store are on the list too. What finish cannot check itself, it asks you about. An app that is not installed yet waits for it. Stop whenever you like: running `finish` again picks up where you left off, and `doctor` shows the same items. At the end it saves a report of what moved, what you skipped and what is still to do (`~/.migration-machine-state/finish-report.txt`). After you turn on Full Disk Access for your terminal, open a new terminal window so finish can see it.
7. Changed your mind about a restore? `./migrate undo --list` shows every run, `--dry-run` shows what undoing would do, `./migrate undo` rolls back the newest one. A file you edited after the restore (its content or its permissions) is kept unless you add `--force` (your version is saved first). A restored repository is never deleted: undo moves it to that run's `undone-repos/` folder, and keeps one you changed since unless you add `--force`. Undo reverses files, preferences and repositories, not the Homebrew packages, editor extensions or language versions the restore installed. It also reverses admin runs: `/etc/hosts` and `/etc/pam.d` go back to the backup taken before the change (it asks for your password once for that), but the Command Line Tools, Homebrew, MacPorts and swiftDialog stay installed.

Run from a Terminal, not a pure GUI launch: secrets restore prompts for the passphrase and the admin steps ask for your password.

## 3. The manual checklist (what finish does not cover)

`migrate finish` covers Full Disk Access, Accessibility, Screen Recording and Input Monitoring for each app the old Mac allowed, the GitHub CLI, AWS SSO and Docker sign-ins, iCloud and the App Store. These are still yours:

- [ ] Automation and other permissions (Camera, Microphone, Files and Folders): macOS asks again the first time an app needs one. Say yes to the apps you trust.
- [ ] Sign back into apps (Slack, 1Password, browsers, Spotify, Zoom). Preferences restore; sessions do not.
- [ ] Re-enter license keys for paid, non-subscription apps.
- [ ] Keychain. Use iCloud Keychain or Apple Migration Assistant for local-only items. `migrate finish` prompts you to confirm the result. The tool never replaces the login keychain.
- [ ] Personal public certificates. On an unmanaged Mac, `./migrate certificate --export "Personal certificate name"` requires one matching login certificate and writes a public DER file under `~/Certificates` without overwriting an existing file. Compare its SHA-256 fingerprint in Keychain Access before selecting it for transfer. Review import manually. No private key or trust setting is exported. A public certificate alone cannot sign or authenticate. Ask IT to reissue managed and hardware-bound identities.
- [ ] Browser profiles. Home mode brings supported bookmarks and portable Chromium settings, not active sessions. `migrate finish` prompts you to check each profile. If an existing bookmark file was kept, use the old browser's HTML bookmark export and import it on the new Mac. Use browser sync for extensions, tabs and history.
- [ ] Check the personal files in your preview. Handle excluded libraries, Mail, Messages and other unsupported app data separately.
- [ ] Verify keys: `ssh-add -l` and a test `git fetch`; `gpg --list-secret-keys`.

## Troubleshooting

- Every command exits `0` (clean), `1` (failed), `2` (bad usage or refused as unsafe) or `3` (finished with warnings or findings). Read the `WARN:` and `ERROR:` lines; exit 3 is not a failure, but it is not "nothing to see" either.
- `restore` or `provision` says the data folder is incomplete or changed: the sync has not finished, or something was edited after capture. Wait for the sync, run `migrate verify` to see which files differ, and re-copy the folder. Re-capture if the old Mac's folder is itself wrong. `--skip-verify` exists, but it removes the protection.
- A file you expected is missing from capture: check `manifest/capture-report.txt` and the capture log for a `WARN`. Usual causes are Full Disk Access not granted (grant it and re-run), or the file looked like a credential and was withheld (it is in the encrypted bundle, or named in the report).
- Capture says the Brewfile came from a fallback: Homebrew refused `brew bundle dump` (it did once with `--describe`), so capture built the list from `brew leaves` and `brew list --cask` and exits 3 so you notice. If even that fails the report says `package list NOT captured` and capture exits 1.
- `restore`, `verify` or `doctor` says the capture could not build the encrypted secrets bundle: the keys and credential files capture found are not in the data folder, and restoring cannot bring them back. On the old Mac, run capture again and fix what `manifest/capture-report.txt` reports (often a passphrase that was not confirmed, or hdiutil failing), then copy the data folder again. A bundle an earlier capture left in the folder is not used: capture moves it to `~/.migration-machine-state/earlier-bundles/` on the old Mac.
- `send` cannot find the new Mac: check `receive` is still running and says `Waiting for the old Mac`, and that both Macs are on the same network. Guest and office Wi-Fi often block Macs from seeing each other; join them with a Thunderbolt or USB-C cable instead (System Settings > Network shows a Thunderbolt Bridge). Then type the address the new Mac printed: `./migrate send --to 192.168.1.20:51234`. On a network where you do not want the new Mac announced at all, use `./migrate receive --no-bonjour` and always pass `--to`.
- macOS asks whether `mm-link` may accept incoming connections: allow it on the new Mac. It listens only while `receive` runs.
- The codes do not match: each Mac shows its own code; type the code from the **other** Mac's screen. After three wrong tries nothing is sent. If you typed them right, another device answered: stop both and run them again.
- `receive` says the data folder already exists: it never writes into a folder that already holds something. Move it away, or choose another with `--data`. A `<folder>.incoming` next to it is an earlier, unfinished transfer; running `receive` for the same folder continues it.
- `send` or `receive` says Go is needed: a `git clone` builds the helper on first use, which needs Go 1.25 or newer (`brew install go`). A release download already includes it.
- The new Mac says it needs more free space: it checks before writing anything. Free some space and run both commands again.
- `send` says a file changed after it was listed or while it was being sent: something wrote into the data folder during the transfer. Close whatever did and run `send` again.
- `receive` says two names would be the same file on this Mac: the old Mac's disk is case-sensitive and holds two names that differ only in upper and lower case (`Foo` and `foo`), and the new Mac's disk keeps only one. Nothing was overwritten. Rename or remove one of them on the old Mac, then capture and send again.
- `send` exits 3 and says the new Mac did not confirm: everything was sent, but the last message was lost. Look at the new Mac: if it says `Done` and went on to check the folder, the move worked. To be sure, run `./migrate verify --fingerprint <the fingerprint send printed>` there.
- `defaults import` failed for an app: install the app first, then `./migrate restore --only apps`.
- An app ignored its restored prefs: it was running during import and overwrote them on quit. Quit it and restore again.
- MacPorts step stops: set `config.macportsPkgUrl` to the `.pkg` for your macOS version (from https://www.macports.org/install.php), or run `./migrate admin --macports-pkg URL macports`.
- An admin step says it refused an installer package: Apple did not confirm that the expected developer signed it, or Gatekeeper rejected it. Nothing was installed and no password was asked. Do not work around it: check the URL (a mirror or an old link), and download the package again from the project's own site.
- `provision` stops before any step with "A required step cannot be done": an admin step that a required step needs is blocked (the line above says why, for example no MacPorts URL, or a bad line in `manifest/hosts.txt` or the port list). Nothing was changed. Fix it, or make the step optional, and run again. `--dry-run` shows the same thing and exits 3.
- A step says "not done ... To try again: migrate admin STEP": its admin step did not finish in the batch (a wrong password, Ctrl-C, or an installer failure, shown above). Run the command it names, then `provision` again.
- `sudo` asks for your password again during `brew bundle`: a cask that installs a `.pkg` asks for it itself. That prompt is Homebrew's, not this tool's.
- `finish` says it cannot read this Mac's permission list yet: your terminal does not have Full Disk Access, so finish cannot check the permissions itself and takes your word for each one. Turn it on (it is usually the first item), open a new terminal window, and run `finish` again: what it finds then wins over what you said. On the old Mac the same thing means capture could not list the permissions; finish then sends you to Privacy & Security to check them yourself.
- `finish` says `manifest/finish-list.tsv` changed after the capture: the list is not the one capture wrote, so finish runs nothing from it. Run `migrate verify` to see what else changed, and capture again on the old Mac if you did not change it yourself.
- `doctor` says `/etc/hosts` is missing entries from the old Mac: run `./migrate admin hosts`.
- `undo` keeps `/etc/hosts` or a `/etc/pam.d` file: it changed after the admin run (by you or another tool). `./migrate undo --force RUN_ID` puts the backup back anyway, after saving the current file in that run's `undo-overwritten/` folder.
- VS Code extensions did not install: enable the `code` CLI in VS Code (Shell Command: Install 'code' command in PATH), then `./migrate restore --only editors`.
- `doctor` says node, python or ruby versions are still to install: install nvm, pyenv or rbenv (`brew install nvm`), then `./migrate restore --only toolchains`. Versions that are already installed are skipped.
- `audit` says it could not search everywhere (exit 1): a code folder, or one inside it, could not be read, so a repository there was not checked. Fix the permissions it names, or give your terminal Full Disk Access (System Settings > Privacy & Security), and run audit again before you wipe the Mac. A `--root` that is not a folder is reported the same way.
- `restore` could not clone a repository: the new Mac could not reach its remote, or is not signed in to it. Check the network, run `ssh -T git@github.com` (or `gh auth login` for HTTPS remotes), then `./migrate restore --only repos`. Repositories already restored are left as they are, and a failed one leaves nothing half-built behind. A repository whose whole history was carried is rebuilt from it instead, and one with no commit yet is created without its remote; run `git fetch` in it once the remote can be reached.
- `restore` says a remote no longer has commits that the carried work builds on: that remote's history was rewritten (a force push) after the capture. On the old Mac, run `CAPTURE_REPOS_FULL=1 ./migrate capture`, which carries whole histories, and copy or send the folder again.
- `capture` says a repository could not be captured because it is in the middle of a merge (or a rebase, cherry-pick, revert or bisect): finish it or stop it with the command capture names, then run capture again.
- `doctor` says a repository was restored, but not exactly as on the old Mac: restore warned about it when it rebuilt it, and named what differed. Compare it with the old Mac; the work capture carried for it is in the encrypted bundle.
- `restore` left a repository alone: something else is in its place (a file, a different clone, or a folder holding a file that differs). Move it aside and run `./migrate restore --only repos`.
- `undo` keeps a repository: it changed after the restore (a commit, an edit, a new file). `./migrate undo --force RUN_ID` moves it to that run's `undone-repos/` folder anyway, with your changes in it.
- `undo` keeps a file: it no longer matches what the restore wrote (its content or its permissions), so you edited it (or a later restore changed it). Look at it; `./migrate undo --force RUN_ID` replaces it and saves your version in that run's `undo-overwritten/` folder. Files the first undo already put back are left as they are, with any change you made since.
- `undo` keeps a preference domain: a later restore imported it too, so putting this run's older backup back would throw that run's settings away. Undo the later run first (`./migrate undo --all` goes newest first), or `--force` replaces it after exporting the current settings to `undo-overwritten/.defaults/`.
