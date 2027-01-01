package main

import (
	"bytes"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestCustomFolderPreview(t *testing.T) {
	home, state, install := t.TempDir(), t.TempDir(), t.TempDir()
	data := filepath.Join(home, "Clients", "backup")
	put(t, home, "Clients/active work/file", 12)
	put(t, home, "Clients/archive/omit", 8)
	put(t, home, "Clients/archive/keep", 3)
	put(t, home, "Clients/backup/internal", 2)
	put(t, home, "Clients/Cloud/remote", 10)
	put(t, home, "loose.txt", 1)
	link(t, install, home, "Clients/link")
	writeAt(t, home, ".dropbox/info.json", []byte(fmt.Sprintf(`{"personal":{"path":%q}}`, filepath.Join(home, "Clients/Cloud"))))
	m := scanHome(t, home, nil)
	if !slices.Equal(m.LocalFolders, []string{"Clients"}) {
		t.Fatalf("local choices: %v", m.LocalFolders)
	}
	writeAt(t, state, "scan/choices.txt", []byte("move\tClients\nskip\tClients/archive\nmove\tClients/archive/keep\n"))
	var out, errs bytes.Buffer
	args := []string{"stage-selected", "--preview", "--home", home, "--state", state, "--install", install, "--data", data}
	if rc := run(args, nil, &out, &errs); rc != 0 {
		t.Fatalf("preview: %d %s", rc, errs.String())
	}
	for _, want := range []string{"Clients/active work/file", "Clients/archive/keep", "2 file(s), 15 bytes"} {
		if !strings.Contains(out.String(), want) {
			t.Fatalf("missing %q: %s", want, out.String())
		}
	}
	for _, excluded := range []string{"archive/omit", "Cloud/remote", "backup/internal"} {
		if strings.Contains(out.String(), excluded) {
			t.Fatalf("unexpected %q: %s", excluded, out.String())
		}
	}
	dest := filepath.Join(t.TempDir(), "selected")
	if err := stageSelected(home, state, data, install, dest, io.Discard); err != nil {
		t.Fatal(err)
	}
	out.Reset()
	if err := listSelected([]string{dest, "2"}, &out); err != nil || out.String() != "Clients/active work/file\x00Clients/archive/keep\x00" {
		t.Fatalf("restore disagrees: %q %v", out.String(), err)
	}
	t.Setenv("HOME", home)
	if err := listSelected([]string{dest, "2", filepath.Join(home, "Clients/archive")}, io.Discard); err == nil {
		t.Fatal("accepted a destination inside the receiving data folder")
	}
	writeAt(t, home, ".dropbox/info.json", []byte(fmt.Sprintf(`{"personal":{"path":%q}}`, filepath.Join(home, "Clients"))))
	if err := listSelected([]string{dest, "2", data}, io.Discard); err == nil {
		t.Fatal("accepted a local folder that syncs on the receiving Mac")
	}
}

func TestCustomFolderBoundaries(t *testing.T) {
	for _, root := range []string{"Library", "library", ".hidden", "Applications", "APPLICATIONS", "Dropbox", "OneDrive - Personal", "migration-data", "Demo.app", "Work.vmwarevm", "code"} {
		if selectable(root+"/file", false) {
			t.Errorf("unexpected custom root %q", root)
		}
	}
}

func TestSelectedDeveloperFiles(t *testing.T) {
	home, state := t.TempDir(), t.TempDir()
	paths := []string{".config/nvim/init.lua", ".tmux.conf", ".config/opencode/skills/Review/SKILL.md", ".copilot/skills/test/SKILL.md"}
	for _, rel := range paths {
		put(t, home, rel, 8)
	}
	put(t, home, ".copilot/skills/test/drafts/note", 2)
	put(t, home, ".copilot/sessions/chat", 1)
	put(t, home, ".config/opencode/history", 1)
	link(t, filepath.Join(home, ".copilot/sessions"), home, ".copilot/skills/test/linked")
	m := scanHome(t, home, nil)
	want := []string{".config/nvim", ".config/opencode/skills", ".config/opencode/skills/Review", ".copilot/skills", ".copilot/skills/test", ".tmux.conf"}
	if !slices.Equal(m.Developer, want) {
		t.Fatalf("developer selections: %v", m.Developer)
	}
	writeAt(t, state, "scan/choices.txt", []byte("move\t.config/nvim\nmove\t.tmux.conf\nmove\t.config/opencode/skills/Review\nmove\t.copilot/skills\nskip\t.copilot/skills/test/drafts\n"))
	dest := filepath.Join(t.TempDir(), "selected")
	if err := stageSelected(home, state, t.TempDir(), t.TempDir(), dest, io.Discard); err != nil {
		t.Fatal(err)
	}
	var list bytes.Buffer
	if err := listSelected([]string{dest, "4"}, &list); err != nil {
		t.Fatal(err)
	}
	slices.Sort(paths)
	if list.String() != strings.Join(paths, "\x00")+"\x00" {
		t.Fatalf("restore list: %q", list.String())
	}
	if err := listSelected([]string{dest, "5"}, io.Discard); err == nil {
		t.Fatal("wrong count accepted")
	}
	put(t, dest, ".copilot/sessions/chat", 1)
	if err := listSelected([]string{dest, "5"}, io.Discard); err == nil {
		t.Fatal("unrelated agent state allowed through restore")
	}
}

func TestSelectedDeveloperBoundaries(t *testing.T) {
	home, state := t.TempDir(), t.TempDir()
	for _, rel := range []string{".config", ".codex", ".codex/skills-old", ".claude/history", ".config/gh", ".vimrc"} {
		put(t, home, rel+"/unrelated", 1)
		writeAt(t, state, "scan/choices.txt", []byte("move\t"+rel+"\n"))
		if err := stageSelected(home, state, t.TempDir(), t.TempDir(), filepath.Join(t.TempDir(), "selected"), io.Discard); err == nil {
			t.Errorf("accepted %s", rel)
		}
	}
}

func TestSelectedEditorFiles(t *testing.T) {
	home, state := t.TempDir(), t.TempDir()
	base := "Library/Application Support/Cursor/User/"
	snippets := "Library/Developer/Xcode/UserData/CodeSnippets"
	put(t, home, base+"settings.json", 3)
	put(t, home, base+"globalStorage/state.vscdb", 4)
	put(t, home, snippets+"/example.codesnippet", 1)
	m := scanHome(t, home, nil)
	if !slices.Equal(m.Developer, []string{base + "settings.json", snippets}) {
		t.Fatalf("editor selections: %v", m.Developer)
	}
	writeAt(t, state, "scan/choices.txt", []byte("move\t"+base+"settings.json\nmove\t"+snippets+"\n"))
	dest := filepath.Join(t.TempDir(), "selected")
	if err := stageSelected(home, state, t.TempDir(), t.TempDir(), dest, io.Discard); err != nil {
		t.Fatal(err)
	}
	if err := listSelected([]string{dest, "2"}, io.Discard); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(dest, base, "globalStorage")); !os.IsNotExist(err) {
		t.Fatal("copied unrelated editor data")
	}
}

