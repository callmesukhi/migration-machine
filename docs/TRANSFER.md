# Sending the data folder between Macs

`migrate send` (old Mac) and `migrate receive` (new Mac) move a captured data folder over your local network, so you do not need a USB drive or a cloud folder. This page explains how, what it protects against, and where it stops.

## In one minute

1. The new Mac runs `migrate receive`. It listens on a free port and announces itself on the local network with Bonjour (the way printers and AirPlay speakers are found).
2. The old Mac runs `migrate send`. It captures, checks the capture, finds the new Mac and connects to it.
3. The two Macs agree on a secret key. Each Mac shows a 6-digit code, and you type each code into the other Mac. Matching codes prove that the two Macs are talking to each other and not to a third device in the middle.
4. The data folder is sent, encrypted with that key. If the connection drops, it continues where it stopped.
5. The new Mac checks every file against the old Mac's fingerprint, and only then moves the folder into place. It then runs `migrate verify` and `migrate restore --plan`, which changes nothing.

There is no server, no account and no internet connection involved. The two Macs talk directly, and nothing runs as root.

## The pieces

- `lib/link.sh` is the `send` and `receive` commands: it runs capture and verify, starts the helper, and checks the result.
- `mm-link` (source in `link/`) is a small helper written in Go, using only Go's standard library. It does discovery, pairing, encryption and the transfer itself.
  - A release download ships it prebuilt for Apple silicon and Intel in `bin/mm-link`, with a provenance attestation (`gh attestation verify bin/mm-link -R callmesukhi/migration-machine`).
  - In a `git clone`, the first `send` or `receive` builds it into `bin/` with the Go toolchain on your Mac (Go 1.25 or newer). It is rebuilt only when the source changes: `bin/mm-link.src` records a hash of the source it was built from.
  - `MIGRATE_LINK_BIN=/path/to/mm-link` uses a helper you built yourself.

## What is sent

`payload/`, `manifest/`, `secrets/` (when there is one) and `SHA256SUMS`, with their permissions, modification times and symbolic links. The secrets bundle stays encrypted with your passphrase; the transfer encrypts it a second time.

Not sent: `logs/`, `backups/`, other files at the top of the data folder, `.DS_Store` files, and the leftovers of an interrupted capture. These are the same files `SHA256SUMS` leaves out. A data folder holding a socket, a FIFO or a device file is refused.

`send` refuses a capture that did not finish, and a folder that changed after it was checked (its fingerprint must still be the one `send` just verified). If a file changes while it is being sent, the transfer stops; run `send` again.

## On the new Mac, nothing is half-done

- The target folder (default `~/migration-data`) must not exist yet, or be empty. `receive` never writes into a folder that already holds something.
- Files arrive in `<folder>.incoming/`, which only you can read. Each file is checked against its SHA-256 as it lands, and `SHA256SUMS` against the fingerprint the old Mac sent.
- Before any file is sent, the new Mac checks it has room for the whole folder plus 64 MiB.
- Before any file is sent, the new Mac also refuses two names its disk would store as one: an old Mac with a case-sensitive disk can hold both `Foo` and `foo`, a new Mac with the default disk cannot. This is checked again before the folder is put in place, so one file never silently replaces another.
- Only when every file is there and checked is the folder renamed into place, in one step. Until then, `restore` sees no data folder at all.
- An interrupted transfer leaves `<folder>.incoming/`. The next `receive` into the same folder keeps every file that is already complete and checked, asks only for the rest, and continues a half-sent file from where it stopped. Kept files still get the permissions and modification times the old Mac lists in that run.

## Pairing and encryption

The cryptography is standard and comes from Go's standard library.

