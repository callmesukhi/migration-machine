package main

import (
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
)

// App is one app found in /Applications or ~/Applications. The bundle id and
// version let the new Mac tell whether it already has the app (and never replace it).
type App struct {
	Name    string `json:"name"`
	Path    string `json:"path"`
	ID      string `json:"id,omitempty"`
	Version string `json:"version,omitempty"`
	Source  string `json:"source"`
	Label   Label  `json:"label"`
	Why     string `json:"why"`
	Cask    string `json:"cask,omitempty"`
	Package string `json:"package,omitempty"`
	Choice  string `json:"choice,omitempty"` // yours, for an app in the home folder: it sets the label
}

var appSources = []struct{ key, name string }{
	{"homebrew", "from Homebrew"},
	{"app-store", "from the App Store"},
	{"iphone-app", "iPhone and iPad apps from the App Store"},
	{"setapp", "from Setapp"},
	{"adobe", "from Adobe Creative Cloud"},
	{"web-app", "web apps"},
	{"installer", "came with an installer"},
	{"by-hand", "installed by hand"},
	{"apple", "come with macOS"},
}

var webAppPrefixes = []string{"com.google.Chrome.app.", "com.microsoft.edgemac.app.", "com.brave.Browser.app.", "org.chromium.Chromium.app.", "com.vivaldi.Vivaldi.app."}

// appListDir lists a folder for the app inventory; tests watch it.
var appListDir = os.ReadDir

// findApps lists the apps in each folder, and one folder level below (Utilities,
// Setapp, an Adobe app's folder), and says where each came from. It does not look
// at anything inCloud reports, so a cloud folder is never opened, and tells failed
// about a folder it could not list (one that does not exist is no problem).
func findApps(o scanOptions, inCloud func(string) bool, failed func(string, error)) []App {
	if inCloud == nil {
		inCloud = func(string) bool { return false }
	}
	list := func(dir string) []os.DirEntry {
		ents, err := appListDir(dir)
		if err != nil && !errors.Is(err, fs.ErrNotExist) && failed != nil {
			failed(dir, err)
		}
		return ents
	}
	casks := caskApps(o.caskrooms)
	var apps []App
	seen := map[string]bool{}
	add := func(p, parent string) {
		if seen[p] || inCloud(p) {
			return
		}
		seen[p] = true
		apps = append(apps, describeApp(p, parent, casks))
	}
	for _, dir := range o.appDirs {
		if inCloud(dir) {
			continue
		}
		for _, e := range list(dir) {
			name := e.Name()
			p := filepath.Join(dir, name)
			if strings.HasSuffix(name, ".app") {
				add(p, dir)
				continue
			}
			if !e.IsDir() || strings.HasPrefix(name, ".") || inCloud(p) {
				continue
			}
			for _, s := range list(p) {
				if strings.HasSuffix(s.Name(), ".app") {
					add(filepath.Join(p, s.Name()), p)
				}
			}
		}
	}
	// Ask the installer database only about apps nothing else explains; it is slow,
	// so several at once.
	pkgOf := o.pkgOf
	if pkgOf != nil {
		var wg sync.WaitGroup
		sem := make(chan struct{}, 8)
		for i := range apps {
			if apps[i].Source != "by-hand" {
				continue
			}
			wg.Add(1)
			sem <- struct{}{}
			go func(a *App) {
				defer func() { <-sem; wg.Done() }()
				if id := pkgOf(a.Path); id != "" {
					a.Source, a.Package, a.Label = "installer", id, Move
					a.Why = "came with an installer (" + id + "): moved; if it does not start on the new Mac, run its installer again"
				}
			}(&apps[i])
		}
		wg.Wait()
	}
	sort.Slice(apps, func(i, j int) bool {
		if apps[i].Name != apps[j].Name {
			return strings.ToLower(apps[i].Name) < strings.ToLower(apps[j].Name)
		}
		return apps[i].Path < apps[j].Path
	})
	return apps
}

