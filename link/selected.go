package main

import (
	"flag"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
)

// A directory selection covers its descendants, never the enclosing agent profile.
var developerDirs = map[string]bool{
	".claude/commands": true, ".claude/agents": true, ".copilot/agents": true,
	".copilot/instructions": true, ".codex/prompts": true, ".cursor/rules": true,
	".gemini/commands": true, ".config/opencode/agents": true, ".config/opencode/commands": true,
	".agents/skills": true, ".copilot/skills": true, ".claude/skills": true,
	".codex/skills": true, ".cursor/skills": true, ".gemini/skills": true,
	".config/opencode/skills": true, ".config/github-copilot/skills": true,
	".config/nvim": true, ".config/helix": true, ".config/tmux": true,
	".config/alacritty": true, ".config/kitty": true, ".config/wezterm": true,
	".config/ghostty": true, ".config/zellij": true,
	"Library/Developer/Xcode/UserData/KeyBindings":        true,
	"Library/Developer/Xcode/UserData/CodeSnippets":       true,
	"Library/Developer/Xcode/UserData/FontAndColorThemes": true,
}

var developerFiles = map[string]bool{
	".claude/CLAUDE.md": true, ".codex/AGENTS.md": true, ".gemini/GEMINI.md": true,
	".copilot/copilot-instructions.md": true, ".agents/AGENTS.md": true,
	".vimrc": true, ".ideavimrc": true, ".tmux.conf": true, ".editorconfig": true,
	".wezterm.lua": true, ".config/starship.toml": true, ".ripgreprc": true,
	"Library/Developer/Xcode/UserData/IDETemplateMacros.plist": true,
}

func init() {
	for _, editor := range []string{"Code", "Cursor", "VSCodium"} {
		base := "Library/Application Support/" + editor + "/User/"
		developerFiles[base+"settings.json"] = true
		developerFiles[base+"keybindings.json"] = true
		developerDirs[base+"snippets"] = true
	}
}

// Reuse the scan walk: no additional directory reads or skill contents needed.
func (s *scanner) noteDeveloper(rel string, info fs.FileInfo) {
	if info.Mode().IsRegular() && info.Name() == "SKILL.md" {
		rel = filepath.Dir(rel)
		parent := filepath.Dir(rel)
		if !developerDirs[parent] || !strings.HasSuffix(parent, "/skills") {
			return
		}
	} else if !(info.IsDir() && developerDirs[rel] || info.Mode().IsRegular() && developerFiles[rel]) {
		return
	}
	if strings.ContainsAny(rel, "\t\r\n") {
		return
	}
	s.devMu.Lock()
	s.devPaths = append(s.devPaths, rel)
	s.devMu.Unlock()
}

// Match reserved names even on a case-insensitive destination. Only ordinary
// home folders qualify; a profile or Library needs its specific rules below.
func localFolder(root string) bool {
	if strings.HasPrefix(root, ".") || strings.ContainsAny(root, "/\x00\t\r\n") {
		return false
	}
	lower := strings.ToLower(root)
	switch lower {
	case "", "library", "applications", "migration-data", "icloud drive":
		return false
	}
	switch filepath.Ext(lower) {
	case ".app", ".photoslibrary", ".utm", ".pvm", ".vmwarevm":
		return false
	}
	for i := range unitRules {
		r := &unitRules[i]
		if len(r.segs) != 1 {
			continue
		}
		if ok, _ := filepath.Match(strings.ToLower(r.Path), lower); ok {
			return r.ID == "home-other" || r.ID == "home-files" || r.ID == "icloud-archive"
		}
	}
	return false
}

func selectable(rel string, dir bool) bool {
	root, _, _ := strings.Cut(rel, "/")
	return selectableUnder(rel, dir, localFolder(root))
}

