package main

import (
	"os"
	"path"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
)

func TestRulesCatalog(t *testing.T) {
	validLabel := map[Label]bool{}
	for _, l := range labels {
		validLabel[l] = true
	}
	check := func(group string, r *rule) {
		where := group + " " + r.ID + " " + r.Path
		if r.ID == "" || r.Why == "" || !validLabel[r.Label] || kindNames[r.Kind] == "" {
			t.Errorf("%s: needs an id, a reason, a label and a known kind", where)
		}
		if strings.ContainsAny(r.Why, "\u2014\u2013") {
			t.Errorf("%s: no long dashes in what people read", where)
		}
		if r.When != "" && !strings.HasPrefix(r.When, "sibling:") && !strings.HasPrefix(r.When, "child:") {
			t.Errorf("%s: unknown condition %q", where, r.When)
		}
		if group == "own" {
			return
		}
		if strings.ContainsAny(r.Path, "{},") {
			t.Errorf("%s: braces were not expanded", where)
		}
		for _, seg := range r.segs {
			if seg == "" || seg == "." || seg == ".." {
				t.Errorf("%s: bad segment %q", where, seg)
			}
			if _, err := path.Match(seg, ""); err != nil {
				t.Errorf("%s: bad pattern %q: %v", where, seg, err)
			}
		}
	}
	for i := range unitRules {
		check("unit", &unitRules[i])
	}
	for i := range partRules {
		check("part", &partRules[i])
	}
	for _, r := range ownRules {
		check("own", r)
	}
	// An id names one rule, even when braces expand it into several patterns.
	for _, rs := range [][]rule{unitRules, partRules} {
		last := map[string]int{}
		for i, r := range rs {
			if j, ok := last[r.ID]; ok && j != i-1 {
				t.Errorf("id %s is used by two separate rules", r.ID)
			}
			last[r.ID] = i
		}
	}
	for _, k := range []string{kindFiles, kindCode, kindSettings, kindKeys, kindAgents, kindAppData, kindApple, kindBrowser, kindMail, kindDev, kindVM, kindCloud, kindCache, kindSystem, kindApps, kindOther} {
		if strings.ContainsAny(kindNames[k], "\u2014\u2013") {
			t.Errorf("kind %s", k)
		}
	}
}

func TestUnitRuleSamples(t *testing.T) {
	for rel, want := range map[string]string{
		".ssh": "keys", ".npmrc": "key-files", ".copilot-cli-access-token": "token-files", ".copilot": "agents",
		".claude.json": "agents", ".zshrc": "shell", ".zshrc.pre-oh-my-zsh": "shell-backups", ".zcompdump-host-5.9": "zsh-cache",
		".zsh_history": "shell-history", ".DS_Store": "ds-store", ".Trash": "trash", ".Desktop OneDrive (1)": "onedrive-leftover",
		".vscode-insiders": "editors-home", ".config/gh": "config-keys", ".config/nvim": "config", ".config/claude": "config-agents",
		"Desktop": "home-files", "Projects": "code", "Dropbox (Acme)": "dropbox-team", "OneDrive": "onedrive",
		"Library/Caches": "caches", "Library/Keychains": "keychains", "Library/Biome": "macos-data", "Library/com.apple.aiml.x": "macos-data",
		"Library/PhotoshopCrashes": "crash-reports", "Library/Spelling": "mac-custom", "Library/Shortcuts": "apple-app-library",
		"Library/DBeaverData": "library-other", "Library/Mobile Documents": "icloud-drive", "Library/CloudStorage/Box-Box": "cloud-storage",
		"Library/Application Support/Google": "browsers", "Library/Application Support/Code": "editors",
		"Library/Application Support/MobileSync": "iphone-backups", "Library/Application Support/Foo": "app-support",
		"Library/Containers/com.apple.mail": "apple-containers", "Library/Containers/com.docker.docker": "docker-disk",
		"Library/Containers/com.tinyspeck.slackmacgap":   "containers",
		"Library/Group Containers/group.com.apple.notes": "apple-groups", "Library/Group Containers/UBF8T346G9.Office": "group-containers",
		"Library/Group Containers/HUAQ24HBR6.dev.orbstack": "orbstack",
		".something": "dot-other", "notes.txt": "home-other",
	} {
		r := unitRule(rel)
		if r == nil || r.ID != want {
			got := "nothing"
			if r != nil {
				got = r.ID
			}
			t.Errorf("%s matched %s, want %s", rel, got, want)
		}
	}
}

