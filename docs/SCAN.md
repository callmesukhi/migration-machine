# Mapping the old Mac

`migrate scan` looks at everything in your home folder and your apps, and says what a move to a new Mac would do with each one. It only reads: it never changes, moves or opens your files.

Run it on the old Mac:

```bash
./migrate scan
```

## In one minute

1. Scan lists every file and folder at the top of your home folder. For a few big folders it lists what is inside instead, one entry each: `~/Library`, `~/Library/Application Support`, `~/Library/Containers`, `~/Library/Group Containers`, `~/Library/CloudStorage` and `~/.config`.
2. Each entry gets a label from a built-in list of more than a hundred rules, for shells, editors, SDKs, coding agents, browsers, Apple apps, cloud folders and more.
3. It adds up the size of everything it would copy, and looks inside for parts that need another label: a `node_modules` folder inside your code is made again, not copied. The same rules also name whole entries, so a `~/.venv` is made again and a `~/Photos.photoslibrary` is yours to decide, just as they would be inside another folder.
4. It lists your apps and where each one came from (the App Store, Homebrew, an installer, dragged in by hand). Only the apps that are part of macOS are left behind. An Apple app you installed yourself, like Xcode from Apple's developer site, is treated like any other app.
5. It prints a report, and saves the whole map as JSON.

Some things only you can decide, like an old OneDrive folder that no longer syncs. Scan asks about those and remembers what you said.

## The five labels

| Label | What happens on the new Mac | Examples |
| --- | --- | --- |
| Move | recommended for migration, not a guarantee of inclusion | `~/.ssh`, `~/.zshrc`, `~/code`, editor settings, app data |
| Make again | installed or downloaded again, not copied | `node_modules`, `.venv`, `~/.cargo/registry`, Homebrew and App Store apps |
| Cloud-managed | skipped; confirm uploads before relying on the new Mac to download it | iCloud Drive, Dropbox, OneDrive, Google Drive |
| Leave | not needed on the new Mac | caches, logs, crash reports, the Trash |
| You decide | scan cannot tell, so it asks you | shell history, an old cloud folder that no longer syncs |

Scan suggests Move for unfamiliar items. Use `--move` to include a local folder
and `--preview` to confirm the selection before copying.

Cloud folders are recognised by what the cloud app itself says, not by their name:

- a folder in `~/Library/CloudStorage` counts as in a cloud only while its app still syncs it (macOS puts a File Provider attribute on it). Without that attribute it is an old copy, and scan asks you about it;
- Desktop and Documents count as in iCloud only when "Desktop and Documents Folders" is on;
- a Dropbox folder counts only when the Dropbox app lists it, wherever it is in your home folder. If that is one of the big folders scan normally lists one entry at a time, like `~/.config`, it stays one entry and is not listed.

Scan never walks into a cloud folder, so it never makes macOS download a file. That includes the list of apps: an apps folder in a cloud, or a link that leads into one, is not opened.

### Check uploads before erasing the old Mac

`scan` and `capture` ask macOS for iCloud upload metadata. They count items
waiting to upload, uploading, failed or missing a status. Only counts are
reported. An empty result, denied access or an eight-second timeout means
**unverified**, not synced. Even a clean result covers only items macOS
exposes to this process, not the whole account.

For other providers, check the sync app yourself. A pending, failed or
unverified upload means exit 3. Capture can still publish the local backup,
and its report carries the warning to the new Mac. No unsynced file is
automatically copied out of a cloud folder. Resolve errors, wait for sync,
then confirm the latest files on the new Mac before erasing the old one.

## Home mode

Use the same updated build on both Macs. **Home mode is opt-in.** It adds
supported local files to the regular configuration and repository backup.
It is not a disk clone or live snapshot. Quit browsers and apps on both Macs
and leave room for a private staging copy and the encrypted bundle.

```bash
# Old Mac
./migrate scan --all
./migrate scan --preview --home
# Optional: ./migrate scan --skip ~/Downloads
# Start ./migrate receive on the new Mac, then on the old Mac:
./migrate send --home
```

