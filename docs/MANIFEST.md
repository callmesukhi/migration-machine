# Manifest schema

A manifest is a JSON file in `manifests/` that tells the engine what to do. Copy an example, rename it `local-<something>.json` (gitignored), and edit it.

```json
{
  "name": "Human-readable name",
  "description": "Optional notes for yourself.",
  "config": { ... },
  "steps": [ ... ]
}
```

## config

A flat object of string values. Each key is exported to step scripts as `CFG_<UPPERCASE_KEY>`. Keys used by the shipped steps:

| Key | Used by | Meaning |
| --- | --- | --- |
| `packageManager` | package-manager, packages | `brew` or `port` |
| `dotfilesRepo` | dotfiles | git URL to clone (SSH for private submodules) |
| `dotfilesCloneDir` | dotfiles | clone path relative to `$HOME` |
| `dotfilesInstall` | dotfiles | installer command run inside the repo (e.g. `./install.sh`) |
| `commitMonoUrl` | dotfiles | optional URL to a font zip staged before install |
| `brewfile` | packages | Brewfile path relative to the data dir (e.g. `manifest/Brewfile`) |
| `portfile` | packages | port list path relative to the data dir (default `manifest/portfile.txt`) |
| `macportsPkgUrl` | package-manager | `https://` URL of the MacPorts `.pkg` for your macOS version (MacPorts has no one-liner). It is installed only if Apple confirms the MacPorts project signed it |
| `secretsDmg` | secrets | encrypted bundle path relative to the data dir |
| `extraDefaults` | macos-defaults | optional extra `defaults` script path relative to the data dir |

You can add your own keys; they become `CFG_*` for any custom step you write.

## steps

An ordered array. Each step:

| Field | Required | Meaning |
| --- | --- | --- |
| `id` | yes | stable identifier, used by `--only` |
| `title` | yes | shown in the progress UI |
| `subtitle` | no | shown under the title in the GUI |
| `run` | yes | path to the step script, relative to the repo root (e.g. `steps/dotfiles.sh`) |
| `validation` | no | shell expression run with `bash -c`. If it passes BEFORE the step runs, the step is skipped. After the step runs it is re-checked to confirm success. Empty means "always run, no confirm". |
| `required` | no | `true` aborts the whole run on failure; otherwise the run warns and continues |

## Manifests run commands: trust and safety

A manifest is more than data: the engine runs each step's `run` script and evaluates each `validation` expression with `bash -c` (even in `--dry-run`). So:

- **Where it lives matters.** A manifest inside this install (`manifests/`) or your data folder is used as-is. A manifest from anywhere else (Downloads, a friend, a URL you saved) is refused until you read it and re-run with `--trust`:
  ```bash
  migrate provision -m ~/Downloads/friend.json --trust --dry-run
  ```
  (or set `MIGRATE_TRUST=1`).
- **`run` stays inside the install.** It must be a relative path to a script under the install folder: no absolute paths, no `..`, and no symlink that leads outside. Every step is checked before any step runs, so a bad manifest stops the whole run up front (exit code 2) instead of half-way through.
- **Config keys are plain names.** Each `config` key becomes `CFG_<KEY>`, so keys may only use letters, digits and underscores. A newline in a config value is flattened to a space so one value can never add a second environment variable.

`validation` expressions are shell, so `--trust` is a decision about the whole file. Read it first.

## Execution model

Before the first step, if the data folder has a `payload/` or `manifest/` folder, the engine checks it against `SHA256SUMS`. A folder that is incomplete (capture was interrupted or is still syncing) or that changed after capture is refused and nothing runs (exit 1). `--fingerprint ID` also requires it to be the capture you noted; `--skip-verify` turns the check off. A capture with no `SHA256SUMS` only warns.

For each step the engine then:

1. Skips it if `--only` is set to a different `id`.
2. Runs `validation`. If it passes, the step is marked "Already set" and skipped.
3. Otherwise runs `run` (output streams to the terminal and the log).
4. Re-runs `validation` if present. A still-failing validation is treated as a failure.
5. On failure: abort if `required`, else warn and continue.

The run exits `0` when everything worked, `1` when a required step failed, `2` when a manifest was refused as unsafe or the usage was wrong, and `3` when it finished but an optional step failed or a step reported warnings.

## Admin steps (the ones that need your password)

Five shipped steps need admin rights: `xcode-clt`, `package-manager`, `packages` (MacPorts only; `brew bundle` runs as you), `touchid-sudo` and `hosts`. None of them calls `sudo` itself. They hand the work to `lib/admin.sh`, the only file in the tool that runs anything as root, which knows a fixed list of admin steps:

| Admin step | Used by | What it does as root | `migrate undo` |
| --- | --- | --- | --- |
| `command-line-tools` | xcode-clt, `bootstrap` | installs Apple's Command Line Tools with `softwareupdate` | not undone |
| `homebrew` | package-manager (`brew`) | runs Homebrew's official installer | not undone |
| `macports` | package-manager (`port`) | installs the `macportsPkgUrl` package, only if Apple confirms the MacPorts project (team `QTA3A3B7F3`) signed it and it is notarized | not undone |
| `ports` | packages (`port`) | `port -N install` for each line of the port list that is not installed and active with the variants listed | not undone |
| `touchid-sudo` | touchid-sudo | adds one line to `/etc/pam.d/sudo_local` (or `/etc/pam.d/sudo` on a macOS without `sudo_local`), before the first `auth` rule that decides, so optional rules such as `pam_reattach` keep working | puts the file back |
| `hosts` | hosts | adds the old Mac's own entries to `/etc/hosts`, in a marked block | puts the file back |
| `swiftdialog` | the guided setup window | installs swiftDialog, only if Apple confirms its developer (team `PWA5E9TQ59`) signed it | not undone |

