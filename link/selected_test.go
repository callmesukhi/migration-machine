package main

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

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