For an external drive, use `./migrate --data /Volumes/Transfer/Mac capture --home`.
Preview with the same `--data` path. Restore on the new Mac as usual, including
the encrypted step. `send --skip-capture` does not recalculate choices.

The preview lists the **additional encrypted files**, not the size of the
regular backup, installed packages or Git history. It uses a fresh scan, not
an old report. `SKIP` explains exclusions. `REVIEW` identifies locations
that are not copied wholesale. Check these and `migrate audit` before wiping
anything. A file added after preview can be included at capture time.

Home mode includes loose files, ordinary local folders, non-repository work
in known code folders, supported shell and Git settings, editor files, agent
instructions and skills, app assets and bookmark files. Repositories found
under code roots go through the Git collector. Automatic selections skip
recognized cloud folders, links, other disks, apps, rebuildable dependencies,
known caches and items the catalog leaves for your decision, such as VMs.
Use `--move` and `--skip` for exceptions. Explicit moves include dependencies
inside the selected folder. The most specific saved choice wins.

The entire Library, hidden tool profiles, application databases, Mail,
Messages, live browser sessions and the login keychain are **not** included
automatically. Only supported locations inside those folders are portable.
The selected-file path rejects Keychain databases, `.mobileconfig`, `.p12`
and `.pfx` files. Use the [manual checklist](RUNBOOK.md) for identity data.

### Check what arrived

Home capture puts its coverage notes inside the encrypted bundle. After
unlocking it, restore saves a private `home-<fingerprint>.txt` under
`~/.migration-machine-state/` on the new Mac. Treat it as private: it names
your files. It records scan exclusions by path or subtree and the outcome for
each file in the home selection. Regular backup phases and Git have their own
checks. The report is a record of that restore, not a live inventory.

Run `migrate doctor` before retiring the old Mac. It checks the final bytes
of `VERIFIED` additions and `IDENTICAL` files against the saved hashes, including
rewritten settings. `KEPT` means a local version won, not that it matches.
Check `SKIP` and `REBUILD` against your choices, use the app's export or the
regular backup for `REVIEW`, and fix access on the old Mac for `UNRESOLVED`.
Doctor flags changed or missing files, incomplete reports and items needing
review. After undo, removed additions will appear missing. `migrate finish`
includes the summary and report path.

## Browser profiles and agents

`scan --all` lists Safari bookmarks, Firefox profile bookmark backups and
`Default` or numbered profiles for Chrome (including Beta and Canary), Edge,
Brave, Chromium and Vivaldi. A local file does not prove browser sync is on
or off. To select a single profile instead of using home mode:

```bash
./migrate scan --move "$HOME/Library/Application Support/Google/Chrome/Profile 2/Bookmarks"
./migrate scan --preview
```

Home mode also includes Chromium `Custom Dictionary.txt` and Firefox
`persdict.dat` spelling dictionaries where present.
For Chromium browsers, home mode also includes supported display and download
options. To select them separately, use the profile's `Preferences` path
instead of `Bookmarks`. The normal scan reads names and sizes only. Preview
and capture parse selected JSON (up to 16 MiB) to extract only the bookmark
bar, home and forward button visibility, download prompt and default font
sizes. No account information, cookies or saved sessions are part of this export.
Restore validates that same list before writing.

Files return to their original relative paths. No profile is registered or
merged. Existing files stay intact. For Firefox, use the browser's bookmark
restore UI to choose a backup if needed. Use browser sync or the browser's
own export for other data. Sign in again on the new Mac.

Agent choices include Claude commands, agents and `CLAUDE.md`, Copilot
agents and instructions, Codex prompts and `AGENTS.md`, Gemini commands and
`GEMINI.md`, Cursor rules, OpenCode agents and commands, and `.agents/AGENTS.md`.
Review local instructions before enabling an agent on the destination.

## Review local app data

`./migrate scan --all` lists storage folders under `~/Library/Application Support`
and `~/Library/Containers`. The size and file count describe the whole measured
folder, not just the files you can select. A bundle ID matches an app even
after a rename. A **name match** is a hint only. **Unmatched** folders can
belong to apps that are no longer installed. Restore always uses the original
relative path, never a guessed app name.

