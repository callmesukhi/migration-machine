package main

import (
	"bufio"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
)

// Keep the identity list in the checksummed Brewfile itself: receive --install
// can start before any other manifest file has arrived.
const appComment = "# migration-machine-apps-v1 "

type brewApp struct {
	Name    string `json:"name"`
	ID      string `json:"id,omitempty"`
	Version string `json:"version,omitempty"`
}

var brewEntry = regexp.MustCompile(`^\s*(cask|mas)\s+["']([^"']+)["']\s*(?:,|#|$)`)
var numericVersion = regexp.MustCompile(`^[0-9]+(?:\.[0-9]+)*$`)

func cmdBrewApps(args []string, out, notices io.Writer) error {
	flags := flag.NewFlagSet("brew-apps", flag.ContinueOnError)
	mode := flags.String("mode", "", "")
	file := flags.String("file", "", "")
	dirs := flags.String("apps", "", "")
	room := flags.String("caskroom", "", "")
	if err := parseFlags(flags, args); err != nil {
		return err
	}
	if *mode == "names" {
		names := caskApps(splitList(*room))
		for _, name := range slices.Sorted(maps.Keys(names)) {
			if _, err := fmt.Fprintln(out, name); err != nil {
				return err
			}
		}
		return nil
	}
	if *mode != "record" && *mode != "filter" {
		return refusef("expected record or filter")
	}
	f, err := openRegular(*file)
	if err != nil {
		return err
	}
	defer f.Close()
	home, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	real, err := filepath.EvalSymlinks(home)
	if err != nil {
		return err
	}
	o := scanOptions{home: home, appDirs: splitList(*dirs), caskrooms: splitList(*room)}
	s := &scanner{o: o, realHome: real}
	s.dropbox = s.dropboxFolders()
	cloud := []*Item{{Path: "Library/CloudStorage", Suggested: Cloud}, {Path: "Library/Mobile Documents", Suggested: Cloud}}
	desktop, documents := s.icloudFolders()
	if desktop {
		cloud = append(cloud, &Item{Path: "Desktop", Suggested: Cloud})
	}
	if documents {
		cloud = append(cloud, &Item{Path: "Documents", Suggested: Cloud})
	}
	var listErr error
	apps := findApps(o, func(p string) bool { return s.inCloud(p, cloud) }, func(_ string, e error) { listErr = e })
	if listErr != nil {
		return fmt.Errorf("cannot check installed apps: %w", listErr)
	}
	return brewApps(f, out, notices, apps, *mode == "record")
}

func brewApps(in io.Reader, out, notices io.Writer, apps []App, record bool) error {
	index := map[string][]brewApp{}
	byID, byName := map[string]App{}, map[string]App{}
	for _, a := range apps {
		if a.ID != "" {
			byID[strings.ToLower(a.ID)] = a
		}
		byName[strings.ToLower(a.Name)] = a
		entry := brewApp{a.Name, a.ID, a.Version}
		if a.Cask != "" {
			key := "cask:" + a.Cask
			index[key] = append(index[key], entry)
		}
		if a.Source == "app-store" || a.Source == "iphone-app" {
			key := "mas:" + strings.ToLower(a.Name)
			index[key] = append(index[key], entry)
		}
	}
	sc := bufio.NewScanner(in)
	sc.Buffer(make([]byte, 65536), 4<<20)
	var pending []brewApp
	for sc.Scan() {
		line := sc.Text()
		if !record && strings.HasPrefix(line, appComment) {
			if len(pending) != 0 || json.Unmarshal([]byte(strings.TrimPrefix(line, appComment)), &pending) != nil || len(pending) == 0 {
				return refusef("invalid app identities in Brewfile")
			}
			continue
		}
		match := brewEntry.FindStringSubmatch(line)
		if record && match != nil {
			key := "cask:" + filepath.Base(match[2])
			if match[1] == "mas" {
				key = "mas:" + strings.ToLower(match[2])
			}
			if entries := index[key]; len(entries) > 0 {
				b, err := json.Marshal(entries)
				if err != nil {
					return err
				}
				if _, err := fmt.Fprintf(out, "%s%s\n", appComment, b); err != nil {
					return err
				}
			}
		}
		if len(pending) > 0 {
			if match == nil {
				return refusef("missing app entry after Brewfile identity")
			}
			kept := 0
			for _, old := range pending {
				if old.Name == "" {
					return refusef("missing app name for %q", match[2])
				}
				local, ok := byID[strings.ToLower(old.ID)]
				if !ok {
					local, ok = byName[strings.ToLower(old.Name)]
					if ok && old.ID != "" && !strings.EqualFold(local.ID, old.ID) {
						return refusef("%q is already present with a different or unknown app ID; check it before installing %q", local.Name, match[2])
					}
				}
				if ok {
					kept++
					fmt.Fprintf(notices, "KEEP %q: already installed; skipping %q%s\n", local.Name, match[2], versionNote(old.Version, local.Version))
				}
			}
			if kept > 0 && kept < len(pending) {
				return refusef("only some apps from %q are installed; review this package before installing it", match[2])
			}
			pending = nil
			if kept > 0 {
				continue
			}
		}
		if _, err := fmt.Fprintln(out, line); err != nil {
			return err
		}
	}
	if err := sc.Err(); err != nil {
		return err
	}
	if len(pending) != 0 {
		return refusef("incomplete app identity in Brewfile")
	}
	return nil
}

func versionNote(old, local string) string {
	if old == "" || local == "" || old == local {
		return ""
	}
	note := fmt.Sprintf(" (this Mac %q, old Mac %q)", local, old)
	if !numericVersion.MatchString(old) || !numericVersion.MatchString(local) {
		return note
	}
	a, b := strings.Split(old, "."), strings.Split(local, ".")
	for i := 0; i < max(len(a), len(b)); i++ {
		x, y := "", ""
		if i < len(a) {
			x = strings.TrimLeft(a[i], "0")
		}
		if i < len(b) {
			y = strings.TrimLeft(b[i], "0")
		}
		if x != y {
			if len(x) > len(y) || len(x) == len(y) && x > y {
				return note + "; the old Mac has a newer version"
			}
			break
		}
	}
	return note
}