func selectableUnder(rel string, dir, local bool) bool {
	if !fs.ValidPath(rel) || strings.ContainsAny(rel, "\x00\t\r\n") {
		return false
	}
	for _, component := range strings.Split(rel, "/") {
		switch strings.ToLower(filepath.Ext(component)) {
		case ".keychain", ".keychain-db", ".p12", ".pfx", ".mobileconfig":
			return false
		}
	}
	if local {
		return true
	}
	if developerFiles[rel] || portableConfig(rel) {
		return !dir
	}
	if browser, _ := bookmark(rel); browser != "" {
		return !dir
	}
	if browser, _ := browserSettings(rel); browser != "" {
		return !dir
	}
	if browser, _ := browserDictionary(rel); browser != "" {
		return !dir
	}
	if developerDirs[rel] {
		return dir
	}
	if asset := appAssetRoot(rel); asset != "" {
		if rel == asset {
			return dir
		}
		for _, part := range strings.Split(strings.ToLower(rel[len(asset)+1:]), "/") {
			switch part {
			case "cache", "caches", "logs", "sessions", "cookies", "local storage", "session storage", "indexeddb", "login data":
				return false
			}
			switch filepath.Ext(part) {
			case ".sqlite", ".sqlite3", ".db", ".sqlite-wal", ".sqlite-shm", ".sqlite3-wal", ".sqlite3-shm", ".db-wal", ".db-shm":
				return false
			}
		}
		return true
	}
	for p := filepath.Dir(rel); p != "."; p = filepath.Dir(p) {
		if developerDirs[p] {
			return true
		}
	}
	return false
}

// Validate the complete mounted selection before the shell places the first file.
func listSelected(args []string, out io.Writer) error {
	if len(args) < 2 {
		return refusef("expected a selected folder and file count")
	}
	want, err := strconv.Atoi(args[1])
	if err != nil || want <= 0 {
		return refusef("invalid selected file count")
	}
	var protected []string
	home := os.Getenv("HOME")
	realHome, err := filepath.EvalSymlinks(home)
	if err != nil && len(args) > 2 {
		return err
	}
	s := &scanner{o: scanOptions{home: home}, realHome: realHome}
	for _, dir := range args[2:] {
		abs, err := filepath.Abs(dir)
		if err != nil {
			return err
		}
		if real, err := filepath.EvalSymlinks(abs); err == nil {
			abs = real
		}
		if rel, ok := s.relOf(abs); ok {
			protected = append(protected, strings.ToLower(rel)+"/")
		}
	}
	if len(args) > 2 {
		for rel := range s.dropboxFolders() {
			protected = append(protected, strings.ToLower(rel)+"/")
		}
		desktop, documents := s.icloudFolders()
		if desktop {
			protected = append(protected, "desktop/")
		}
		if documents {
			protected = append(protected, "documents/")
		}
	}
	count := 0
	local := map[string]bool{}
	err = filepath.WalkDir(args[0], func(name string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if entry.IsDir() {
			if strings.HasSuffix(strings.ToLower(entry.Name()), ".app") {
				return refusef("unexpected app bundle in the selected files")
			}
			return nil
		}
		rel, err := filepath.Rel(args[0], name)
		root, _, _ := strings.Cut(rel, "/")
		if _, ok := local[root]; !ok {
			local[root] = localFolder(root) || codeRoot(root)
		}
		if err != nil || !entry.Type().IsRegular() || !selectableUnder(rel, false, local[root]) {
			return refusef("unexpected path in the selected files: %q", rel)
		}
		lower := strings.ToLower(rel) + "/"
		for _, prefix := range protected {
			if strings.HasPrefix(lower, prefix) {
				return refusef("selected file overlaps a synced or migration-machine folder on this Mac: %q", rel)
			}
		}
		if browser, _ := browserSettings(rel); browser != "" {
			fi, err := entry.Info()
			if err != nil {
				return err
			}
			if err := validateBrowserSettings(name, fi); err != nil {
				return err
			}
		}
		count++
		_, err = fmt.Fprintf(out, "%s\x00", rel)
		return err
	})
	if err != nil {
		return err
	}
	if count != want {
		return refusef("the selected file count does not match the capture")
	}
	return nil
}

// The report samples paths within a group. Never use those samples as a copy list.
// Re-evaluate the saved choices against the current tree in a fresh private stage.
func cmdSelected(args []string, out, errw io.Writer) int {
	flags := flag.NewFlagSet("stage-selected", flag.ContinueOnError)
	home := flags.String("home", "", "")
	state := flags.String("state", "", "")
	data := flags.String("data", "", "")
	install := flags.String("install", "", "")
	dest := flags.String("dest", "", "")
	combined := flags.Bool("combined", false, "")
	noEncryption := flags.Bool("no-encryption", false, "")
	preview := flags.Bool("preview", false, "")
	whole := flags.Bool("whole-home", false, "")
	err := parseFlags(flags, args)
	if err == nil {
		if *preview && (*combined || *dest != "") {
			err = refusef("preview requires no staging destination")
		} else if *whole {
			err = stageHome(*home, *state, *data, *install, *dest, *preview, *noEncryption, out)
		} else if *combined {
			err = stageCombined(*home, *state, *data, *install, *dest, *noEncryption, out)
		} else if !*preview && *dest == "" {
			err = refusef("expected a staging destination")
		} else {
			err = stageSelected(*home, *state, *data, *install, *dest, out)
		}
	}
	if err != nil {
		fmt.Fprintf(errw, "ERROR: %v\n", err)
		return exitCode(err)
	}
	return 0
}