For example, if your app stores templates here, quit it on both Macs and run:

```bash
./migrate scan --move "$HOME/Library/Application Support/Studio/Templates"
./migrate scan --preview
```

You can select `Templates`, `Presets`, `Snippets`, `Themes`, `Palettes`,
`Brushes`, `Keymaps`, `KeyBindings`, `Color Schemes`, `Dictionaries`,
`Swatches`, `Styles` and `Layouts` directly under an eligible app's support folder or under
`~/Library/Containers/<bundle-id>/Data/Library/Application Support/`.
Select individual files or use `--skip` for exceptions. These selections
travel encrypted. Restore keeps existing files and undo removes additions.
Preview checks names, not contents. Review the list before sending. If a
known cache, session directory or database file blocks capture, exclude it
and preview again. Whole profiles, shared group containers and arbitrary
databases are not supported by this feature.

## Capture selected files, developer settings and skills

Regular `migrate capture` and `migrate send` now apply saved file choices.
Start `migrate receive` on the new Mac, then on the old Mac:

```bash
./migrate scan --all
./migrate scan --move ~/Clients --skip ~/Clients/archive
./migrate scan --preview
./migrate send
```

Use your own folder names. The preview lists every regular file selected by
your saved moves, after nested skips, with its size and a total in bytes.
It does not copy files, create a data folder or open an encrypted bundle.
It excludes the usual backup, so it is not a total for the entire migration.
Use the same `--data` location for preview and capture. Capture checks the
current files again, so later edits can change the total.

The usual backup and selected files travel together. The selected files go
only in the encrypted bundle, even when a regular collector would copy them
in plaintext. Restore adds them during the secrets step and keeps existing
files at those paths, even with `--replace-existing`. Regular file copies also
keep existing files by default.
Restore refuses the selected set before writing it if a path would land inside
the new Mac's detected Dropbox or iCloud Desktop/Documents folders, installation,
state or transfer directory.
`--skip` excludes matching paths from file copies, including encrypted ones.
Generated inventories such as installed packages are not file copies.
Git history can contain skipped files, so skip the entire repository or reset
choices inside it. For a repository copied as an ordinary folder outside the
Git search roots, you can also skip its `.git` directory along with the files.
Capture stops if it cannot safely filter a folder, if
encryption is off with moves saved, or if a move is unsupported.

Choices persist. Use `./migrate scan --reset all` to return to the usual
backup. `send --skip-capture` sends an existing backup unchanged.

For **only** the selected files, use a new data folder instead:

```bash
./migrate --data ~/work-transfer capture --selected
./migrate --data ~/work-transfer verify
./migrate --data ~/work-transfer send --skip-capture
```

Start `migrate receive` on the new Mac before sending. Point `migrate restore`
at the received data folder. Restore asks for the passphrase, adds missing files
and keeps existing ones. `migrate undo` can remove those additions.

Run `./migrate scan --all` to see which developer settings and local skills are
available. Pick the ones you want before capture. For example, if you have
Neovim and a local skill called `review`:

```bash
./migrate scan --move ~/.config/nvim --move ~/.agents/skills/review
```

You can select any of these paths or a file or folder inside a listed directory:

- The local app asset folders listed above.
- Personal files under Desktop, Documents, Downloads, Movies, Music, Pictures,
  Public, Sites and ordinary local folders directly under your home, such as
  `~/Clients` or `~/Design work`. Choose a folder or a file inside one.
  Hidden profiles, Library, Applications, known sync roots, virtual machine
  bundles and standard repository roots like `~/code` are not custom folders.
  Use the regular repository migration for code. Links are not followed.
- `skills/` under `~/.agents`, `~/.copilot`, `~/.claude`, `~/.codex`, `~/.cursor`,
  `~/.gemini`, `~/.config/opencode` or `~/.config/github-copilot`. Scan lists
  individual skills with a `SKILL.md` file. Select a skill folder to bring its
  scripts and references too. Review scripts before using them on the new Mac.