1. **Key agreement.** Each Mac makes a fresh X25519 key pair. The old Mac first sends a commitment (a SHA-256 hash) to its public key, the new Mac answers with its public key, and only then does the old Mac reveal its own. Committing first means a device in the middle cannot choose its keys after seeing both Macs' keys.
2. **Keys and codes.** HKDF-SHA256 turns the shared secret and a transcript of the exchange into a key for each direction, a code for each Mac, a session ID and a resume key.
3. **Codes.** Each Mac shows its code (`123 456`) and asks for the other Mac's. The transfer starts only when both codes were typed correctly. After three wrong tries, nothing is sent.
4. **Channel.** Every message is encrypted and authenticated with AES-256-GCM, with a separate key per direction and a counter as the nonce. A changed, replayed, reordered or injected message fails its check; the connection is dropped and resumed.
5. **Resuming.** After a drop, the old Mac reconnects and both Macs prove they know the resume key (with HMAC-SHA256) and agree on fresh keys. You do not type the codes again. A device that did not take part in the pairing cannot resume the session.

The codes are not secret. Someone who sees them cannot use them: they only confirm keys the two Macs already agreed on.

## What it protects against

- **Someone else on the network reading the data.** Everything after the key agreement is encrypted.
- **A device pretending to be the other Mac, or sitting in the middle.** Its codes would not match. Its odds of guessing a matching code are about one in a million per attempt, and each attempt needs you to start the transfer over.
- **A fake "new Mac" announced on the network.** Bonjour names are only labels. Whatever `send` finds or `--to` points at must still pass the code check.
- **Changed or damaged data.** Each file is checked against its SHA-256, `SHA256SUMS` against the fingerprint, and then `verify` checks the folder again.
- **A connection hijacked after pairing.** Resuming needs the resume key, which never crosses the network.
- **A malicious sender.** The new Mac refuses paths that leave the folder, links where folders should be, unexpected file types, odd permissions, duplicate entries, and anything that is not a data folder made by `capture`. It writes only inside `<folder>.incoming/`.

## What it does not protect against

- **A compromised old or new Mac.** If malware runs on either Mac, it can read the data there anyway.
- **Being told the wrong code by someone you trust.** Read the codes off the screens yourself.
- **Being stopped.** Anyone on the network can disturb a transfer, for example by connecting first: you then see codes that do not match, and nothing is sent. Start both Macs again, or use a cable.
- **Hiding that a transfer happens.** The Bonjour announcement shows the new Mac's name while `receive` waits for the old Mac. Use `receive --no-bonjour` and `send --to ADDRESS` to skip it.

## Networks and addresses

- Both Macs on the same Wi-Fi or wired network work. Guest and office networks often block devices from seeing each other; a Thunderbolt or USB-C cable between the Macs creates a direct network (Thunderbolt Bridge) that always does.
- `receive` prints the address to use with `send --to` when discovery is not possible.
- The first time, macOS may ask whether `mm-link` may accept incoming connections. Allow it on the new Mac.
- The service is announced as `_migrate-machine._tcp`, and only until the two Macs pair.
- `MIGRATE_LINK_BIND=127.0.0.1` makes `receive` listen only on this Mac (the tests use it).

## Timeouts

| What | Default | Change it with |
| --- | --- | --- |
| New Mac waits for the old Mac | 30 minutes | `receive --wait 1h` |
| Old Mac looks for the new Mac | 2 minutes | `send --wait 10m` |
| Wait for the other Mac after a drop | 5 minutes | not exposed in `migrate`; `mm-link --reconnect` |
| No data at all during a transfer | 2 minutes, then reconnect | fixed |
| Typing the codes | no limit | Ctrl-C stops |

While a transfer runs, both Macs are kept awake (`caffeinate`).

## Exit codes

| Code | `send` | `receive` |
| --- | --- | --- |
| 0 | the new Mac received and checked everything | received, checked and previewed |
| 1 | failed (no Mac found, codes did not match, the connection did not come back) | failed (same, or what arrived did not check out) |
| 2 | refused (bad option, the folder is not a finished capture, or it changed) | refused (the folder already exists, not enough space) |
| 3 | everything was sent but the new Mac's confirmation was lost, or capture warned | received and checked, but `verify` printed warnings to read |
| 130 | stopped with Ctrl-C | stopped with Ctrl-C; what arrived is kept |