func TestPartRuleSamples(t *testing.T) {
	ix := newPartIndex(partRules)
	have := map[string]bool{"code/app/package.json": true, "code/py/.venv/pyvenv.cfg": true}
	exists := func(rel string) bool { return have[rel] }
	for _, c := range []struct {
		rel  string
		file bool
		want string
	}{
		{"code/app/node_modules", false, "node-modules"},
		{"code/other/node_modules", false, ""},
		{"code/py/.venv", false, "python-venv"},
		{"code/x/__pycache__", false, "pycache"},
		{"Pictures/Photos Library.photoslibrary", false, "photos-library"},
		{"Library/Application Support/Slack/Cache", false, "app-caches"},
		{"Library/Application Support/Google/Chrome/Default/Service Worker/CacheStorage", false, "app-caches"},
		{"Library/Containers/com.x/Data/Library/Caches", false, "container-caches"},
		{"Library/Keychains/login.keychain-db.sb-1-2", true, "keychain-temp"},
		{"Library/Keychains/login.keychain-db.sb-1-2", false, ""},
		{".nvm/versions", false, "versions"},
		{".m2/repository", false, "tool-downloads"},
		{"miniconda3/pkgs", false, "tool-downloads"},
		{".vscode/extensions", false, "extensions"},
		{".ollama/models", false, "ai-models"},
	} {
		r := ix.find(c.rel, path.Base(c.rel), c.file, exists)
		got := ""
		if r != nil {
			got = r.ID
		}
		if got != c.want {
			t.Errorf("%s (file %v) matched %q, want %q", c.rel, c.file, got, c.want)
		}
	}
}

// The lookup by name must not change which rule wins: the first in the catalog does.
func TestPartIndexFirstRuleWins(t *testing.T) {
	rules := compileRules([]rule{
		{ID: "wild-first", Path: "**/*cache", Label: Leave, Kind: kindCache, Why: "w"},
		{ID: "named", Path: "**/mycache", Label: Rebuild, Kind: kindDev, Why: "n"},
		{ID: "named-first", Path: "**/other", Label: Rebuild, Kind: kindDev, Why: "n"},
		{ID: "wild-later", Path: "**/oth*", Label: Leave, Kind: kindCache, Why: "w"},
	})
	ix := newPartIndex(rules)
	no := func(string) bool { return false }
	if r := ix.find("a/mycache", "mycache", false, no); r == nil || r.ID != "wild-first" {
		t.Errorf("mycache: %+v", r)
	}
	if r := ix.find("a/other", "other", false, no); r == nil || r.ID != "named-first" {
		t.Errorf("other: %+v", r)
	}
}

