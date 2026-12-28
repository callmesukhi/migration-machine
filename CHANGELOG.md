# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/), and this project adheres to
[Semantic Versioning](https://semver.org/).

## [Unreleased]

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
- CI now runs the engine tests on real macOS (Apple silicon and Intel, system
  bash 3.2), dry-runs both shipped manifests there, and shellchecks `site/install.sh`.

### Added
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
