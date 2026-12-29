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
| `portfile` | packages | port list path relative to the data dir |
| `macportsPkgUrl` | package-manager | `.pkg` URL for your macOS version (MacPorts has no one-liner) |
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

## Writing a good `validation`

A validation must prove the step did its job, not that something similar exists. The shipped secrets step used to check for `~/.ssh/id_*`, so a Mac that already had an unrelated key looked "already set" and the encrypted bundle was never restored. It now asks the step itself, which compares the bundle in the data folder with the receipt that only a successful restore writes:

```json
"validation": "/bin/bash \"$MIGRATE_ROOT/steps/secrets.sh\" --check"
```

The receipt records the sha256 of the bundle it restored, so restoring one bundle does not make a later capture (or another data folder) look already done. Receipts live in `~/.migration-machine-state/receipts/`, on this Mac and never in the data folder. `migrate undo` clears the receipt of a run it rolls back, so a validation based on it stops claiming the work is done. A validation runs with `MIGRATE_ROOT`, `MIGRATION_DATA` and the manifest's `CFG_*` values in its environment.

## Shipped steps

`xcode-clt`, `package-manager`, `packages`, `secrets`, `dotfiles`, `macos-defaults`, `restore-config`, `toolchains` (node via nvm, python via pyenv, ruby via rbenv, global npm packages, pipx, cargo and asdf plugins, from the lists capture wrote), and `touchid-sudo`. The `toolchains` step is last, because it needs the package manager and the shell setup that come before it.

## Step script contract

A step script is plain bash. It inherits this environment:

- `MIGRATE_ROOT` - the repo root (call `"$MIGRATE_ROOT/migrate" restore ...` to reuse restore phases)
- `MIGRATION_DATA` (and `BASE`, an alias) - the data directory (`payload/`, `manifest/`, `secrets/`)
- `KIT_DIR` - same as `MIGRATE_ROOT`
- `STEP_ID` - this step's id
- `MIGRATE_VERIFIED=1` - the engine already checked the data folder, so a step that calls `migrate restore` does not hash it again
- every `CFG_*` from `config`

Exit `0` for success, `3` for "it worked, but there is something the user should read" (the engine reports the step as done with warnings and the run exits 3), and anything else for failure. Make it idempotent, and prefer a `validation` in the manifest over re-checking inside the script.
