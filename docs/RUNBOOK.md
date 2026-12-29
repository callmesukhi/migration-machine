# Migration runbook

The end-to-end procedure, plus the parts no script can do for you. Read the manual checklist before you start; it is the difference between a smooth first day and a week of "why is this broken".

## 1. On the OLD Mac

1. Give your terminal Full Disk Access (System Settings > Privacy & Security > Full Disk Access). Some files (Safari bookmarks, protected folders) are unreadable otherwise and will silently skip.
2. Clone the repo and **audit** first. It changes nothing; it lists work that exists only on this Mac and that a capture cannot save:

   ```bash
   git clone https://github.com/callmesukhi/migration-machine.git
   cd migration-machine
   ./migrate audit                   # add --root ~/clients for code outside the usual folders
   ```

   Commit and push (or `git bundle`) what it lists, move the secret-looking files it names into your password manager or into `secrets-extra-paths.txt` (see below), and run it again until it is quiet. Exit code 0 means nothing is at risk; 3 means there are findings.
3. Capture into a **fresh** data folder (an old one keeps files from earlier captures):

   ```bash
   ./migrate --data ~/Sync/migration capture
   ```

4. Set a strong passphrase for the encrypted secrets bundle when prompted, and store it in your password manager. Losing it makes the bundle unrecoverable.
5. Write down the **fingerprint** capture prints (`Fingerprint: 3fa9c2d1e07b44aa`). It is how you will know on the new Mac that the folder is the one you made and nobody changed it on the way.
6. Read the end of capture's output. It names every file it withheld because it looked like a credential, every optional thing that was skipped, and exits 3 if anything needs a decision. The full report is in `~/Sync/migration/manifest/capture-report.txt`.
7. Prove the capture, including that your passphrase really opens the bundle:

   ```bash
   ./migrate --data ~/Sync/migration verify --secrets
   ```

8. Let your transport (cloud sync, drive) finish copying `~/Sync/migration`.

Extra files: list one path per line (`~/...`, or an absolute path inside your home folder) in `~/Sync/migration/capture-extra-paths.txt` to add plain files to the capture, or in `secrets-extra-paths.txt` to put them in the encrypted bundle. Paths outside your home folder, or containing `..`, are refused. Both files live in the data folder, so copy them into a fresh one.

## 2. On the NEW Mac

1. Clone the repo. Check the folder is complete and is the capture you noted:

   ```bash
   git clone https://github.com/callmesukhi/migration-machine.git
   cd migration-machine
   ./migrate --data ~/Sync/migration verify --fingerprint 3fa9c2d1e07b44aa
   ```

   `verify` refuses a folder that is still syncing, has files missing or changed, or whose fingerprint differs. A missing `SHA256SUMS` (a capture from an older version) only warns.
2. Look before you leap. `--plan` lists every file it would add (`NEW`) or change (`CHG`) and every preference domain it would import, and changes nothing. Add `--diff` to see the text changes (anything that looks like a credential is hidden):

   ```bash
   ./migrate --data ~/Sync/migration restore --plan --diff
   ```

3. Restore. Whatever it replaces is copied to `~/.migration-machine-state/restores/<run>/backup` first, and the run can be undone:

   ```bash
   ./migrate --data ~/Sync/migration restore            # asks before each phase
   ./migrate --data ~/Sync/migration restore --yes      # or all at once
   ```

   To use a manifest instead (packages, dotfiles repo, macOS settings, TouchID for sudo), copy and edit one, then:

   ```bash
   cp manifests/example-homebrew.json manifests/local-mymac.json
   $EDITOR manifests/local-mymac.json     # set dotfilesRepo, etc.
   ./migrate --data ~/Sync/migration provision -m local-mymac --dry-run
   ./migrate --data ~/Sync/migration bootstrap -m local-mymac   # installs Xcode CLT first on a bare Mac
   ```

4. Open a fresh terminal so the new shell and Homebrew environment load.
5. **Check the result** instead of assuming it:

   ```bash
   ./migrate doctor                # packages, dotfiles, toolchains, key permissions, your shell
   ./migrate doctor --online       # also test your GitHub SSH login
   ```

   `doctor` exits 0 when this Mac matches the capture, 3 when it works but needs a look, 1 when something is wrong (for example a private key that other users can read).