- `~/.config/` folders for `nvim`, `helix`, `tmux`, `alacritty`, `kitty`,
  `wezterm`, `ghostty` and `zellij`, plus `~/.config/starship.toml`, `~/.vimrc`,
  `~/.ideavimrc`, `~/.tmux.conf`, `~/.editorconfig`, `~/.wezterm.lua` and `~/.ripgreprc`.
- `settings.json`, `keybindings.json` and `snippets/` in the default User folder
  of VS Code, Cursor and VSCodium. Xcode supports `KeyBindings`, `CodeSnippets`,
  `FontAndColorThemes` and `IDETemplateMacros.plist` under `~/Library/Developer/Xcode/UserData`.

Without `--home`, only explicit `--move` choices supplement the backup. Whole agent profiles and the entire
`~/.config` directory are not supported. This mode adds missing files, not
installed tools or extensions. It never merges the contents of an existing
settings file. The closest choice wins, including a move inside a skip.
Reset unsupported moves first. Capture reads the
current files, not the saved size estimates. It skips recognised Dropbox and
iCloud folders, links, other disks, special files and `.DS_Store`. It refuses
app bundles and missing selections. It copies regular file contents, not empty
folders, Finder tags, extended attributes or permissions lists. Close files
before capture. This is not a live backup.

## Your choices

```bash
./migrate scan --move ~/Documents/Work     # copy it to the new Mac
./migrate scan --skip ~/Documents/old      # leave it on this Mac
./migrate scan --reset ~/Documents/Work    # forget that choice
./migrate scan --reset all                 # forget every choice
./migrate scan                             # see the map with your choices
```

- A choice covers everything inside a folder unless you choose differently for something inside it. Scan's normal exclusions, such as `node_modules`, do not apply inside an explicit move.
- The map can record choices outside the supported move list. Reset unsupported moves before capture.
- The one exception is migration-machine's own folders: where it is installed, its records for this Mac (`~/.migration-machine-state`) and the data folder. Choices never change them, wherever they are, because the data folder is what travels and the records hold this Mac's undo backups. A choice for one of them, or for something inside one, is shown with "(migration-machine's own folder: a choice does not change it)". A choice for a folder that holds one still applies to everything else in it.
- A choice for an app in `~/Applications` shows in the apps list too, under "by your choice".
- A folder in a cloud is never opened, whatever you choose.
- `--move`, `--skip` and `--reset` only record the choice. They can be repeated in one command, and if any path is refused, none is recorded.
- The path must be a file or folder inside your home folder (not the home folder itself), and must exist.
- A choice for a path that no longer exists is shown with "(it no longer exists)", so you can forget it.

## What it reads

- Names, sizes and dates of files and folders. Never their contents.
- A few small settings files: Finder's preferences (is iCloud Desktop and Documents on?), Dropbox's `~/.dropbox/info.json` (which folders it syncs), each app's `Info.plist` (name, id, version) and Homebrew's record of the casks it installed.
- One attribute on each folder in `~/Library/CloudStorage`, which never starts a download.
- The Mac's model, chip and macOS version, and whether it is managed by an organisation (`profiles status`), so the report can say so.

Nothing is sent anywhere. The map is saved on this Mac only:

- `~/.migration-machine-state/scan/latest.json`, the last map;
- `~/.migration-machine-state/scan/choices.txt`, your choices, one `move` or `skip` and a path per line.

Both are readable only by you (mode 600, in a folder with mode 700). They are kept outside the data folder, because they describe this Mac and must not travel with a capture.

In a `git clone`, the first scan builds the helper (`mm-link`) with your Go, as `send` and `receive` do. Go itself then records its usual local usage counters in `~/Library/Application Support/go`, as it does for any `go` command. A release download includes the helper, so nothing is built.

The map names your files and folders. Treat it like a directory listing: share it only with someone you would show your home folder to.

## When macOS asks for permission

