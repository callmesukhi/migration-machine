<p align="center">
  <img src=".github/banner.png" alt="migration-machine — move your whole Mac setup without Migration Assistant" width="820">
</p>

<p align="center">
  <a href="https://github.com/callmesukhi/migration-machine/actions/workflows/ci.yml"><img src="https://github.com/callmesukhi/migration-machine/actions/workflows/ci.yml/badge.svg" alt="ci status"></a>
  <a href="https://github.com/callmesukhi/migration-machine/actions/workflows/site.yml"><img src="https://github.com/callmesukhi/migration-machine/actions/workflows/site.yml/badge.svg" alt="site validation status"></a>
  <a href="https://github.com/callmesukhi/migration-machine/actions/workflows/pages.yml"><img src="https://github.com/callmesukhi/migration-machine/actions/workflows/pages.yml/badge.svg" alt="pages deploy status"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-3fd17c" alt="license: MIT"></a>
</p>

# migration-machine

Move your whole Mac setup to a new machine without Migration Assistant or Time Machine. Capture your config on the old Mac, send it straight to the new Mac over your network (or carry one folder across), and provision the new Mac from a manifest you control.

It is a small, dependency-light, manifest-driven engine with modular step scripts. You decide what runs by editing JSON, not by hacking the engine.

## Guided setup (fastest)

One command, then a clickable, step-by-step UI. No `git clone`, no flags to learn:

```bash
curl -fsSL https://migration-machine.callmesukhi.com/install.sh | bash
```

