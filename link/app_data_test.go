package main

import (
	"bytes"
	"fmt"
	"io"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestAppDataInventory(t *testing.T) {
	home, apps := t.TempDir(), t.TempDir()
	writeAt(t, apps, "Studio.app/Contents/Info.plist", []byte(`<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>org.example.studio</string></dict></plist>`))
	support := appSupport + "Studio"
	container := appContainers + "org.example.studio"
	presets := container + "/Data/Library/Application Support/Presets"
	put(t, home, support+"/Templates/Annual report", 5)
	put(t, home, support+"/Cache/temp", 3)
	put(t, home, presets+"/Dark", 7)
	put(t, home, appSupport+"Orphan/Themes/blue", 2)
	link(t, apps, home, support+"/Snippets")
	put(t, home, support+"/Brushes/remote", 4)
	writeAt(t, home, ".dropbox/info.json", []byte(fmt.Sprintf(`{"personal":{"path":%q}}`, filepath.Join(home, support, "Brushes"))))
	m := scanHome(t, home, func(o *scanOptions) { o.appDirs = []string{apps} })
	if len(m.AppData) != 3 {
		t.Fatalf("unexpected inventory: %+v", m.AppData)
	}
	orphan, named, exact := m.AppData[0], m.AppData[1], m.AppData[2]
	if orphan.App != "" || !slices.Equal(orphan.Folders, []string{appSupport + "Orphan/Themes"}) {
		t.Errorf("unmatched: %+v", orphan)
	}
	// The scanner counts the link itself, but not its target or the Dropbox file.
	if named.App != "Studio" || named.Match != "name" || named.Files != 3 || !slices.Equal(named.Folders, []string{support + "/Templates"}) {
		t.Errorf("name match: %+v", named)
	}
	if exact.App != "Studio" || exact.Match != "bundle-id" || !slices.Equal(exact.Folders, []string{presets}) {
		t.Errorf("container: %+v", exact)
	}
	if text, _ := report(m); !strings.Contains(text, "Studio (name match)") || !strings.Contains(text, "scan --move "+shellTilde(presets)) {
		t.Fatalf("missing app choices: %s", text)
	}
	state, data, install := t.TempDir(), t.TempDir(), t.TempDir()
	writeAt(t, state, "scan/choices.txt", []byte("move\t"+presets+"\nmove\t"+support+"/Templates\n"))
	dest := filepath.Join(t.TempDir(), "selected")
	if err := stageSelected(home, state, data, install, dest, io.Discard); err != nil {
		t.Fatal(err)
	}
	var list bytes.Buffer
	if err := listSelected([]string{dest, "2"}, &list); err != nil || list.String() != support+"/Templates/Annual report\x00"+presets+"/Dark\x00" {
		t.Fatalf("unexpected files: %q, %v", list.String(), err)
	}
}

func TestAppDataRefusals(t *testing.T) {
	for _, rel := range []string{
		appSupport + "Studio", appSupport + "Studio/Profile/Cookies",
		appSupport + "Studio/Templates/Cache/data", appSupport + "Studio/Themes/live.sqlite",
		appSupport + "Google/Templates/x", appSupport + "firefox/Templates/x",
		appSupport + "com.apple.TCC/Templates/x", appSupport + "CloudDocs/Themes/x",
		appContainers + "com.apple.mail/Data/Library/Application Support/Templates/x",
		appContainers + "org.example.studio/Data/Documents/Templates/x",
		"Library/Group Containers/group.example/Templates/x",
	} {
		if selectable(rel, true) || selectable(rel, false) {
			t.Errorf("unsafe selection accepted: %s", rel)
		}
	}
}
