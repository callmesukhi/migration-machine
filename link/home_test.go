package main

import (
	"bytes"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestHomePlan(t *testing.T) {
	for _, name := range []string{"CAPTURE_DEV", "CAPTURE_APPS", "CAPTURE_BROWSER"} {
		t.Setenv(name, "1")
	}
	home, state, install := t.TempDir(), t.TempDir(), t.TempDir()
	data := filepath.Join(home, "Delivery")
	for _, p := range []string{
		"notes.txt", "Clients/new", "Clients/package.json", "Clients/node_modules/module/a",
		"code/loose", "code/project/.git/HEAD", "code/project/tracked", ".gitconfig",
		"Clients/node_modules/module/b", "Clients/private", "Clients/archive/keep", "Clients/archive/drop",
		"Clients/Guest.utm/disk", "Clients/Test.app/Contents/file", "Delivery/old", "Clients/Cloud/remote",
		".claude/commands/plan.md", ".claude/history.jsonl", ".codex/AGENTS.md",
		"Library/Keychains/login.keychain-db", "Library/Caches/cache", "Library/Mobile Documents/cloud",
		"Downloads/work.mobileconfig", "Downloads/export.p12", "Downloads/login.keychain-db",
		appSupport + "Studio/Templates/test", appSupport + "Google/Chrome/Profile 2/Bookmarks",
		appSupport + "Google/Chrome/Profile 2/Cookies",
		appSupport + "Google/Chrome/Profile 2/Custom Dictionary.txt",
		appSupport + "Firefox/Profiles/first.default/persdict.dat",
		appSupport + "Studio/Keymaps/user.json",
	} {
		put(t, home, p, 5)
	}
	writeAt(t, home, ".dropbox/info.json", []byte(fmt.Sprintf(`{"personal":{"path":%q}}`, filepath.Join(home, "Clients/Cloud"))))
	writeAt(t, state, "scan/choices.txt", []byte("skip\tClients/private\nskip\tClients/archive\nmove\tClients/archive/keep\nmove\tClients/node_modules/module/a\n"))
	var preview bytes.Buffer
	if err := stageHome(home, state, data, install, "", true, false, &preview); err != nil {
		t.Fatal(err)
	}
	dest := filepath.Join(t.TempDir(), "selected")
	if err := stageHome(home, state, data, install, dest, false, false, io.Discard); err != nil {
		t.Fatal(err)
	}
	var result bytes.Buffer
	if b, err := os.ReadFile(dest + ".repos"); err != nil || string(b) != "code/project\n" {
		t.Fatalf("missing Git handoff: %q (%v)", b, err)
	}
	if err := listSelected([]string{dest, "14"}, &result); err != nil {
		t.Fatalf("%v: %q", err, result.String())
	}
	for _, rel := range []string{"notes.txt", "Clients/new", "Clients/package.json", "Clients/archive/keep", "Clients/node_modules/module/a", ".claude/commands/plan.md", ".codex/AGENTS.md", appSupport + "Google/Chrome/Profile 2/Bookmarks", appSupport + "Studio/Templates/test"} {
		if !strings.Contains(result.String(), rel+"\x00") || !strings.Contains(preview.String(), shellTilde(rel)) {
			t.Errorf("missing %q from capture or preview", rel)
		}
	}
	for _, p := range []string{"Custom Dictionary.txt", "persdict.dat", "Keymaps/user.json"} {
		if !strings.Contains(result.String(), p+"\x00") {
			t.Errorf("not carried: %s", p)
		}
	}
	if !strings.Contains(result.String(), "code/loose\x00") || !strings.Contains(result.String(), ".gitconfig\x00") ||
		!strings.Contains(preview.String(), "14 file(s), 70 bytes") {
		t.Fatal(preview.String())
	}
	if _, err := os.Stat(filepath.Join(dest, "Delivery")); !os.IsNotExist(err) {
		t.Fatal("copied data folder")
	}
}

func TestHomeNeedsEncryption(t *testing.T) {
	if err := stageHome(t.TempDir(), t.TempDir(), t.TempDir(), t.TempDir(), filepath.Join(t.TempDir(), "files"), false, true, io.Discard); err == nil || exitCode(err) != 2 {
		t.Fatalf("expected refusal, got %v", err)
	}
}