func TestExpandBraces(t *testing.T) {
	for in, want := range map[string][]string{
		"a/b":           {"a/b"},
		"a/{b,c}/d":     {"a/b/d", "a/c/d"},
		"{a,b{c,d}}":    {"a", "bc", "bd"},
		"{x,y}/{1,2}":   {"x/1", "x/2", "y/1", "y/2"},
		"a{b":           {"a{b"},
		"Library/{A B}": {"Library/A B"},
	} {
		if got := expandBraces(in); !reflect.DeepEqual(got, want) {
			t.Errorf("expandBraces(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestMatchSegs(t *testing.T) {
	m := func(p, s string) bool { return matchSegs(strings.Split(p, "/"), strings.Split(s, "/")) }
	for _, c := range []struct {
		p, s string
		want bool
	}{
		{"**/x", "x", true}, {"**/x", "a/b/x", true}, {"**/x", "a/x/b", false},
		{"Library/*", "Library/a", true}, {"Library/*", "Library/a/b", false}, {"Library/*", "Library", false},
		{"a/**/b", "a/b", true}, {"a/**/b", "a/1/2/b", true}, {".*token*", ".gh-token", true},
	} {
		if got := m(c.p, c.s); got != c.want {
			t.Errorf("%s vs %s: %v", c.p, c.s, got)
		}
	}
}

func TestFindApps(t *testing.T) {
	apps, casks := t.TempDir(), t.TempDir()
	plist := func(rel, id string) {
		body := `<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>` + id +
			`</string><key>CFBundleShortVersionString</key><string>1.2</string></dict></plist>`
		writeAt(t, apps, rel, []byte(body))
	}
	plist("Store.app/Contents/Info.plist", "com.example.store")
	put(t, apps, "Store.app/Contents/_MASReceipt/receipt", 10)
	put(t, apps, "Phone.app/Wrapper/iTunesMetadata.plist", 10)
	plist("Brewed.app/Contents/Info.plist", "com.example.brewed")
	plist("Renamed.app/Contents/Info.plist", "com.example.renamed")
	plist("Ruby.app/Contents/Info.plist", "com.example.ruby")
	plist("Docs.app/Contents/Info.plist", "com.apple.Safari.WebApp.1234")
	sys := t.TempDir()
	writeAt(t, sys, "Notes.app/Contents/Info.plist", []byte(`<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.apple.Notes</string></dict></plist>`))
	link(t, filepath.Join(sys, "Notes.app"), apps, "Notes.app")
	root, err := filepath.EvalSymlinks(sys)
	if err != nil {
		t.Fatal(err)
	}
	old := systemRoots
	systemRoots = []string{root + "/"}
	t.Cleanup(func() { systemRoots = old })
	plist("Xcode.app/Contents/Info.plist", "com.apple.dt.Xcode")
	plist("Safari.app/Contents/Info.plist", "com.apple.Safari")
	plist("Setapp/Tool.app/Contents/Info.plist", "com.example.tool")
	plist("Adobe Photoshop 2025/Adobe Photoshop 2025.app/Contents/Info.plist", "com.adobe.Photoshop")
	plist("Gmail.app/Contents/Info.plist", "com.google.Chrome.app.abcdef")
	plist("Packaged.app/Contents/Info.plist", "com.vendor.packaged")
	put(t, apps, "Bare.app/Contents/MacOS/bare", 10)
	put(t, apps, "notes.txt", 10)
	put(t, apps, ".hidden/Secret.app/Contents/MacOS/x", 10)
	bin, err := os.ReadFile("testdata/plist/sample.bin")
	if err != nil {
		t.Fatal(err)
	}
	writeAt(t, apps, "Binary.app/Contents/Info.plist", bin)
	writeAt(t, casks, "brewed/.metadata/1.0/20240101.1/Casks/brewed.json",
		[]byte(`{"token":"brewed","artifacts":[{"app":["Brewed.app"]},{"app":["Source.app",{"target":"Renamed.app"}]},{"binary":["x"]}]}`))
	writeAt(t, casks, "ruby/.metadata/2.0/20230101.1/Casks/ruby.rb",
		[]byte("cask \"ruby\" do\n  version \"2.0\"\n  app \"Ruby #{version}.app\", target: \"Ruby.app\"\nend\n"))

	var mu sync.Mutex
	var asked []string
	found := findApps(scanOptions{appDirs: []string{apps, filepath.Join(apps, "missing")}, caskrooms: []string{casks},
		pkgOf: func(p string) string {
			mu.Lock()
			asked = append(asked, filepath.Base(p))
			mu.Unlock()
			if filepath.Base(p) == "Packaged.app" {
				return "com.vendor.pkg"
			}
			return ""
		}}, nil, nil)
	got := map[string]App{}
	for _, a := range found {
		got[a.Name] = a
	}
	for name, want := range map[string]string{
		"Store": "app-store", "Phone": "iphone-app", "Brewed": "homebrew", "Renamed": "homebrew", "Ruby": "homebrew",
		"Docs": "web-app", "Notes": "apple", "Tool": "setapp", "Adobe Photoshop 2025": "adobe", "Gmail": "web-app",
		"Packaged": "installer", "Bare": "by-hand", "Binary": "by-hand", "Xcode": "by-hand", "Safari": "apple",
	} {
		if got[name].Source != want {
			t.Errorf("%s: source %q, want %q", name, got[name].Source, want)
		}
	}
	if len(found) != 15 {
		t.Errorf("found %d apps, want 15 (hidden folders and loose files are not apps)", len(found))
	}
	if a := got["Brewed"]; a.Cask != "brewed" || a.Label != Rebuild || a.ID != "com.example.brewed" || a.Version != "1.2" {
		t.Errorf("Brewed: %+v", a)
	}
	if a := got["Binary"]; a.ID != "com.example.Sample" || a.Version != "2.4.1" {
		t.Errorf("binary Info.plist: %+v", a)
	}
	if a := got["Packaged"]; a.Package != "com.vendor.pkg" || a.Label != Move {
		t.Errorf("Packaged: %+v", a)
	}
	if got["Docs"].Label != Move || got["Gmail"].Label != Rebuild || got["Notes"].Label != Leave {
		t.Errorf("web app labels: %+v %+v", got["Docs"], got["Gmail"])
	}
	if a := got["Xcode"]; a.Label != Move || a.ID != "com.apple.dt.Xcode" {
		t.Errorf("an Apple app installed separately does not come with macOS: %+v", a)
	}
	for _, n := range asked {
		if n != "Packaged.app" && n != "Bare.app" && n != "Binary.app" && n != "Xcode.app" {
			t.Errorf("the installer database was asked about %s, which was already explained", n)
		}
	}
	for i := 1; i < len(found); i++ {
		if strings.ToLower(found[i-1].Name) > strings.ToLower(found[i].Name) {
			t.Errorf("apps not sorted: %s before %s", found[i-1].Name, found[i].Name)
		}
	}
}