func stageSelected(home, state, data, install, dest string, out io.Writer) error {
	choices, err := readChoices(filepath.Join(state, "scan/choices.txt"), home)
	if err != nil {
		return err
	}
	return stageChoices(home, state, data, install, dest, choices, out)
}

// The regular collectors must omit both skips and moves. Only the encrypted,
// add-only selection owns moved files. Use one snapshot even if choices change.
func stageCombined(home, state, data, install, dest string, noEncryption bool, out io.Writer) error {
	file := filepath.Join(state, "scan/choices.txt")
	fi, err := os.Lstat(file)
	if err != nil || !fi.Mode().IsRegular() || dest == "" {
		return refusef("cannot load saved scan choices from %s", file)
	}
	choices, err := readChoices(file, home)
	if err != nil {
		return err
	}
	if current, err := os.Lstat(file); err != nil || !os.SameFile(fi, current) {
		return refusef("scan choices changed while loading; run capture again")
	}
	return stagePlan(home, state, data, install, dest, choices, noEncryption, out)
}

func stagePlan(home, state, data, install, dest string, choices []Choice, noEncryption bool, out io.Writer) error {
	move := false
	var exclusions strings.Builder
	for _, c := range choices {
		if strings.ContainsAny(c.Path, "\x00\t\r\n") {
			return refusef("invalid scan choice: %q", c.Path)
		}
		move = move || c.Choice == choiceMove
		if c.automatic && !strings.Contains(c.Path, "/") && codeRoot(c.Path) {
			// Git repositories under code roots still use the repository collector.
			continue
		}
		fmt.Fprintln(&exclusions, c.Path)
	}
	if dest == "" {
		if !move {
			fmt.Fprintln(out, "No additional home files to include.")
			return nil
		}
		return stageChoices(home, state, data, install, dest, choices, out)
	}
	if move {
		if noEncryption {
			return refusef("scan moves require encryption; enable CAPTURE_SECRETS or reset the moves")
		}
		if err := stageChoices(home, state, data, install, dest, choices, out); err != nil {
			return err
		}
	}
	return os.WriteFile(dest+".exclude", []byte(exclusions.String()), 0600)
}