Or, if you use [Homebrew](https://brew.sh):

```bash
brew install callmesukhi/tap/migration-machine
migrate wizard
```

This downloads migration-machine and launches a guided setup powered by [swiftDialog](https://github.com/swiftDialog/swiftDialog). It walks you through backing up your old Mac or setting up the new one: on the backup path, it confirms and then starts `migrate capture` without a dry-run preview; on the new-Mac setup path, it helps build your manifest and previews each provisioning step as a dry run before anything changes. Already cloned the repo? Just run `./migrate wizard`.

Prefer to read the installer before piping it to a shell (a good habit):

```bash
curl -fsSL https://migration-machine.callmesukhi.com/install.sh -o install.sh
less install.sh
bash install.sh
```

The installer downloads a **pinned release** (not the moving `main` branch) and checks it against a built-in sha256 before extracting or running anything. If the download doesn't match, nothing is installed. To install something else, set `MIGRATION_MACHINE_REF` (a tag, branch, or commit); add `MIGRATION_MACHINE_SHA256` to keep the check, otherwise the installer warns that the download is unverified.

The hands-on path below is unchanged for anyone who would rather drive it from the command line.

## Status &amp; testing

Early (`0.1.x`). Use it with eyes open.

What is tested, on every push and pull request, on Linux and on real macOS (Apple silicon and Intel, with the system bash 3.2 that Macs actually ship):

- `tests/run.sh`: the engine's control flow (manifest parsing, validation skip/confirm, dry-run, `--only`, optional vs. required failure, abort), the manifest safety checks (step scripts can't escape the install folder, bad config keys are rejected, manifests from outside the install or data folder need `--trust`), the installer's checksum verification, and that the `osascript` JSON parser used on a bare Mac gives the same result as the `python3` one.
- `link/` (`go test -race ./...`): the helper behind `migrate scan`, `send` and `receive`. For scan: the rules, sizes that add up exactly, cloud folders never opened, links, unreadable folders and your choices. For the transfer: pairing codes, a middleman relaying the pairing, tampered and replayed records, a dropped connection resuming where it stopped, a file changed mid-send, and the receiver refusing anything that does not match the capture.
- `tests/lifecycle.sh`: the whole data path in throwaway home folders. `scan` (it changes nothing, and records only valid choices), capture, restore, `verify`, `audit`, `doctor` and `undo`, including the failure cases (Homebrew dropping a flag, a wrong passphrase, a tampered or half-synced data folder, Ctrl-C at the passphrase prompt, a file edited after restore, and two "Macs" sending a capture to each other over localhost, with right and wrong codes, and installing the Brewfile while the files arrive). On macOS it uses the real `hdiutil` to encrypt, mount and open the secrets bundle. Homebrew, `defaults`, `code`, `pyenv` and `crontab` are fakes, so the suite can never touch your real Mac's packages or preferences.
- The admin steps (the ones that need your password) run in the same suite against a fake system folder, with a fake `sudo` that refuses any file outside the sandbox: one password per batch and forgotten afterwards, an installer package with the wrong signer refused before the password is asked, backups of `/etc/hosts` and `/etc/pam.d`, and `migrate undo` putting them back byte for byte. `tests/run.sh` also fails if any file other than `lib/admin.sh` calls `sudo`.

What is NOT yet verified: a real package install, the Xcode CLT install, MacPorts, the `pam_tid` sudo edit, the `/etc/hosts` edit and the swiftDialog UI have not been exercised end to end with a real `sudo`. `tests/e2e-macos.sh` runs capture, verify, restore, doctor and undo with the real Homebrew and `defaults` on macOS CI runners (`.github/workflows/e2e.yml`); it is new, so treat a green run as a first data point, not a guarantee. Always run `migrate restore --plan` or `--dry-run` first, and treat your first real run as a rehearsal on a spare Mac or VM.

Tested on (verified end to end):

| macOS | Chip | Package manager | By |
| --- | --- | --- | --- |
| _none yet_ | | | |

If you run it for real, a PR adding a row here is the most valuable contribution you can make.

## What it does

- **Maps** the old Mac, read-only: `migrate scan` labels your home folders and apps and remembers your choices. It skips cloud-managed folders, checks available iCloud upload metadata and flags sync status it cannot verify. See [docs/SCAN.md](docs/SCAN.md).
- **Audits** the old Mac, read-only: work that exists only there (uncommitted changes, unpushed commits including ones only a detached HEAD or a local tag keeps, repositories with no remote, stashes, secret-looking files that git ignores), and what no capture saves: hand-installed apps, launch agents, crontab and Docker volumes.
- **Captures** dotfiles, `~/.config`, a Homebrew `Brewfile`, editor settings and extensions, language toolchains (node, python, ruby, global packages), app preference plists, macOS system defaults, and browser bookmarks. Secrets (SSH/GPG keys, tokens, and any dotfile that holds a credential) go into an AES-256 encrypted disk image, never plaintext.
- **Moves your code.** Each git repository in your code folders is cloned again on the new Mac from its remote, then gets back what only the old Mac had: commits on no remote, branches, tags, notes and other refs of its own, stashes, staged and unstaged changes, untracked files, git-ignored secret files such as `.env`, hooks (with their helper files) and `.git/info`. That work travels in the encrypted bundle. Restore checks that each repository matches the old Mac exactly, and `undo` moves a restored repository aside instead of deleting it.
- **Verifies** the data folder before you trust it: complete, unchanged (`SHA256SUMS` plus a short fingerprint you note down), bundle encrypted, no plaintext credentials.
- **Restores** missing files and keeps existing ones, even with `--yes`. Preview conflicts with `restore --plan --diff`. Preference imports merge settings separately.
- **Checks the result** with `doctor` instead of trusting that "it finished" means "it works".
- **Walks you through the rest.** Apple lets only you turn app permissions back on and sign in again. `migrate finish` lists exactly what the old Mac had (Full Disk Access, Accessibility, Screen Recording and Input Monitoring per app, GitHub CLI, AWS SSO and Docker sign-ins kept in the Keychain, iCloud, the App Store), opens the right System Settings page or runs the sign-in command, checks that it worked, and saves a final report.
- **Undoes** a restore from its journal (`migrate undo`).
- Provisions a fresh Mac: Xcode Command Line Tools, a package manager (Homebrew or MacPorts), your packages, your dotfiles repo, macOS settings, captured app config, Touch ID for sudo and the old Mac's own `/etc/hosts` entries; each step runs only if it is not already satisfied, with progress in swiftDialog when a GUI session exists and a clean CLI list otherwise.
- **Installs while it copies.** With `migrate receive --install`, the new Mac sets up the Command Line Tools, Homebrew and missing Brewfile entries while the rest of the data folder is still arriving. When capture identified an app by its bundle ID, a matching copy stays put even if you renamed it.
- **Asks for your password once, and forgets it.** The steps that need admin rights run first, together: they are listed, installer packages are checked, then you type your password one time. When they finish the password is forgotten (`sudo -k`). A system file is backed up before it changes, and `migrate undo` puts it back.

## A safe migration, start to finish

Both Macs on the same Wi-Fi (or joined by a Thunderbolt or USB-C cable):

```bash
# OLD Mac: see everything this Mac has, and decide what moves
./migrate scan
# Use ./migrate scan --all to see local app storage and selectable templates, presets and themes.
# Optional: ./migrate scan --move ~/Clients --skip ~/Clients/archive
# Review just your selected files and sizes: ./migrate scan --preview
# Saved file choices apply to the next capture or send. Reset with ./migrate scan --reset all.
# For broader coverage, review ./migrate scan --preview --home and use ./migrate send --home below.

# OLD Mac: find what a capture would miss, and fix it first
./migrate audit

# NEW Mac: start listening
./migrate receive

# OLD Mac: capture, check, and send. Both Macs show a 6-digit code;
# type each Mac's code into the other one.
./migrate send

# NEW Mac: receive already checked the data and showed the plan
./migrate restore                                # keeps existing files, merges preferences
./migrate doctor                                 # does the machine match the capture?
./migrate finish                                 # the permissions and sign-ins only you can do
./migrate undo --dry-run                         # changed your mind? see what undo would do
```

No shared network? Carry the folder instead:

```bash
# OLD Mac
./migrate --data /Volumes/USB/migration capture         # note the "Fingerprint:" it prints
./migrate --data /Volumes/USB/migration verify --secrets  # does the passphrase really open the bundle?

# NEW Mac
./migrate --data /Volumes/USB/migration verify --fingerprint 3fa9c2d1e07b44aa   # the one you noted
./migrate --data /Volumes/USB/migration restore --plan  # look first; changes nothing
./migrate --data /Volumes/USB/migration restore
./migrate --data /Volumes/USB/migration finish          # permissions and sign-ins
```

How the transfer works and why it is safe: [docs/TRANSFER.md](docs/TRANSFER.md).

## Tool vs. data

The repo is the tool. Your captured config is data, kept in a separate directory so you can carry it between machines (a cloud-synced folder, a USB drive, whatever). Point at it with `--data DIR` or the `MIGRATION_DATA` environment variable. Default: `~/migration-data`.

```
migration-machine/        the tool (this repo)
  migrate                 entrypoint
  lib/                    engine + capture/restore implementations
  steps/                  one script per provisioning step
  manifests/              example manifests (copy + customize)
  link/                   mm-link, the helper behind scan, send and receive (Go)
  docs/                   RUNBOOK, MANIFEST schema, TRANSFER, SCAN

$MIGRATION_DATA/          your data (NOT in the repo)
  payload/  manifest/  secrets/  logs/  backups/
```

Each capture replaces `payload/` and `manifest/` as a whole, so they always match the
Mac as it is now. Do not keep your own files in them.

## Quick start

On the NEW Mac, start listening:

```bash
git clone https://github.com/callmesukhi/migration-machine.git
cd migration-machine
./migrate receive
```

On the OLD Mac, send:

```bash
git clone https://github.com/callmesukhi/migration-machine.git
cd migration-machine
./migrate send
```

The data lands in `~/migration-data` on the new Mac (choose another folder with `--data`).

Using Homebrew? Start the new Mac with `./migrate receive --install` instead. It installs the Command Line Tools, Homebrew and missing Brewfile entries while the files arrive: your password is asked once, before the Macs pair, and the Brewfile is sent first. Leave `--install` out if the old Mac used MacPorts.

Then, on the new Mac:

```bash
cp manifests/example-homebrew.json manifests/local-mymac.json   # then edit it
./migrate provision -m local-mymac --dry-run   # preview
./migrate bootstrap -m local-mymac             # do it
```

`bootstrap` installs the Command Line Tools first, then provisions. If git already works, `provision` is enough.

`scan`, `send` and `receive` use a small helper, `mm-link`. A release download includes it, built for Apple silicon and Intel. In a `git clone` it is built on first use, which needs [Go](https://go.dev) 1.25 or newer (`brew install go`). Prefer not to install Go? Use a release, or carry the folder as shown above.

## Commands

```
migrate scan [--all] [--json]                 old Mac: map your home folder and apps (read-only)
migrate scan --preview                        list explicitly selected files and total bytes without copying
migrate scan --preview --home                 review home files and filtered browser settings before sending
migrate certificate --export NAME             export one public certificate on an unmanaged Mac
migrate scan --move|--skip|--reset PATH       ...and decide what moves (--reset all forgets every choice)
migrate [--data DIR] audit [--root DIR]       old Mac: find what a capture would miss (read-only)
migrate [--data DIR] receive [--no-bonjour]   NEW Mac: wait for the old Mac and receive its data
migrate [--data DIR] receive --install        ...and install apps and tools while it arrives
migrate [--data DIR] send [--to HOST:PORT]    OLD Mac: capture, verify, and send to the new Mac
migrate [--data DIR] capture                  usual backup plus saved scan choices (OLD Mac)
migrate [--data DIR] capture --home           include supported local home files in the encrypted bundle
migrate [--data DIR] send --home              capture with home mode, verify and send
migrate --data NEW_DIR capture --selected     encrypt chosen personal files, developer settings and agent skills
migrate [--data DIR] verify [--secrets]       check the data folder is complete and untampered
migrate [--data DIR] verify --fingerprint ID  ...and that it is the capture you noted down
migrate [--data DIR] restore --plan [--diff]  NEW Mac: show what would change, change nothing
migrate [--data DIR] restore [--yes]          add missing files and keep local versions
migrate restore --rewrite-home /Users/oldname adapt home paths in supported new text settings
migrate restore --only dotfiles --replace-existing  opt in to backed-up replacements in this phase
migrate [--data DIR] restore --only PHASE     one phase: brew dotfiles config editors apps macos
                                              browser fonts extras toolchains secrets repos
migrate [--data DIR] doctor [--online]        NEW Mac: compare this machine with the capture
migrate [--data DIR] finish [--list|--reset]  NEW Mac: the permissions and sign-ins only you can do
migrate [--data DIR] finish --offline         ...without asking GitHub if a gh sign-in still works
migrate undo [--list|--dry-run|--all|--force] roll a restore or admin run back from its journal
migrate [--data DIR] provision -m MANIFEST    provision from a manifest (NEW Mac)
migrate [--data DIR] provision --list         list available manifests
migrate [--data DIR] provision -m M --dry-run preview, change nothing
migrate [--data DIR] provision -m M --only ID run a single step
migrate [--data DIR] provision -m M --no-admin skip the steps that need your password
migrate [--data DIR] bootstrap -m MANIFEST    ensure Xcode CLT, then provision
migrate [--data DIR] admin                    the steps that need your password, and which are done
migrate [--data DIR] admin --plan STEP...     what would run as root; changes nothing, asks nothing
migrate [--data DIR] admin STEP...            do them: one password, forgotten at the end
MIGRATE_UI=cli|gui|auto                       force the progress UI (default auto)
```

Exit codes, for every command: `0` everything worked, `1` something that matters failed, `2` bad usage or an unsafe input was refused, `3` finished with warnings or findings you should read. A script can rely on `0` meaning clean.

## Manifests

A manifest is a `config` object plus an ordered list of `steps`, each with a `validation` check and a `required` flag. Copy an example, point `dotfilesRepo` at your own repo, and edit the steps. Full schema in [docs/MANIFEST.md](docs/MANIFEST.md). Keep your real manifest private; `local-*.json` is gitignored.

## Security

- Secrets live in an AES-256 encrypted `.dmg`. Its safety is your passphrase. Use a strong one and store it in a password manager. The passphrase is never written to disk or put on a command line.
- Capture scans what it copies and withholds any file that holds a token, key or password from the plaintext `payload/`. Those files go into the encrypted bundle, or are named in the report if you chose no bundle.
- `SHA256SUMS` catches corruption, a half-finished sync and edits made after capture. It is **not authentication**: someone who can change the folder can change the sums too. To rule that out, write down the fingerprint that `capture` prints and pass it with `--fingerprint` on the new Mac.
- Restore keeps a backup of every file it replaces on the new Mac (`~/.migration-machine-state/restores/`), not in the data folder, so an overwritten key never lands in a cloud-synced folder. That folder is separate from the install folder (`~/.migration-machine`), so updating the tool never deletes your backups or the undo journal.
- `migrate send` encrypts everything it sends, and only to the Mac whose code you typed. Someone on the same network cannot read the data or swap it, and a Mac that did not pair cannot join. The new Mac re-checks every file against the old Mac's fingerprint before it keeps anything. Details and limits: [docs/TRANSFER.md](docs/TRANSFER.md).
- Repository work travels only inside the encrypted bundle, `.git/config` included, so a token in a remote URL stays encrypted. The plaintext list of repositories (`manifest/repos.tsv`) shows each remote without a user name or password.
- If you host the bundle anywhere fetchable, treat that URL as sensitive and expire it after use.
- Run from a Terminal: secrets restore prompts for the passphrase and the admin steps ask for your password. The GUI shows progress but collects neither.
- Only one file, `lib/admin.sh`, runs anything as root, and only from a fixed list (Command Line Tools, Homebrew, MacPorts and its ports, Touch ID for sudo, `/etc/hosts` entries, swiftDialog). A manifest or the data folder cannot add to that list: the data folder only supplies values, and each one is checked (a port name, a host name, an IP address) before use.
- Your password is asked once per run, after the list of what it is for, and forgotten when those steps end, even on failure or Ctrl-C. Nothing saves it and no background service keeps it. `provision` also makes `sudo` forget a password it remembered from before, so the rest of the run (dotfiles installer, Brewfile, manifest checks) never runs with admin rights.
- The MacPorts and swiftDialog installers are downloaded and checked before you are asked for the password: they run only if Apple confirms who signed them (the MacPorts project, swiftDialog's developer) and that they are notarized. Homebrew comes from its official installer over HTTPS.
- Known exceptions: Homebrew's installer and MacPorts' `port` call `sudo` themselves, using the password from that same batch. `brew bundle` may ask for your password on its own for a cask that installs a `.pkg`; that prompt is Homebrew's.
- The finish list (`manifest/finish-list.tsv`) names apps, hosts and accounts, never a token or password. `migrate finish` builds each command itself from a fixed set (open a System Settings page, `gh auth login`, `aws sso login`, `docker login`), shows it before running it, and refuses a list that changed after the capture.
- A new capture replaces `payload/` and `manifest/` as a whole, so a file from an earlier capture is never sent or restored by mistake.

## What it does not do

- Turn app permissions back on or sign you in by itself: Apple allows only you to do that. `migrate finish` takes you to each one and checks it. License keys, browser and other app sign-ins and the login Keychain stay manual: see [docs/RUNBOOK.md](docs/RUNBOOK.md).
- Make a disk image of the whole Mac. [Home mode](docs/SCAN.md#home-mode) adds supported personal files, portable settings, agent files and bookmarks. It is not a live backup of databases, every app profile or Docker volumes. Repositories move, but not their git-ignored build output and caches (`node_modules`, `.venv`, `dist`: rebuild them), the uncommitted changes inside linked worktrees and submodules (or a submodule's unpushed commits), bare repositories, or the Git LFS file contents their remote already has (`git lfs pull` fetches them again; contents only the old Mac has do travel). `migrate audit` lists what lives only on the old Mac so you can move it deliberately.
- Undo what it installed: `migrate undo` reverses files, preferences and the system files the admin steps changed (`/etc/hosts`, `/etc/pam.d`), but not Homebrew packages, editor extensions, language versions, or the Command Line Tools, Homebrew, MacPorts and swiftDialog themselves.

## Credit

The design borrows ideas from three excellent projects: the manifest-of-steps with per-step validation and a swiftDialog progress UI is inspired by [Setup Your Mac](https://github.com/dan-snelson/Setup-Your-Mac); the modular provisioning scripts and curl-able bootstrap echo [boblbee](https://github.com/matdotcx/boblbee); the clone-and-symlink, Brewfile-driven config model is the common dotfiles pattern. Code here is original; the good ideas are theirs.

## License

MIT. See [LICENSE](LICENSE).