6. Changed your mind about a restore? `./migrate undo --list` shows every run, `--dry-run` shows what undoing would do, `./migrate undo` rolls back the newest one. A file you edited after the restore (its content or its permissions) is kept unless you add `--force` (your version is saved first). Undo reverses files and preferences, not the Homebrew packages, editor extensions or language versions the restore installed.

Run from a Terminal, not a pure GUI launch: secrets restore prompts for the passphrase and several steps use `sudo`.

## 3. The manual checklist (no script does these)

- [ ] Re-grant per-app permissions: Full Disk Access, Accessibility, Screen Recording, Input Monitoring, Automation. These live in macOS's TCC database and are deliberately not transferable. Window managers, launchers, clipboard tools, and screen recorders will each need this.
- [ ] Sign back into apps (Slack, 1Password, browsers, Spotify, Zoom). Preferences restore; sessions do not.
- [ ] Re-enter license keys for paid, non-subscription apps.
- [ ] Keychain. Passwords, Wi-Fi, and certificates do not move with these scripts. Turn on iCloud Keychain on both Macs and let it sync, or export specific items from Keychain Access. Much of "why is this not working" traces back to a missing Keychain entry.
- [ ] Browser profiles. Sign into your browser account to restore extensions and history; the captured bookmarks are a safety net, not the primary path.
- [ ] Your data: Documents, Photos, Mail, Messages, large repos. This tool is config only. Move data separately.
- [ ] Verify keys: `ssh-add -l` and a test `git fetch`; `gpg --list-secret-keys`.

## Troubleshooting

- Every command exits `0` (clean), `1` (failed), `2` (bad usage or refused as unsafe) or `3` (finished with warnings or findings). Read the `WARN:` and `ERROR:` lines; exit 3 is not a failure, but it is not "nothing to see" either.
- `restore` or `provision` says the data folder is incomplete or changed: the sync has not finished, or something was edited after capture. Wait for the sync, run `migrate verify` to see which files differ, and re-copy the folder. Re-capture if the old Mac's folder is itself wrong. `--skip-verify` exists, but it removes the protection.
- A file you expected is missing from capture: check `manifest/capture-report.txt` and the capture log for a `WARN`. Usual causes are Full Disk Access not granted (grant it and re-run), or the file looked like a credential and was withheld (it is in the encrypted bundle, or named in the report).
- Capture says the Brewfile came from a fallback: Homebrew refused `brew bundle dump` (it did once with `--describe`), so capture built the list from `brew leaves` and `brew list --cask` and exits 3 so you notice. If even that fails the report says `package list NOT captured` and capture exits 1.
- `restore`, `verify` or `doctor` says the capture could not build the encrypted secrets bundle: the keys and credential files capture found are not in the data folder, and restoring cannot bring them back. On the old Mac, run capture again and fix what `manifest/capture-report.txt` reports (often a passphrase that was not confirmed, or hdiutil failing), then copy the data folder again. A bundle an earlier capture left in the folder is not used: capture moves it to `~/.migration-machine-state/earlier-bundles/` on the old Mac.
- `defaults import` failed for an app: install the app first, then `./migrate restore --only apps`.
- An app ignored its restored prefs: it was running during import and overwrote them on quit. Quit it and restore again.
- MacPorts step stops: set `config.macportsPkgUrl` to the `.pkg` for your macOS version.
- VS Code extensions did not install: enable the `code` CLI in VS Code (Shell Command: Install 'code' command in PATH), then `./migrate restore --only editors`.
- `doctor` says node, python or ruby versions are still to install: install nvm, pyenv or rbenv (`brew install nvm`), then `./migrate restore --only toolchains`. Versions that are already installed are skipped.
- `audit` says it could not search everywhere (exit 1): a code folder, or one inside it, could not be read, so a repository there was not checked. Fix the permissions it names, or give your terminal Full Disk Access (System Settings > Privacy & Security), and run audit again before you wipe the Mac. A `--root` that is not a folder is reported the same way.
- `undo` keeps a file: it no longer matches what the restore wrote (its content or its permissions), so you edited it (or a later restore changed it). Look at it; `./migrate undo --force RUN_ID` replaces it and saves your version in that run's `undo-overwritten/` folder. Files the first undo already put back are left as they are, with any change you made since.
- `undo` keeps a preference domain: a later restore imported it too, so putting this run's older backup back would throw that run's settings away. Undo the later run first (`./migrate undo --all` goes newest first), or `--force` replaces it after exporting the current settings to `undo-overwritten/.defaults/`.
