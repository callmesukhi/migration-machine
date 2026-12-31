package main

import (
	"flag"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
)

// The report samples paths within a group. Never use those samples as a copy list.
// Re-evaluate the saved choices against the current tree in a fresh private stage.
func cmdSelected(args []string, out, errw io.Writer) int {
	flags := flag.NewFlagSet("stage-selected", flag.ContinueOnError)
	home := flags.String("home", "", "")
	state := flags.String("state", "", "")
	data := flags.String("data", "", "")
	install := flags.String("install", "", "")
	dest := flags.String("dest", "", "")
	err := parseFlags(flags, args)
	if err == nil {
		err = stageSelected(*home, *state, *data, *install, *dest, out)
	}
	if err != nil {
		fmt.Fprintf(errw, "ERROR: %v\n", err)
		return exitCode(err)
	}
	return 0
}

func stageSelected(home, state, data, install, dest string, out io.Writer) error {
	if !filepath.IsAbs(home) || state == "" || data == "" || install == "" || dest == "" {
		return refusef("expected home, state, data, install and staging folders")
	}
	choices, err := readChoices(filepath.Join(state, "scan/choices.txt"), home)
	if err != nil {
		return err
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
		switch root {
		case "Desktop", "Documents", "Downloads", "Music", "Movies", "Pictures":
		default:
			return refusef("selected capture supports local personal folders only; reset the move for ~/%s", c.Path)
		}
		if root == "Desktop" && desktop || root == "Documents" && documents || s.inDropbox(c.Path) {
			return refusef("~/%s is in a synced folder; not copying it", c.Path)
		}
		roots[root] = true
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
	var excluded []fs.FileInfo
	for _, dir := range []string{state, data, install, filepath.Dir(dest)} {
		info, err := os.Stat(dir)
		if err != nil {
			return err
		}
		excluded = append(excluded, info)
	}
	if err := os.Mkdir(dest, 0700); err != nil {
		return err
	}
	count := 0
	for root := range roots {
		err := filepath.WalkDir(s.abs(root), func(name string, entry fs.DirEntry, err error) error {
			if err != nil {
				return err
			}
			rel, err := filepath.Rel(home, name)
			if err != nil {
				return err
			}
			move := choiceAbove(rel, choices) == choiceMove
			delete(unseenSkips, rel)
			if !move && !parents[rel] {
				if entry.IsDir() {
					return filepath.SkipDir
				}
				return nil
			}
			if s.inDropbox(rel) {
				fmt.Fprintf(out, "Skipping synced folder: ~/%s\n", rel)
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
				fmt.Fprintf(out, "Skipping link or other disk: ~/%s\n", rel)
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
						return filepath.SkipDir
					}
				}
				if strings.HasSuffix(strings.ToLower(entry.Name()), ".app") {
					return refusef("app bundles are not supported in selected capture: ~/%s", rel)
				}
				delete(pending, rel)
				return nil
			}
			if !move || !info.Mode().IsRegular() || entry.Name() == ".DS_Store" {
				return nil
			}
			if err := copySelected(name, filepath.Join(dest, rel), info); err != nil {
				return err
			}
			count++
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
	if count == 0 {
		return refusef("no regular files selected; nothing was published")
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