func stageChoices(home, state, data, install, dest string, choices []Choice, out io.Writer) error {
	preview := dest == ""
	if !filepath.IsAbs(home) || state == "" || data == "" || install == "" {
		return refusef("expected home, state, data and install folders")
	}
	real, err := filepath.EvalSymlinks(home)
	if err != nil {
		return err
	}
	s := &scanner{o: scanOptions{home: home}, realHome: real}
	s.dropbox = s.dropboxFolders()
	desktop, documents := s.icloudFolders()
	roots := map[string]bool{}
	parents := map[string]bool{}
	pending := map[string]bool{}
	moveNames := map[string]string{}
	for _, c := range choices {
		if c.Choice != choiceMove {
			continue
		}
		root, _, _ := strings.Cut(c.Path, "/")
		if !(c.automatic && codeRoot(root)) && !selectable(c.Path, true) && !selectable(c.Path, false) {
			return refusef("unsupported selection ~/%s; choose a folder listed by migrate scan --all, not a whole profile", c.Path)
		}
		if strings.EqualFold(root, "Desktop") && desktop || strings.EqualFold(root, "Documents") && documents || s.inDropbox(c.Path) {
			return refusef("~/%s is in a synced folder; not copying it", c.Path)
		}
		roots[root] = false
		pending[c.Path] = true
		moveNames[strings.ToLower(c.Path)] = c.Path
		for p := filepath.Dir(c.Path); p != "."; p = filepath.Dir(p) {
			parents[p] = true
		}
	}
	if len(roots) == 0 {
		return refusef("no files selected; run migrate scan --move PATH first")
	}
	// On a case-insensitive Mac the spelling typed for --skip can differ from
	// the directory entry. Never publish a capture with an unmatched exclusion.
	unseenSkips := map[string]bool{}
	for _, c := range choices {
		if c.Choice != choiceSkip {
			continue
		}
		for p := c.Path; p != "."; p = filepath.Dir(p) {
			if move := moveNames[strings.ToLower(p)]; move != "" && p != move {
				return refusef("inconsistent spelling in choices: ~/%s and ~/%s", p, move)
			}
		}
		if choiceAbove(filepath.Dir(c.Path), choices) == choiceMove {
			unseenSkips[c.Path] = true
		}
	}
	fi, err := os.Stat(home)
	if err != nil {
		return err
	}
	s.rootDev = statOf(fi).dev
	// Walk the actual directory entry, not a differently cased alias that
	// could bypass a saved skip or a Dropbox root on macOS.
	entries, err := readDir(home)
	if err != nil {
		return err
	}
	for _, e := range entries {
		if _, wanted := roots[e.Name()]; wanted {
			roots[e.Name()] = true
		}
	}
	for root, found := range roots {
		if !found {
			return refusef("missing folder or spelling mismatch: ~/%s; check migrate scan", root)
		}
	}
	var excluded []fs.FileInfo
	dirs := []string{state, data, install}
	if !preview {
		dirs = append(dirs, filepath.Dir(dest))
	}
	for _, dir := range dirs {
		info, err := os.Stat(dir)
		if (dir == state || preview && dir == data) && os.IsNotExist(err) {
			continue
		}
		if err != nil {
			return err
		}
		excluded = append(excluded, info)
	}
	if preview {
		section(out, "Selected files only (preview, no files copied)")
	} else if err := os.Mkdir(dest, 0700); err != nil {
		return err
	}
	count := 0
	var size int64
	var repositories strings.Builder
	parts := newPartIndex(partRules)
	index := choiceIndex{}
	for _, c := range choices {
		index[c.Path] = c
	}
	for _, root := range slices.Sorted(maps.Keys(roots)) {
		code := codeRoot(root)
		local := localFolder(root) || code
		err := filepath.WalkDir(s.abs(root), func(name string, entry fs.DirEntry, err error) error {
			if err != nil {
				return err
			}
			rel, err := filepath.Rel(home, name)
			if err != nil {
				return err
			}
			choice := index.closest(rel)
			move := choice.Choice == choiceMove
			delete(unseenSkips, rel)
			if !move && !parents[rel] {
				if entry.IsDir() {
					return filepath.SkipDir
				}
				return nil
			}
			if s.inDropbox(rel) {
				fmt.Fprintf(out, "Skipping synced folder: %q\n", rel)
				if entry.IsDir() {
					return filepath.SkipDir
				}
				return nil
			}
			info, err := entry.Info()
			if err != nil {
				return err
			}
			if statOf(info).dev != s.rootDev || info.Mode()&os.ModeSymlink != 0 {
				fmt.Fprintf(out, "Skipping link or other disk: %q\n", rel)
				if entry.IsDir() {
					return filepath.SkipDir
				}
				return nil
			}
			if strings.ContainsAny(rel, "\t\r\n") {
				return refusef("cannot journal a selected path with tabs or line breaks: %q", rel)
			}
			if entry.IsDir() {
				for _, dir := range excluded {
					if os.SameFile(info, dir) {
						if choice.automatic {
							delete(pending, rel)
						}
						return filepath.SkipDir
					}
				}
			}
			if move && choice.automatic {
				reason := ""
				if !selectableUnder(rel, entry.IsDir(), local) {
					reason = "not portable; review separately"
				}
				if r := parts.find(rel, entry.Name(), !entry.IsDir(), s.exists); r != nil && r.Label != Move {
					reason = r.Why
				}
				if entry.IsDir() && strings.HasSuffix(strings.ToLower(entry.Name()), ".app") {
					reason = "install the app separately"
				}
				if reason == "" && code && entry.IsDir() {
					if _, err := os.Lstat(filepath.Join(name, ".git")); err == nil {
						reason = "handled separately by repository capture; check migrate audit"
						fmt.Fprintln(&repositories, rel)
					} else if !os.IsNotExist(err) {
						return err
					}
				}
				if reason != "" {
					delete(pending, rel)
					for skip := range unseenSkips {
						if strings.HasPrefix(skip, rel+"/") && !parents[rel] {
							delete(unseenSkips, skip)
						}
					}
					fmt.Fprintf(out, "  SKIP %s: %s\n", shellTilde(rel), reason)
					if parents[rel] {
						index[rel] = Choice{Path: rel, Choice: choiceSkip}
						return nil
					}
					if entry.IsDir() {
						return filepath.SkipDir
					}
					return nil
				}
			}
			if move && !choice.automatic && !selectableUnder(rel, entry.IsDir(), local) {
				return refusef("unsupported file or folder at ~/%s; exclude it with migrate scan --skip %s", rel, shellTilde(rel))
			}
			if entry.IsDir() {
				if strings.HasSuffix(strings.ToLower(entry.Name()), ".app") {
					return refusef("app bundles are not supported in selected capture: ~/%s", rel)
				}
				if move && entry.Name() == ".git" {
					repo := filepath.Dir(rel) + "/"
					for _, c := range choices {
						if c.Choice == choiceSkip && strings.HasPrefix(c.Path, repo) {
							return refusef("git history may contain skipped files in ~/%s; skip the whole repository or its .git directory", repo)
						}
					}
				}
				delete(pending, rel)
				return nil
			}
			if !move || !info.Mode().IsRegular() || entry.Name() == ".DS_Store" {
				if move {
					fmt.Fprintf(out, "SKIP %q: special file or Finder metadata\n", rel)
				}
				return nil
			}
			length := info.Size()
			if browser, _ := browserSettings(rel); browser != "" {
				clean, err := portableSettings(name, info)
				if err != nil {
					return err
				}
				if len(clean) == 0 {
					delete(pending, rel)
					fmt.Fprintf(out, "  SKIP %s: no portable preferences\n", shellTilde(rel))
					return nil
				}
				length = int64(len(clean))
				if !preview {
					if err := writeSettings(dest, rel, clean); err != nil {
						return err
					}
				}
			} else if !preview {
				if err := copySelected(name, filepath.Join(dest, rel), info); err != nil {
					return err
				}
			}
			if preview {
				if _, err := fmt.Fprintf(out, "  %12d bytes  %s\n", length, shellTilde(rel)); err != nil {
					return err
				}
			}
			count++
			size += length
			delete(pending, rel)
			return nil
		})
		if err != nil {
			return err
		}
	}
	for rel := range pending {
		return refusef("selected path missing or excluded: ~/%s; check migrate scan", rel)
	}
	for rel := range unseenSkips {
		return refusef("could not confirm the skip for ~/%s; check its spelling or reset the choice", rel)
	}
	if !preview && repositories.Len() > 0 {
		if err := os.WriteFile(dest+".repos", []byte(repositories.String()), 0600); err != nil {
			return err
		}
	}
	if count == 0 {
		onlyAuto := true
		for _, c := range choices {
			if c.Choice == choiceMove && !c.automatic {
				onlyAuto = false
			}
		}
		if onlyAuto {
			if !preview {
				if err := os.Remove(dest); err != nil {
					return err
				}
			}
			fmt.Fprintln(out, "No additional home files to include.")
			return nil
		}
		return refusef("no regular files selected; nothing was published")
	}
	if preview {
		_, err := fmt.Fprintf(out, "Selected: %d file(s), %d bytes. Existing files on the new Mac will be kept.\n", count, size)
		return err
	}
	fmt.Fprintf(out, "Staged %d selected file(s) for encryption.\n", count)
	return nil
}

func copySelected(src, dst string, before fs.FileInfo) error {
	in, err := openRegular(src)
	if err != nil {
		return err
	}
	defer in.Close()
	if opened, err := in.Stat(); err != nil || !os.SameFile(before, opened) {
		return fmt.Errorf("file changed before capture: %s", src)
	}
	if err := os.MkdirAll(filepath.Dir(dst), 0700); err != nil {
		return err
	}
	out, err := os.OpenFile(dst, os.O_WRONLY|os.O_CREATE|os.O_EXCL, before.Mode().Perm())
	if err != nil {
		return err
	}
	n, err := io.Copy(out, in)
	closeErr := out.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	after, err := in.Stat()
	if err != nil {
		return err
	}
	current, err := os.Lstat(src)
	if err != nil || !os.SameFile(before, current) || n != before.Size() || n != after.Size() || !after.ModTime().Equal(before.ModTime()) {
		return fmt.Errorf("file changed during capture: %s; retry after saving", src)
	}
	return os.Chtimes(dst, before.ModTime(), before.ModTime())
}