func describeApp(p, parent string, casks map[string]string) App {
	a := App{Name: strings.TrimSuffix(filepath.Base(p), ".app"), Path: p}
	info, err := readPlistFile(filepath.Join(p, "Contents", "Info.plist"))
	if err != nil {
		info, _ = readPlistFile(filepath.Join(p, "WrappedBundle", "Info.plist"))
	}
	a.ID = plistString(info, "CFBundleIdentifier")
	a.Version = plistString(info, "CFBundleShortVersionString")
	if a.Version == "" {
		a.Version = plistString(info, "CFBundleVersion")
	}
	exists := func(rel string) bool { _, err := os.Lstat(filepath.Join(p, rel)); return err == nil }
	set := func(source string, l Label, why string) { a.Source, a.Label, a.Why = source, l, why }
	switch {
	case exists("Contents/_MASReceipt"):
		set("app-store", Rebuild, "downloaded again from the App Store (sign in with the same Apple Account)")
	case exists("Wrapper/iTunesMetadata.plist") || exists("WrappedBundle"):
		set("iphone-app", Rebuild, "an iPhone or iPad app from the App Store: downloaded again")
	case casks[filepath.Base(p)] != "":
		a.Cask = casks[filepath.Base(p)]
		set("homebrew", Rebuild, "Homebrew installs it again (brew install --cask "+a.Cask+")")
	case strings.HasPrefix(a.ID, "com.apple.Safari.WebApp"):
		set("web-app", Move, "a web app you added from Safari: moved")
	case a.ID == "com.apple.Safari" || inSystem(p):
		set("apple", Leave, "comes with macOS")
	case filepath.Base(parent) == "Setapp":
		set("setapp", Rebuild, "install it again from Setapp")
	case strings.HasPrefix(a.ID, "com.adobe."):
		set("adobe", Rebuild, "install it again from Adobe Creative Cloud")
	case hasAnyPrefix(a.ID, webAppPrefixes):
		set("web-app", Rebuild, "a web app your browser made: it makes it again when you sign in to the browser")
	default:
		set("by-hand", Move, "installed by dragging it in: moved as it is")
	}
	return a
}

// systemRoots is where the apps that come with macOS live. In /Applications they are
// links into it (Safari, the Utilities); an Apple app installed separately, such as
// Xcode, is a folder of its own and is described like any other app.
var systemRoots = []string{"/System/"}

func inSystem(app string) bool {
	t, err := filepath.EvalSymlinks(app)
	return err == nil && hasAnyPrefix(t, systemRoots)
}

func hasAnyPrefix(s string, prefixes []string) bool {
	for _, p := range prefixes {
		if strings.HasPrefix(s, p) {
			return true
		}
	}
	return false
}

var caskRbApp = regexp.MustCompile(`(?m)^\s*app\s+["']([^"']+)["'](?:\s*,\s*target:\s*["']([^"']+)["'])?`)

// caskApps maps an installed app's file name (Visual Studio Code.app) to the
// Homebrew cask that installed it, from the metadata Homebrew keeps for each cask.
// Homebrew moves the app out of the Caskroom, so looking for .app files there finds
// almost none.
func caskApps(roots []string) map[string]string {
	out := map[string]string{}
	for _, root := range roots {
		tokens, err := os.ReadDir(root)
		if err != nil {
			continue
		}
		for _, t := range tokens {
			files, _ := filepath.Glob(filepath.Join(root, t.Name(), ".metadata", "*", "*", "Casks", "*"))
			for _, f := range files {
				for _, app := range caskFileApps(f) {
					out[app] = t.Name()
				}
			}
		}
	}
	return out
}

func caskFileApps(file string) []string {
	f, err := openRegular(file)
	if err != nil {
		return nil
	}
	defer f.Close()
	b, err := io.ReadAll(io.LimitReader(f, 4<<20))
	if err != nil {
		return nil
	}
	var apps []string
	name := func(src, target string) {
		if target != "" {
			src = target
		}
		if base := filepath.Base(src); strings.HasSuffix(base, ".app") {
			apps = append(apps, base)
		}
	}
	switch filepath.Ext(file) {
	case ".json":
		var c struct {
			Artifacts []map[string]json.RawMessage `json:"artifacts"`
		}
		if json.Unmarshal(b, &c) != nil {
			return nil
		}
		for _, a := range c.Artifacts {
			raw, ok := a["app"]
			if !ok {
				continue
			}
			var list []json.RawMessage
			if json.Unmarshal(raw, &list) != nil {
				continue
			}
			for i := 0; i < len(list); i++ {
				var src string
				if json.Unmarshal(list[i], &src) != nil {
					continue
				}
				target := ""
				if i+1 < len(list) {
					var opt struct {
						Target string `json:"target"`
					}
					if json.Unmarshal(list[i+1], &opt) == nil && opt.Target != "" {
						target = opt.Target
						i++
					}
				}
				name(src, target)
			}
		}
	case ".rb":
		for _, m := range caskRbApp.FindAllStringSubmatch(string(b), -1) {
			name(m[1], m[2])
		}
	}
	return apps
}
