# Contributing

Thanks for considering a contribution. This project values small, readable, well-tested shell.

## Ground rules

- Target macOS `bash` 3.2 (the system bash). No associative arrays, no `mapfile`, no `${var,,}`.
- Keep step scripts idempotent and safe to re-run.
- Prefer a manifest `validation` over re-checking state inside a step.
- Stream meaningful output so the user (and the log) can see what happened.
- Never commit captured data or secrets. The `.gitignore` covers the data dirs and `local-*.json` manifests.

## The helper (`link/`)

`migrate scan`, `send` and `receive` run `mm-link`, a small Go program in `link/`. Its rules:

- Standard library only. No `go get`, no `go.sum`; a new dependency needs a very good reason.
- `go.mod` sets the oldest Go it builds with. `lib/helper.sh` builds with `GOTOOLCHAIN=local`, so it never downloads a toolchain behind the user's back.
- Messages are for people: say what happened and what to do next, in plain words.
- Nothing is written outside `<data folder>.incoming/` until every file is checked, and every path from the other Mac is untrusted input.
- The protocol is described in [docs/TRANSFER.md](docs/TRANSFER.md). Change that page with the code, and bump `protocolVersion` in `main.go` for any change an older helper would misread.

`lib/helper.sh` rebuilds `bin/mm-link` when the helper's source changes (it compares `bin/mm-link.src` with a hash of `go.mod` and the non-test `.go` files), so editing `link/*.go` and running `./migrate scan` or `receive` uses your change.

`scan` only reads. It must never write in the home folder, open a file's contents (beyond the few settings files named in [docs/SCAN.md](docs/SCAN.md)) or walk into a cloud folder, because reading a cloud file makes macOS download it. Its rules are in `link/scan_rules.go`: the first rule that matches wins, so put a specific rule before a general one. Add a sample for a new rule to `TestUnitRuleSamples` or `TestPartRuleSamples` in `link/scan_rules_test.go`. If you change the map's JSON in a way an older reader would misread, bump `scanSchema`.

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

# the helper (in link/): formatting, vet, and the tests under the race detector
(cd link && test -z "$(gofmt -l .)" && go vet ./... && go test -race ./...)

# ...and its Bonjour discovery on a real Mac (briefly announces a test service on your network)
(cd link && MM_LINK_TEST_BONJOUR=1 go test -run Bonjour -v ./...)

# capture -> restore -> verify -> audit -> doctor -> undo in throwaway homes,
# send -> receive between two of them over localhost, and scan (10 to 20 minutes on a Mac)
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

The admin steps get the same treatment. `MIGRATE_TEST_SYSTEM_ROOT` stands in for `/` (a throwaway folder with its own `etc/hosts` and `etc/pam.d/sudo`), and `MIGRATE_TEST_SUDO` points at `tests/fixtures/fakebin/sudo`, which logs each password prompt, remembers a "password" in a file, and refuses (exit 97) any path outside `FAKE_SUDO_JAIL` and any command it does not know. `lib/admin.sh` refuses to start with a test root unless that fake is set, so a test can never reach the real `sudo`. `softwareupdate`, `installer`, `pkgutil`, `spctl`, `curl` and `port` are fakes too, with knobs such as `FAKE_PKG_TEAM` (who signed a package) and `FAKE_SPCTL_REJECT`.

Only `lib/admin.sh` may call `sudo`. `tests/run.sh` fails if any other file in `migrate`, `lib/`, `steps/` or `site/install.sh` does. Something new that needs root belongs in its fixed list, with a status check, a line in the plan shown before the password, and a backup for `migrate undo` if it changes a file.

Rules for new tests:

- A test that edits a captured data folder must call `reseal` afterwards, or verification refuses the folder (which is what the integrity tests rely on).
- Tests that need `hdiutil` run only on macOS and are skipped elsewhere.
- Do not background a test with a plain `( ... &)` and rely on Ctrl-C: non-interactive background jobs ignore SIGINT. The Ctrl-C test resets it in a `preexec_fn`.
- Send and receive tests run both Macs through `tests/fixtures/pair.py`, which starts `receive`, then `send`, and types the codes each side shows. They listen on `127.0.0.1` only (`MIGRATE_LINK_BIND`), so the macOS firewall never asks. They are skipped when Go is not installed.

`tests/e2e-macos.sh` is the opposite: it uses the real Homebrew, `defaults` and `hdiutil` to catch what the fakes cannot (a flag Homebrew removes, a changed `defaults` behaviour). It refuses to start unless `CI=true` or `MIGRATE_E2E_REAL=1`, because it changes the current user's real preferences. It runs in `.github/workflows/e2e.yml` on macOS runners; run it yourself only on a throwaway Mac or account.

The engine's control flow (validation skip/confirm, required vs optional, dry-run, `--only`) is the part most worth testing. You can verify it on any Linux or macOS box with fake step scripts. CI runs the same suites on Linux and on real macOS (Apple silicon and Intel); a few checks (installer checksum, the `osascript` parser, the encrypted bundle) only run on macOS.

### Exit codes

Every command uses the same four: `0` everything worked, `1` something that matters failed, `2` bad usage or an unsafe input was refused, `3` finished with warnings or findings. Count warnings with `warn` and failures with `fail` (`lib/common.sh`) and finish with `finish_code`, so a run can never say "Done" after something failed. A step script follows the same convention: 0 ok, 3 ok with warnings, anything else failed.

## Cutting a release

1. Bump `VERSION` in `migrate` (for example to `0.2.0`), move the `[Unreleased]` notes in `CHANGELOG.md` under the new version, and merge that.
2. Tag it and push the tag:
   ```bash
   git tag v0.2.0 && git push origin v0.2.0
   ```
   `.github/workflows/release.yml` then checks the tag matches `VERSION`, runs the helper's tests, builds `mm-link` for Apple silicon and Intel as one universal binary, and publishes `migration-machine-v0.2.0.tar.gz` (the scripts plus `bin/mm-link`), its `.sha256`, and a build provenance attestation as a GitHub release.
3. Point the one-line installer at it. At the top of `site/install.sh`, update **all three** of `PINNED_REF`, `PINNED_URL` (the release asset, so users get the prebuilt helper and do not need Go) and `PINNED_SHA256` (from the `.sha256` asset):
   ```bash
   curl -fsSL https://github.com/callmesukhi/migration-machine/releases/download/v0.2.0/migration-machine-v0.2.0.tar.gz.sha256
   ```
   The installer is served from the site, so it takes effect when the site is deployed. Until then, users keep getting the previous verified release.
4. Point the Homebrew formula (`packaging/homebrew/migration-machine.rb`) at the same asset and sha256, and copy it into the tap (see `packaging/homebrew/README.md`).

## Commit and PR

- One logical change per PR.
- Update `CHANGELOG.md` under `[Unreleased]`.
- Describe what you ran to test it.
