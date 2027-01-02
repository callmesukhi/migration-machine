package main

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
)

// The complete map contains sampled parts, so use it to choose roots only.
// stageChoices evaluates the catalog again on every entry below those roots.
func stageHome(home, state, data, install, dest string, preview, noEncryption bool, out io.Writer) error {
	if !filepath.IsAbs(home) || state == "" || data == "" || install == "" || preview && dest != "" {
		return refusef("invalid home capture paths")
	}
	if !preview && (dest == "" || noEncryption) {
		return refusef("home capture requires an encrypted staging destination")
	}
	file := filepath.Join(state, "scan/choices.txt")
	info, statErr := os.Lstat(file)
	if statErr == nil && !info.Mode().IsRegular() {
		return refusef("cannot safely read scan choices")
	} else if statErr != nil && !os.IsNotExist(statErr) {
		return statErr
	}
	m, err := buildMap(scanOptions{
		home: home, choices: file, cloudDomain: defaultCloudDomain,
		own: map[string]string{"data": data, "install": install, "state": state},
	})
	if err != nil {
		return err
	}
	current, err := os.Lstat(file)
	if !(os.IsNotExist(statErr) && os.IsNotExist(err)) && (err != nil || statErr != nil || !os.SameFile(info, current)) {
		return refusef("scan choices changed during the home scan; retry")
	}
	choices := append([]Choice(nil), m.Choices...)
	index := choiceIndex{}
	for _, c := range choices {
		index[c.Path] = c
	}
	add := func(rel string) {
		if index.closest(rel).Choice == "" {
			c := Choice{Path: rel, Choice: choiceMove, automatic: true}
			index[rel] = c
			choices = append(choices, c)
		}
	}
	for _, c := range choices {
		if c.Missing || c.Ignored {
			return refusef("stale or protected scan choice: %s; reset it before home capture", shellTilde(c.Path))
		}
	}
	for _, it := range m.Items {
		switch {
		case it.Choice != "":
			if preview && it.Choice == choiceSkip {
				fmt.Fprintf(out, "  SKIP %s: saved choice (nested moves still apply)\n", shellTilde(it.Path))
			}
			continue
		case it.Suggested != Move || it.Link != "" || !it.Measured:
			if preview {
				fmt.Fprintf(out, "  SKIP %s: %s\n", shellTilde(it.Path), it.Why)
			}
		case localFolder(it.Path) && selectableUnder(it.Path, it.localDir, true):
			add(it.Path)
		case os.Getenv("CAPTURE_DEV") != "0" && (portableConfig(it.Path) || it.Rule == "code"):
			add(it.Path)
		case preview:
			fmt.Fprintf(out, "  REVIEW %s: not copied as a whole; check regular backup or app-specific choices\n", shellTilde(it.Path))
		}
	}
	if os.Getenv("CAPTURE_DEV") != "0" {
		for _, rel := range m.Developer {
			add(rel)
		}
	}
	if os.Getenv("CAPTURE_APPS") != "0" {
		for _, app := range m.AppData {
			for _, rel := range app.Folders {
				add(rel)
			}
		}
	}
	if os.Getenv("CAPTURE_BROWSER") != "0" {
		for _, b := range m.Bookmarks {
			add(b.Path)
		}
		for _, b := range m.BrowserSettings {
			add(b.Path)
		}
	}
	if m.ProblemsCopy > 0 {
		fmt.Fprintf(out, "REVIEW: scan could not check %d location(s). Run migrate scan for details.\n", m.ProblemsCopy)
		if !preview {
			if err := os.WriteFile(dest+".incomplete", []byte("incomplete\n"), 0600); err != nil {
				return err
			}
		}
	}
	if preview {
		fmt.Fprintln(out, "Home additions to the regular backup. Review SKIP and REVIEW lines before sending.")
	}
	return stagePlan(home, state, data, install, dest, choices, noEncryption, out)
}

func portableConfig(rel string) bool {
	switch rel {
	case ".zshrc", ".zprofile", ".zshenv", ".bashrc", ".bash_profile", ".profile", ".gitconfig",
		".gitignore_global", ".gitattributes", ".inputrc", ".tool-versions", ".aliases", ".functions",
		".gitmessage", ".editorconfig", ".nvmrc", ".ruby-version", ".python-version":
		return true
	}
	return false
}

func codeRoot(rel string) bool {
	root, _, _ := strings.Cut(rel, "/")
	r := unitRule(root)
	return r != nil && r.ID == "code"
}

type choiceIndex map[string]Choice

func (index choiceIndex) closest(rel string) Choice {
	for p := rel; p != "."; p = filepath.Dir(p) {
		if c, ok := index[p]; ok {
			return c
		}
	}
	return Choice{}
}
