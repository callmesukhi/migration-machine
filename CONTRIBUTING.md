# Contributing

Thanks for considering a contribution. This project values small, readable, well-tested shell.

## Ground rules

- Target macOS `bash` 3.2 (the system bash). No associative arrays, no `mapfile`, no `${var,,}`.
- Keep step scripts idempotent and safe to re-run.
- Prefer a manifest `validation` over re-checking state inside a step.
- Stream meaningful output so the user (and the log) can see what happened.
- Never commit captured data or secrets. The `.gitignore` covers the data dirs and `local-*.json` manifests.

## Adding a step

1. Write `steps/<name>.sh`. It receives `MIGRATE_ROOT`, `MIGRATION_DATA`, `KIT_DIR`, `STEP_ID`, and all `CFG_*`. See [docs/MANIFEST.md](docs/MANIFEST.md) for the contract.
2. Make it return non-zero only on real failure.
3. Add an entry to the relevant manifest(s) with a `validation` that proves success.

## Testing

Before opening a PR:

```bash
# syntax-check everything
for f in migrate lib/*.sh steps/*.sh; do bash -n "$f" || echo "BAD $f"; done

# validate manifests
for j in manifests/*.json; do python3 -c "import json,sys;json.load(open('$j'))" || echo "BAD $j"; done

# shellcheck if you have it (CI gates on --severity=warning)
shellcheck --severity=warning -x migrate lib/*.sh steps/*.sh tests/*.sh \
  tests/fixtures/steps/*.sh tests/fixtures/fakebin/* site/install.sh

# the engine: control flow, manifest safety, installer checksum
bash tests/run.sh

# capture -> restore -> verify -> audit -> doctor -> undo, in throwaway homes (about 5 minutes on a Mac)
bash tests/lifecycle.sh

# a dry run changes nothing and exercises the engine
./migrate --data /tmp/md provision -m example-homebrew --dry-run --ui cli

# if you touched site/, validate its links and assets
bash tests/check-site.sh

# preview the site the way GitHub Pages serves it (/docs is docs.html)
npx serve site
```

Site links use clean URLs (`./`, `docs`, `builder`), not `index.html` or `docs.html`, so the address bar stays tidy; `check-site.sh` refuses a `.html` page link. A plain `python3 -m http.server` does not map `/docs` to `docs.html`, so preview with a server that does, like `serve` above.

Run `tests/lifecycle.sh` with both `/bin/bash` (3.2 on a Mac) and a newer bash if you have one. Differences between them (an empty array under `set -u`, no associative arrays) have caused real bugs here.

### Never test against the real system

`defaults` talks to the logged-in user's preferences daemon and **ignores `$HOME`**, so a test that runs `restore` against a throwaway home still imports preferences into your real Mac. Homebrew, nvm and `code` are just as real. `tests/lifecycle.sh` avoids this by running every command through `env -i`, with fake `brew`, `defaults`, `code`, `pyenv`, `crontab` and the Dock-restart command first on `PATH` (`tests/fixtures/fakebin/`), `MIGRATE_BREW_PATHS=""`, and the home, state, preferences and temp folders all under one throwaway directory. Keep that shape: add a knob to a fake (they are small shell scripts) rather than reaching for the real tool.

Rules for new tests:

- A test that edits a captured data folder must call `reseal` afterwards, or verification refuses the folder (which is what the integrity tests rely on).
- Tests that need `hdiutil` run only on macOS and are skipped elsewhere.
- Do not background a test with a plain `( ... &)` and rely on Ctrl-C: non-interactive background jobs ignore SIGINT. The Ctrl-C test resets it in a `preexec_fn`.

`tests/e2e-macos.sh` is the opposite: it uses the real Homebrew, `defaults` and `hdiutil` to catch what the fakes cannot (a flag Homebrew removes, a changed `defaults` behaviour). It refuses to start unless `CI=true` or `MIGRATE_E2E_REAL=1`, because it changes the current user's real preferences. It runs in `.github/workflows/e2e.yml` on macOS runners; run it yourself only on a throwaway Mac or account.

The engine's control flow (validation skip/confirm, required vs optional, dry-run, `--only`) is the part most worth testing. You can verify it on any Linux or macOS box with fake step scripts. CI runs the same suites on Linux and on real macOS (Apple silicon and Intel); a few checks (installer checksum, the `osascript` parser, the encrypted bundle) only run on macOS.

### Exit codes

Every command uses the same four: `0` everything worked, `1` something that matters failed, `2` bad usage or an unsafe input was refused, `3` finished with warnings or findings. Count warnings with `warn` and failures with `fail` (`lib/common.sh`) and finish with `finish_code`, so a run can never say "Done" after something failed. A step script follows the same convention: 0 ok, 3 ok with warnings, anything else failed.

## Cutting a release

The one-line installer pins a release and verifies its sha256, so a release needs two extra steps after the tag exists:

1. Tag the release (e.g. `v0.1.1`) and bump `VERSION` in `migrate`, `CHANGELOG.md`, and the Homebrew formula as before.
2. Compute the tarball hash and update **both** `PINNED_REF` and `PINNED_SHA256` at the top of `site/install.sh`:
   ```bash
   curl -fsSL https://github.com/callmesukhi/migration-machine/archive/v0.1.1.tar.gz | shasum -a 256
   ```
   The installer is served from the site, so it takes effect when the site is deployed. Until then, users keep getting the previous verified release.

## Commit and PR

- One logical change per PR.
- Update `CHANGELOG.md` under `[Unreleased]`.
- Describe what you ran to test it.