Before the first step, `provision`:

1. Collects the admin steps of every step it is about to run (with `--only`, just that step's). A step whose `validation` already passes is skipped as "Already set", so its admin steps are left out too.
2. Lists them with what each one will change, downloads the installer packages and checks their signatures. A package that fails the check is refused before you are asked for anything.
3. Asks for your password once, runs them, and forgets the password again (`sudo -k`), even on failure or Ctrl-C. Every other step then runs without admin rights, and an admin step that worked shows as "Already set".

If a `required` step's admin step cannot be done as things are (for example `packageManager` is `port` and there is no `macportsPkgUrl`), nothing runs and `provision` exits `1`. With `--dry-run` it lists the admin steps, asks for nothing, and exits `3` with "a real run would stop here". With `--no-admin` it lists them and skips them: the steps that needed them report "skipped (--no-admin)" and every other step runs.

To run admin steps on their own: `migrate admin` lists them and whether each is done, `migrate admin --plan STEP...` shows what would run, and `migrate admin STEP...` does them in one batch. A step never asks for the password in the middle of a run: one whose admin step was not in the batch (a custom step that calls an admin step, for example) stops and prints the `migrate admin` command to run.

A system file is backed up before it changes, in `~/.migration-machine-state/admin/`, with a journal like a restore's. `migrate undo` puts it back, and if the file changed again after the admin run (its content or its permissions) it keeps your newer version unless you pass `--force` (the newer version is then saved next to the backup). When several runs changed the same file and your version cannot be saved first, undo leaves the file alone in every run and says so. If the change cannot be written to the journal, it is put back at once and the step fails, so nothing changes that undo would not know about. A run in which every change failed before it was made leaves no run folder behind, and `migrate undo` passes over a run that recorded no change.

The validation for these steps is the step script's own check, which asks `lib/admin.sh` whether its admin steps are done:

```json
"validation": "/bin/bash \"$MIGRATE_ROOT/steps/hosts.sh\" --check"
```

### Data the admin steps read

The data folder supplies values, never commands. Each line is checked before anything runs, and one bad line stops that admin step with the line number.

- **Port list** (`portfile`, default `manifest/portfile.txt`): one port per line, optionally followed by variants, `#` starts a comment.
  ```
  git +doc
  ripgrep
  ```
  A port name is letters, digits and `._-`; a variant is `+name` or `-name`.
- **`/etc/hosts` entries** (`manifest/hosts.txt`, written by `capture`): one `ADDRESS NAME...` per line, the same format as `/etc/hosts`. Capture keeps only the entries the old Mac added; the macOS defaults (`localhost`, `broadcasthost`) are left out. An address must be IPv4 or IPv6, and a name a valid host name. `migrate doctor` reports entries that are still missing on the new Mac.

## Writing a good `validation`

A validation must prove the step did its job, not that something similar exists. The shipped secrets step used to check for `~/.ssh/id_*`, so a Mac that already had an unrelated key looked "already set" and the encrypted bundle was never restored. It now asks the step itself, which compares the bundle in the data folder with the receipt that only a successful restore writes:

```json
"validation": "/bin/bash \"$MIGRATE_ROOT/steps/secrets.sh\" --check"
```

The receipt records the sha256 of the bundle it restored, so restoring one bundle does not make a later capture (or another data folder) look already done. Receipts live in `~/.migration-machine-state/receipts/`, on this Mac and never in the data folder. `migrate undo` clears the receipt of a run it rolls back, so a validation based on it stops claiming the work is done. A validation runs with `MIGRATE_ROOT`, `MIGRATION_DATA` and the manifest's `CFG_*` values in its environment.

## Shipped steps

`xcode-clt`, `package-manager`, `packages`, `secrets`, `dotfiles`, `macos-defaults`, `restore-config`, `toolchains` (node via nvm, python via pyenv, ruby via rbenv, global npm packages, pipx, cargo and asdf plugins, from the lists capture wrote), `touchid-sudo` and `hosts` (the old Mac's own `/etc/hosts` entries). The `toolchains` step is last, because it needs the package manager and the shell setup that come before it.

## Step script contract

A step script is plain bash. It inherits this environment:

- `MIGRATE_ROOT` - the repo root (call `"$MIGRATE_ROOT/migrate" restore ...` to reuse restore phases)
- `MIGRATION_DATA` (and `BASE`, an alias) - the data directory (`payload/`, `manifest/`, `secrets/`)
- `KIT_DIR` - same as `MIGRATE_ROOT`
- `STEP_ID` - this step's id
- `MIGRATE_VERIFIED=1` - the engine already checked the data folder, so a step that calls `migrate restore` does not hash it again
- every `CFG_*` from `config`

Exit `0` for success, `3` for "it worked, but there is something the user should read" (the engine reports the step as done with warnings and the run exits 3), and anything else for failure. Make it idempotent, and prefer a `validation` in the manifest over re-checking inside the script.

A custom step must not call `sudo`. Steps run after the admin batch has made `sudo` forget your password, so a `sudo` in a step would stop and ask again in the middle of the run. If you need something done as root, open an issue: it belongs in the fixed list in `lib/admin.sh`, where it is listed before the password is asked and backed up for `migrate undo`.