func TestSelectedFiles(t *testing.T) {
	home, state := t.TempDir(), t.TempDir()
	data := filepath.Join(home, "Documents/output")
	put(t, data, "old", 4)
	put(t, home, "Documents/skip/no", 1)
	put(t, home, "Documents/skip/yes", 2)
	put(t, home, "Documents/Dropbox/cloud", 3)
	put(t, home, "Downloads/unselected", 5)
	link(t, data, home, "Documents/alias")
	writeAt(t, home, ".dropbox/info.json", []byte(fmt.Sprintf(`{"personal":{"path":%q}}`, filepath.Join(home, "Documents/Dropbox"))))
	writeAt(t, state, "scan/choices.txt", []byte("move\tDocuments\nskip\tDocuments/skip\nmove\tDocuments/skip/yes\n"))
	for i := 0; i < 25; i++ {
		put(t, home, fmt.Sprintf("Documents/%d", i), 1)
	}
	dest := filepath.Join(t.TempDir(), "selected")
	if err := stageSelected(home, state, data, t.TempDir(), dest, io.Discard); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"Documents/alias", "Documents/skip/no", "Documents/output", "Documents/Dropbox", "Downloads"} {
		if _, err := os.Lstat(filepath.Join(dest, name)); !os.IsNotExist(err) {
			t.Errorf("unexpected path %s: %v", name, err)
		}
	}
	files, err := os.ReadDir(filepath.Join(dest, "Documents"))
	if err != nil || len(files) != 26 {
		t.Fatalf("expected all 25 files plus skip, got %d: %v", len(files), err)
	}
	if b, err := os.ReadFile(filepath.Join(dest, "Documents/skip/yes")); err != nil || string(b) != "xx" {
		t.Fatalf("nested selection: %q, %v", b, err)
	}
}

func TestSelectedRefusals(t *testing.T) {
	home, state := t.TempDir(), t.TempDir()
	put(t, home, "Documents/note", 1)
	for _, body := range []string{"", "skip\tDocuments", "move\tLibrary", "move\tDocuments/missing", "move\tDocuments\nskip\tDocuments/NOTE", "move\tDocuments/../Library", "move\tDocuments\n#" + strings.Repeat("x\n#", 1500000)} {
		writeAt(t, state, "scan/choices.txt", []byte(body))
		if err := stageSelected(home, state, t.TempDir(), t.TempDir(), filepath.Join(t.TempDir(), "selected"), io.Discard); err == nil {
			t.Error("unsafe or empty selection accepted")
		}
	}
}

func TestCombinedChoices(t *testing.T) {
	home, state, data, install := t.TempDir(), t.TempDir(), t.TempDir(), t.TempDir()
	put(t, home, "Documents/private/one", 4)
	put(t, home, "Documents/private/two", 5)
	choices := "skip\tDocuments/private\nmove\tDocuments/private/one\nskip\t.zshrc\n"
	writeAt(t, state, "scan/choices.txt", []byte(choices))
	dest := filepath.Join(t.TempDir(), "selected")
	if err := stageCombined(home, state, data, install, dest, false, io.Discard); err != nil {
		t.Fatal(err)
	}
	excluded, err := os.ReadFile(dest + ".exclude")
	if err != nil || string(excluded) != "Documents/private\nDocuments/private/one\n.zshrc\n" {
		t.Fatalf("fixed-list exclusions: %q, %v", excluded, err)
	}
	var list bytes.Buffer
	if err := listSelected([]string{dest, "1"}, &list); err != nil || list.String() != "Documents/private/one\x00" {
		t.Fatalf("selected: %q, %v", list.String(), err)
	}
}

func TestCombinedGitHistory(t *testing.T) {
	home, state := t.TempDir(), t.TempDir()
	put(t, home, "Documents/project/.git/objects/history", 4)
	put(t, home, "Documents/project/private", 1)
	writeAt(t, state, "scan/choices.txt", []byte("move\tDocuments\nskip\tDocuments/project/private\n"))
	dest := filepath.Join(t.TempDir(), "selected")
	if err := stageCombined(home, state, t.TempDir(), t.TempDir(), dest, false, io.Discard); err == nil || !strings.Contains(err.Error(), "git history") {
		t.Fatalf("expected refusal, got %v", err)
	}
}