macOS protects some folders (Mail, Messages, Safari, other apps' containers). The first time scan reaches one, macOS may ask whether your terminal app may see them. Allow it for a complete map.

What could not be read is listed under "Could not look inside". In the map, each one has a reason:

| Reason | Meaning |
| --- | --- |
| protected | macOS keeps it private. Turn on your terminal app in System Settings > Privacy & Security > Full Disk Access, then scan again |
| no-permission | your user cannot read it (often made by a command run as an administrator) |
| other-disk | a folder on another disk is mounted here; scan does not cross into it |
| too-deep | more than 512 folders deep |
| error | anything else; the message says what |

Only problems in places that would be copied (Move or You decide) count. A protected cache is left behind anyway, so it is not a problem.

## Options

```
migrate scan [--all] [--json]
migrate scan --preview [--home]
migrate scan --move PATH | --skip PATH | --reset PATH | --reset all
```

- `--all` lists every item, not just the biggest in each group.
- `--preview` runs separately after recording choices. Add `--home` to include automatic home selections without saving them.
- `--json` prints the map as JSON on standard output, and nothing else there.

Exit codes:

| Code | Meaning |
| --- | --- |
| 0 | everything is decided, and everything that would be copied could be read |
| 1 | the scan failed |
| 2 | refused (a bad option or path); nothing was done |
| 3 | a choice, unreadable path or cloud upload needs review |
| 130 | stopped with Ctrl-C |

## The map file

`latest.json` (and `--json`) has `"schema": 1`. The main fields:

- `mac`: `model`, `os`, `build`, `chip`, `user`, `managed`, `mdm_server`.
- `totals`: `bytes` (space on disk, as Finder shows), `size` (the files' lengths) and `files`, in total and per label.
- `items`: one per top-level entry. Each has `path` (relative to the home folder), `label`, `suggested` (the rule's label, before your choice), `choice`, `rule`, `kind`, `why`, `unknown`, `measured`, `bytes`, `size`, `files`, `link` (where a link points) and `parts`.
- `parts`: groups inside an item with another label. Each has `rule`, `label`, `choice`, `kind`, `why`, `count`, `paths` (up to a few examples), `bytes`, `size`, `files`.
- `apps`: `name`, `path`, `id`, `version`, `source` (`app-store`, `iphone-app`, `homebrew`, `setapp`, `adobe`, `web-app`, `installer`, `by-hand`, `apple`), `label`, `why`, `cask` or `package` when known, and `choice` when one of your choices covers it.
- `choices`: `path`, `choice`, `missing` when the path is gone, and `ignored` when it is at or inside one of migration-machine's own folders.
- `developer_selections`: available developer settings and skill paths relative to home, omitted when none were found. These are suggestions, not saved choices.
- `local_folders`: selectable top-level folders, omitted when none were found. These are not automatically copied.
- `app_data`: storage locations with `path`, `bytes`, `files`, optional `incomplete`, matched `app` and `match` (`bundle-id` or `name`) when known, and `selectable` asset folders when present. These sizes already count toward the home total.
- `bookmarks`: `browser`, `profile`, home-relative `path` and `size` in bytes. Bookmark titles and URLs are not read by scan.
- `browser_settings`: the same fields for supported Chromium preference sources. Preview reports the filtered size, not the original size.
- `browser_dictionaries`: the same fields for per-profile spelling dictionaries.
- `uploads` (when cloud folders are detected): `icloud` and `other_providers` indicate which checks apply. `checked` counts iCloud items with a known status, including `pending` and `failed`. `unknown` counts items with no status. Zero checked items never confirms sync.
- `problems`: `path` (relative to the home folder, or a full path for an apps folder outside it, like `/Applications`), `reason`, `error`, `label`; `problems_total`, and `problems_copied` for the ones that count. An apps folder that cannot be read counts; one that does not exist does not.
- `seconds`: how long the scan took.

A hard link is counted once, in whichever folder scan reaches first, so totals are never counted twice.

## Limits

- Use the same updated version on both Macs. Restore uses the bundled helper to check selected paths and the file count before adding them. Scan suggestions are not automatic selections.
- Choices inside a cloud folder do nothing, because scan does not walk into cloud folders.
- Only your home folder and the apps in `/Applications` and `~/Applications` are mapped. Files elsewhere (another disk, `/usr/local`, `/opt`) are not.
- The rules are a best guess. When one is wrong for you, a choice overrides it.
