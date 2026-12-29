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

Move your whole Mac setup to a new machine without Migration Assistant or Time Machine. Capture your config on the old Mac, carry one folder across, and provision the new Mac from a manifest you control.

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
- `tests/lifecycle.sh`: the whole data path in throwaway home folders. Capture, restore, `verify`, `audit`, `doctor` and `undo`, including the failure cases (Homebrew dropping a flag, a wrong passphrase, a tampered or half-synced data folder, Ctrl-C at the passphrase prompt, a file edited after restore). On macOS it uses the real `hdiutil` to encrypt, mount and open the secrets bundle. Homebrew, `defaults`, `code`, `pyenv` and `crontab` are fakes, so the suite can never touch your real Mac's packages or preferences.

What is NOT yet verified: a real package install, the Xcode CLT install, MacPorts, the `pam_tid` sudo edit and the swiftDialog UI have not been exercised end to end. `tests/e2e-macos.sh` runs capture, verify, restore, doctor and undo with the real Homebrew and `defaults` on macOS CI runners (`.github/workflows/e2e.yml`); it is new, so treat a green run as a first data point, not a guarantee. Always run `migrate restore --plan` or `--dry-run` first, and treat your first real run as a rehearsal on a spare Mac or VM.

Tested on (verified end to end):

| macOS | Chip | Package manager | By |
| --- | --- | --- | --- |
| _none yet_ | | | |

If you run it for real, a PR adding a row here is the most valuable contribution you can make.

## What it does

- **Audits** the old Mac for what a capture cannot save: uncommitted changes, unpushed commits (including ones only a detached HEAD or a local tag keeps), repositories with no remote, stashes, secret-looking files that git ignores, hand-installed apps, launch agents, crontab and Docker volumes.
- **Captures** dotfiles, `~/.config`, a Homebrew `Brewfile`, editor settings and extensions, language toolchains (node, python, ruby, global packages), app preference plists, macOS system defaults, and browser bookmarks. Secrets (SSH/GPG keys, tokens, and any dotfile that holds a credential) go into an AES-256 encrypted disk image, never plaintext.
- **Verifies** the data folder before you trust it: complete, unchanged (`SHA256SUMS` plus a short fingerprint you note down), bundle encrypted, no plaintext credentials.
- **Restores** without destroying anything: `--plan` shows every file it would add or change, an overwritten file is backed up on the new Mac first, and identical files are left alone.
- **Checks the result** with `doctor` instead of trusting that "it finished" means "it works".
- **Undoes** a restore from its journal (`migrate undo`).
- Provisions a fresh Mac: Xcode Command Line Tools, a package manager (Homebrew or MacPorts), your packages, your dotfiles repo, macOS settings, captured app config, and TouchID-for-sudo; each step runs only if it is not already satisfied, with progress in swiftDialog when a GUI session exists and a clean CLI list otherwise.

## A safe migration, start to finish

```bash
# OLD Mac
./migrate audit                                  # what would a capture miss? fix it first
./migrate --data ~/Sync/migration capture        # note the "Fingerprint:" it prints
./migrate --data ~/Sync/migration verify --secrets   # does the passphrase really open the bundle?

# carry the folder across, then on the NEW Mac
./migrate --data ~/Sync/migration verify --fingerprint 3fa9c2d1e07b44aa   # the one you noted
./migrate --data ~/Sync/migration restore --plan # look first; changes nothing
./migrate --data ~/Sync/migration restore        # backs up whatever it replaces
./migrate doctor                                 # does the machine match the capture?
./migrate undo --dry-run                         # changed your mind? see what undo would do
```

## Tool vs. data

The repo is the tool. Your captured config is data, kept in a separate directory so you can carry it between machines (a cloud-synced folder, a USB drive, whatever). Point at it with `--data DIR` or the `MIGRATION_DATA` environment variable. Default: `~/migration-data`.

```
migration-machine/        the tool (this repo)
  migrate                 entrypoint
  lib/                    engine + capture/restore implementations
  steps/                  one script per provisioning step
  manifests/              example manifests (copy + customize)
  docs/                   RUNBOOK, MANIFEST schema

$MIGRATION_DATA/          your data (NOT in the repo)
  payload/  manifest/  secrets/  logs/  backups/
```

Each capture replaces `payload/` and `manifest/` as a whole, so they always match the
Mac as it is now. Do not keep your own files in them.

## Quick start

On the OLD Mac:

```bash
git clone https://github.com/callmesukhi/migration-machine.git
cd migration-machine
./migrate --data ~/Sync/migration capture
```

Carry `~/Sync/migration` to the new Mac (cloud sync, drive, etc.).

On the NEW Mac:

```bash
git clone https://github.com/callmesukhi/migration-machine.git
cd migration-machine
cp manifests/example-homebrew.json manifests/local-mymac.json   # then edit it
./migrate --data ~/Sync/migration provision -m local-mymac --dry-run   # preview
./migrate --data ~/Sync/migration bootstrap -m local-mymac             # do it
```

`bootstrap` installs the Command Line Tools first, then provisions. If git already works, `provision` is enough.

## Commands

```
migrate [--data DIR] audit [--root DIR]       old Mac: find what a capture would miss (read-only)
migrate [--data DIR] capture                  export this Mac's config (OLD Mac)
migrate [--data DIR] verify [--secrets]       check the data folder is complete and untampered
migrate [--data DIR] verify --fingerprint ID  ...and that it is the capture you noted down
migrate [--data DIR] restore --plan [--diff]  NEW Mac: show what would change, change nothing
migrate [--data DIR] restore [--yes]          restore captured config (backs up what it replaces)
migrate [--data DIR] restore --only PHASE     one phase: brew dotfiles config editors apps macos
                                              browser fonts extras toolchains secrets
migrate [--data DIR] doctor [--online]        NEW Mac: compare this machine with the capture
migrate undo [--list|--dry-run|--all|--force] roll a restore back from its journal
migrate [--data DIR] provision -m MANIFEST    provision from a manifest (NEW Mac)
migrate [--data DIR] provision --list         list available manifests
migrate [--data DIR] provision -m M --dry-run preview, change nothing
migrate [--data DIR] provision -m M --only ID run a single step
migrate [--data DIR] bootstrap -m MANIFEST    ensure Xcode CLT, then provision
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
- If you host the bundle anywhere fetchable, treat that URL as sensitive and expire it after use.
- Run from a Terminal: secrets restore prompts for the passphrase and several steps use `sudo`. The GUI shows progress but does not collect the passphrase.
- A stale file from an earlier capture is not deleted when you capture into the same data folder again (it would be hashed and restored with the rest). Use a fresh data folder for each capture.

## What it does not do

- Re-grant app permissions (Full Disk Access, Accessibility, Screen Recording), app sign-ins, license keys and Keychain. See [docs/RUNBOOK.md](docs/RUNBOOK.md) for the manual checklist.
- Move your data (Documents, Photos, large repositories) or databases and Docker volumes. `migrate audit` lists what lives only on the old Mac so you can move it deliberately.
- Undo what it installed through other tools: `migrate undo` reverses files and preferences, but not Homebrew packages, editor extensions or language versions.

## Credit

The design borrows ideas from three excellent projects: the manifest-of-steps with per-step validation and a swiftDialog progress UI is inspired by [Setup Your Mac](https://github.com/dan-snelson/Setup-Your-Mac); the modular provisioning scripts and curl-able bootstrap echo [boblbee](https://github.com/matdotcx/boblbee); the clone-and-symlink, Brewfile-driven config model is the common dotfiles pattern. Code here is original; the good ideas are theirs.

## License

MIT. See [LICENSE](LICENSE).
