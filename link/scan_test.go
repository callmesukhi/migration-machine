package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

// put writes a file of n bytes at rel inside home, making its folders.
func put(t *testing.T, home, rel string, n int) {
	t.Helper()
	p := filepath.Join(home, filepath.FromSlash(rel))
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, bytes.Repeat([]byte("x"), n), 0o644); err != nil {
		t.Fatal(err)
	}
}

// writeAt writes body to rel inside root, making its folders.
func writeAt(t *testing.T, root, rel string, body []byte) {
	t.Helper()
	put(t, root, rel, 0)
	if err := os.WriteFile(filepath.Join(root, filepath.FromSlash(rel)), body, 0o644); err != nil {
		t.Fatal(err)
	}
}

func mkdirs(t *testing.T, home string, rels ...string) {
	t.Helper()
	for _, rel := range rels {
		if err := os.MkdirAll(filepath.Join(home, filepath.FromSlash(rel)), 0o755); err != nil {
			t.Fatal(err)
		}
	}
}

func link(t *testing.T, target, home, rel string) {
	t.Helper()
	p := filepath.Join(home, filepath.FromSlash(rel))
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, p); err != nil {
		t.Fatal(err)
	}
}

// liveCloud is a cloudDomain hook: the named CloudStorage folders are synced.
func liveCloud(names ...string) func(string) string {
	return func(abs string) string {
		for _, n := range names {
			if filepath.Base(abs) == n {
				return "domain-" + n
			}
		}
		return ""
	}
}

func scanHome(t *testing.T, home string, mod func(*scanOptions)) *Map {
	t.Helper()
	o := scanOptions{home: home, jobs: 3, sysInfo: func(string) MacInfo { return MacInfo{Model: "Test1,1", User: "tester"} }}
	if mod != nil {
		mod(&o)
	}
	m, err := buildMap(o)
	if err != nil {
		t.Fatal(err)
	}
	return m
}

func itemAt(t *testing.T, m *Map, rel string) *Item {
	t.Helper()
	for _, it := range m.Items {
		if it.Path == rel {
			return it
		}
	}
	t.Fatalf("no item %q in the map", rel)
	return nil
}

func partAt(it *Item, rel string) *Part {
	for _, p := range it.Parts {
		for _, q := range p.Paths {
			if q == rel {
				return p
			}
		}
	}
	return nil
}

func report(m *Map) (string, int) {
	var b bytes.Buffer
	code := printReport(&b, m, reportOptions{top: 8, command: "migrate scan"})
	return b.String(), code
}

// The map's sizes must add up to what an independent walk finds: every file once
// (hard links once), links not followed, cloud folders not opened.
func TestScanAccounting(t *testing.T) {
	home := t.TempDir()
	outside := t.TempDir()
	put(t, outside, "big", 300000)
	put(t, home, "Documents/a.txt", 5000)
	put(t, home, "Documents/deep/b.bin", 70000)
	put(t, home, "code/app/package.json", 10)
	put(t, home, "code/app/node_modules/lib/index.js", 40000)
	put(t, home, "code/app/src/main.js", 900)
	put(t, home, ".ssh/id_ed25519", 400)
	put(t, home, "Library/Caches/com.x/blob", 12000)
	put(t, home, "Library/Application Support/Foo/data.db", 8000)
	put(t, home, "Library/CloudStorage/OneDrive-Personal/remote.docx", 50000)
	if err := os.Link(filepath.Join(home, "Documents/a.txt"), filepath.Join(home, "Documents/a-again.txt")); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(filepath.Join(home, "Documents/deep/b.bin"), filepath.Join(home, "code/app/src/b-link.bin")); err != nil {
		t.Fatal(err)
	}
	link(t, filepath.Join(outside, "big"), home, "Documents/big-link")
	link(t, outside, home, "outside-dir")

	m := scanHome(t, home, func(o *scanOptions) { o.cloudDomain = liveCloud("OneDrive-Personal") })

	var want, files int64
	seen := map[[2]uint64]bool{}
	cloud := filepath.Join(home, "Library", "CloudStorage", "OneDrive-Personal")
	err := filepath.WalkDir(home, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if p == cloud {
			return filepath.SkipDir
		}
		if d.IsDir() {
			return nil
		}
		fi, err := os.Lstat(p)
		if err != nil {
			return err
		}
		st := statOf(fi)
		if st.nlink > 1 {
			id := [2]uint64{st.dev, st.ino}
			if seen[id] {
				return nil
			}
			seen[id] = true
		}
		want += st.blocks
		files++
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if m.Totals.Bytes != want || m.Totals.Files != files {
		t.Fatalf("map says %d bytes in %d files, the walk found %d in %d", m.Totals.Bytes, m.Totals.Files, want, files)
	}
	var sumItems, sumLabels int64
	for _, it := range m.Items {
		sumItems += it.Bytes
		var parts int64
		for _, p := range it.Parts {
			parts += p.Bytes
		}
		if parts > it.Bytes {
			t.Errorf("%s: parts weigh %d, more than the item's %d", it.Path, parts, it.Bytes)
		}
	}
	for _, tl := range m.Totals.Labels {
		sumLabels += tl.Bytes
	}
	if sumItems != want || sumLabels != want {
		t.Fatalf("items add up to %d and labels to %d, want %d", sumItems, sumLabels, want)
	}
	if m.Totals.Bytes >= 300000 {
		t.Fatalf("a link was followed: %d bytes", m.Totals.Bytes)
	}
	if it := itemAt(t, m, "Library/CloudStorage/OneDrive-Personal"); it.Label != Cloud || it.Measured || it.Bytes != 0 {
		t.Fatalf("a synced cloud folder was opened or mislabeled: %+v", it)
	}
}

func TestScanLinks(t *testing.T) {
	home := t.TempDir()
	mkdirs(t, home, "Library/CloudStorage/OneDrive-Personal/Desktop", "Projects/real")
	link(t, filepath.Join(home, "Library/CloudStorage/OneDrive-Personal/Desktop"), home, "Desktop")
	link(t, "Projects/real", home, "work-link")
	link(t, "/tmp", home, "tmp-link")
	link(t, "/Volumes/Backup/stuff", home, "backup-link")

	m := scanHome(t, home, func(o *scanOptions) { o.cloudDomain = liveCloud("OneDrive-Personal") })
	for rel, want := range map[string]Label{"Desktop": Cloud, "work-link": Move, "tmp-link": Move, "backup-link": Ask} {
		it := itemAt(t, m, rel)
		if it.Label != want || it.Rule != "link" || it.Link == "" {
			t.Errorf("%s: label %s rule %s link %q, want %s", rel, it.Label, it.Rule, it.Link, want)
		}
	}
	if it := itemAt(t, m, "Desktop"); !strings.Contains(it.Why, "cloud-managed folder") || it.Kind != kindCloud {
		t.Errorf("Desktop: %+v", it)
	}
	if it := itemAt(t, m, "tmp-link"); !strings.Contains(it.Why, "only the link is moved") {
		t.Errorf("tmp-link: %s", it.Why)
	}
}

func TestScanCloudStorage(t *testing.T) {
	home := t.TempDir()
	put(t, home, "Library/CloudStorage/GoogleDrive-me@x.com/file", 9000)
	put(t, home, "Library/CloudStorage/GoogleDrive-me@x.com (17-09-2022 7:45 AM)/only-here.doc", 9000)
	var asked []string
	m := scanHome(t, home, func(o *scanOptions) {
		live := liveCloud("GoogleDrive-me@x.com")
		o.cloudDomain = func(abs string) string { asked = append(asked, filepath.Base(abs)); return live(abs) }
	})
	if len(asked) != 2 {
		t.Fatalf("asked about %v, want both cloud folders", asked)
	}
	live := itemAt(t, m, "Library/CloudStorage/GoogleDrive-me@x.com")
	if live.Label != Cloud || live.Measured || live.Bytes != 0 {
		t.Errorf("live folder: %+v", live)
	}
	old := itemAt(t, m, "Library/CloudStorage/GoogleDrive-me@x.com (17-09-2022 7:45 AM)")
	if old.Label != Ask || !old.Measured || old.Bytes == 0 {
		t.Errorf("stale folder: %+v", old)
	}
	if !strings.Contains(old.Why, "Google Drive me@x.com (17-09-2022 7:45 AM) folder") {
		t.Errorf("stale folder why: %s", old.Why)
	}
}

func TestScanICloudAndDropbox(t *testing.T) {
	home := t.TempDir()
	put(t, home, "Desktop/a", 10)
	put(t, home, "Documents/b", 10)
	put(t, home, "Dropbox/c", 10)
	put(t, home, "Box/d", 10)
	finder := `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>FXICloudDriveDesktop</key><true/><key>FXICloudDriveDocuments</key><false/></dict></plist>`
	mkdirs(t, home, "Library/Preferences", ".dropbox")
	if err := os.WriteFile(filepath.Join(home, "Library/Preferences/com.apple.finder.plist"), []byte(finder), 0o644); err != nil {
		t.Fatal(err)
	}
	info := `{"personal": {"path": "` + filepath.Join(home, "Dropbox") + `", "host": 1}}`
	if err := os.WriteFile(filepath.Join(home, ".dropbox/info.json"), []byte(info), 0o644); err != nil {
		t.Fatal(err)
	}
	m := scanHome(t, home, nil)
	for rel, want := range map[string]Label{"Desktop": Cloud, "Documents": Move, "Dropbox": Cloud, "Box": Ask} {
		if it := itemAt(t, m, rel); it.Label != want {
			t.Errorf("%s: %s, want %s", rel, it.Label, want)
		}
	}
	if it := itemAt(t, m, "Desktop"); it.Measured || it.Bytes != 0 {
		t.Errorf("Desktop in iCloud was opened: %+v", it)
	}

	// A folder Dropbox syncs deeper in home is never opened either, even when the
	// folder around it is moved by choice.
	put(t, home, "Documents/Sync/big", 50000)
	info = `{"personal": {"path": "` + filepath.Join(home, "Dropbox") + `"}, "business": {"path": "` + filepath.Join(home, "Documents/Sync") + `"}}`
	if err := os.WriteFile(filepath.Join(home, ".dropbox/info.json"), []byte(info), 0o644); err != nil {
		t.Fatal(err)
	}
	choices := filepath.Join(t.TempDir(), "c.txt")
	if err := os.WriteFile(choices, []byte("move\tDocuments\nskip\tDocuments/Sync/big\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	m = scanHome(t, home, func(o *scanOptions) { o.choices = choices })
	docs := itemAt(t, m, "Documents")
	p := partAt(docs, "Documents/Sync")
	if p == nil || p.Label != Cloud || p.Rule != "dropbox-live" || p.Files != 0 {
		t.Fatalf("nested Dropbox folder: %+v", p)
	}
	if docs.Files != 1 || docs.Size != 10 {
		t.Errorf("the nested Dropbox folder was opened: %d files, %d bytes", docs.Files, docs.Size)
	}
	if out, _ := report(m); !strings.Contains(out, "~/Documents/Sync") {
		t.Errorf("nested Dropbox folder not in the report:\n%s", out)
	}
}

func TestScanParts(t *testing.T) {
	home := t.TempDir()
	put(t, home, "code/app/package.json", 10)
	put(t, home, "code/app/node_modules/x/i.js", 30000)
	put(t, home, "code/web/package.json", 10)
	put(t, home, "code/web/node_modules/y/i.js", 20000)
	put(t, home, "code/loose/node_modules/z/i.js", 5000)
	put(t, home, "code/py/.venv/pyvenv.cfg", 10)
	put(t, home, "code/py/.venv/lib/site.py", 7000)
	put(t, home, "code/py/venv/notes.txt", 10)
	put(t, home, "Library/Containers/com.x.app/Data/Library/Caches/c", 6000)
	put(t, home, "Library/Containers/com.x.app/Data/Documents/keep", 10)
	put(t, home, "Library/Keychains/login.keychain-db", 100)
	put(t, home, "Library/Keychains/login.keychain-db.sb-1234-abcd", 100)
	put(t, home, "Library/Keychains/0A1B2C3D-1111-2222-3333-444455556666/keychain-2.db", 100)
	put(t, home, "Pictures/Photos Library.photoslibrary/db", 4000)
	put(t, home, "Pictures/Old.photoslibrary/db", 2000)
	put(t, home, "Library/Caches/proj/package.json", 10)
	put(t, home, "Library/Caches/proj/node_modules/q", 10)

	m := scanHome(t, home, nil)
	code := itemAt(t, m, "code")
	nm := partAt(code, "code/app/node_modules")
	if nm == nil || nm.Rule != "node-modules" || nm.Label != Rebuild || nm.Count != 2 || partAt(code, "code/web/node_modules") != nm {
		t.Fatalf("node_modules parts: %+v", nm)
	}
	if partAt(code, "code/loose/node_modules") != nil || partAt(code, "code/py/venv") != nil {
		t.Errorf("a folder without its marker file became a part")
	}
	if p := partAt(code, "code/py/.venv"); p == nil || p.Rule != "python-venv" {
		t.Errorf("venv part: %+v", p)
	}
	if p := partAt(itemAt(t, m, "Library/Containers/com.x.app"), "Library/Containers/com.x.app/Data/Library/Caches"); p == nil || p.Label != Leave {
		t.Errorf("container cache part: %+v", p)
	}
	kc := itemAt(t, m, "Library/Keychains")
	if p := partAt(kc, "Library/Keychains/0A1B2C3D-1111-2222-3333-444455556666"); p == nil || p.Rule != "hardware-keychain" {
		t.Errorf("hardware keychain part: %+v", p)
	}
	if p := partAt(kc, "Library/Keychains/login.keychain-db.sb-1234-abcd"); p == nil || p.Rule != "keychain-temp" {
		t.Errorf("keychain temp part: %+v", p)
	}
	if partAt(kc, "Library/Keychains/login.keychain-db") != nil {
		t.Errorf("the login keychain became a part")
	}
	pics := itemAt(t, m, "Pictures")
	a, b := partAt(pics, "Pictures/Photos Library.photoslibrary"), partAt(pics, "Pictures/Old.photoslibrary")
	if a == nil || b == nil || a == b || a.Label != Ask || a.Count != 1 {
		t.Errorf("photo libraries should be asked about one by one: %+v %+v", a, b)
	}
	if len(itemAt(t, m, "Library/Caches").Parts) != 0 {
		t.Errorf("parts were made inside something left behind")
	}
	if rb := m.Totals.Labels[Rebuild]; rb.Bytes != nm.Bytes+partAt(code, "code/py/.venv").Bytes {
		t.Errorf("rebuild total %d", rb.Bytes)
	}
	out, exit := report(m)
	if exit != 3 || !strings.Contains(out, "--move ~/'Pictures/Photos Library.photoslibrary'") {
		t.Errorf("exit %d, report:\n%s", exit, out)
	}
	if !strings.Contains(out, "~/code/app/node_modules and 1 more like it") {
		t.Errorf("grouped parts not shown:\n%s", out)
	}
}

func TestScanChoices(t *testing.T) {
	home := t.TempDir()
	put(t, home, "Documents/drop/a", 100)
	put(t, home, "Documents/keep/b", 100)
	put(t, home, ".zsh_history", 100)
	put(t, home, "code/app/package.json", 10)
	put(t, home, "code/app/node_modules/x", 100)
	put(t, home, "Pictures/Photos Library.photoslibrary/db", 100)
	choices := filepath.Join(t.TempDir(), "choices.txt")
	body := "# comment\n\nskip\tDocuments\nmove\tDocuments/keep\nskip\t.zsh_history\nmove\t.zsh_history\n" +
		"move\tcode/app/node_modules\nskip\tPictures/Photos Library.photoslibrary\nskip\tgone\n"
	if err := os.WriteFile(choices, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	m := scanHome(t, home, func(o *scanOptions) { o.choices = choices })

	if len(m.Choices) != 6 {
		t.Fatalf("choices: %+v", m.Choices)
	}
	docs := itemAt(t, m, "Documents")
	if docs.Label != Leave || docs.Suggested != Move || docs.Choice != choiceSkip {
		t.Errorf("Documents: %+v", docs)
	}
	if p := partAt(docs, "Documents/keep"); p == nil || p.Label != Move || p.Rule != "choice" {
		t.Errorf("a move inside a skipped folder: %+v", p)
	}
	if it := itemAt(t, m, ".zsh_history"); it.Label != Move || it.Choice != choiceMove {
		t.Errorf("the last line for a path should win: %+v", it)
	}
	if p := partAt(itemAt(t, m, "code"), "code/app/node_modules"); p == nil || p.Label != Move || p.Rule != "choice" {
		t.Errorf("a choice should beat a rule: %+v", p)
	}
	if p := partAt(itemAt(t, m, "Pictures"), "Pictures/Photos Library.photoslibrary"); p == nil || p.Label != Leave {
		t.Errorf("skipped photo library: %+v", p)
	}
	var gone *Choice
	for i := range m.Choices {
		if m.Choices[i].Path == "gone" {
			gone = &m.Choices[i]
		}
	}
	if gone == nil || !gone.Missing {
		t.Errorf("a choice for a missing path: %+v", gone)
	}
	out, exit := report(m)
	if exit != 0 || !strings.Contains(out, "Everything is decided.") || !strings.Contains(out, "skip ~/gone (it no longer exists)") {
		t.Errorf("exit %d, report:\n%s", exit, out)
	}
}

// A choice covers everything inside its folder: the rules for parts do not apply
// there, so nothing inside a moved folder is left to decide or made again.
func TestScanChoiceCoversInside(t *testing.T) {
	home := t.TempDir()
	put(t, home, "code/app/package.json", 10)
	put(t, home, "code/app/node_modules/x", 100)
	put(t, home, "code/web/package.json", 10)
	put(t, home, "code/web/node_modules/y", 100)
	put(t, home, "Pictures/Old.photoslibrary/db", 100)
	put(t, home, "Archive/proj/package.json", 10)
	put(t, home, "Archive/proj/node_modules/z", 100)
	choices := filepath.Join(t.TempDir(), "c.txt")
	body := "move\tcode\nskip\tcode/web/node_modules\nmove\tPictures\nmove\tArchive/proj\n"
	if err := os.WriteFile(choices, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	m := scanHome(t, home, func(o *scanOptions) { o.choices = choices })
	code := itemAt(t, m, "code")
	if p := partAt(code, "code/app/node_modules"); p != nil {
		t.Errorf("a rule applied inside a moved folder: %+v", p)
	}
	if p := partAt(code, "code/web/node_modules"); p == nil || p.Rule != "choice" || p.Label != Leave {
		t.Errorf("a choice inside a moved folder: %+v", p)
	}
	if p := partAt(itemAt(t, m, "Pictures"), "Pictures/Old.photoslibrary"); p != nil {
		t.Errorf("a photo library inside a moved folder is still asked about: %+v", p)
	}
	if p := partAt(itemAt(t, m, "Archive"), "Archive/proj/node_modules"); p != nil {
		t.Errorf("a rule applied inside a moved part: %+v", p)
	}
	if out, exit := report(m); exit != 0 {
		t.Errorf("exit %d, report:\n%s", exit, out)
	}
}

func TestReadChoicesRefusesBadLines(t *testing.T) {
	dir := t.TempDir()
	for _, line := range []string{"copy\tx", "move\t/etc/passwd", "move\t../x", "move\ta/../b", "move x", "move\t", "skip\t.", "move\ta//b", "move\ta/"} {
		f := filepath.Join(dir, "c.txt")
		if err := os.WriteFile(f, []byte(line+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		_, err := readChoices(f, dir)
		if exitCode(err) != 2 {
			t.Errorf("%q was accepted (%v)", line, err)
		}
	}
	if c, err := readChoices(filepath.Join(dir, "missing.txt"), dir); err != nil || c != nil {
		t.Errorf("a missing choices file: %v %v", c, err)
	}
}

func TestScanUnreadable(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can read everything")
	}
	home := t.TempDir()
	put(t, home, "Documents/secret/a", 10)
	put(t, home, "Library/Caches/locked/b", 10)
	lock := func(rel string) {
		p := filepath.Join(home, rel)
		if err := os.Chmod(p, 0); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { os.Chmod(p, 0o755) })
	}
	lock("Documents/secret")
	lock("Library/Caches/locked")

	m := scanHome(t, home, nil)
	if m.ProblemsTotal != 2 || m.ProblemsCopy != 1 {
		t.Fatalf("problems %d (copied %d): %+v", m.ProblemsTotal, m.ProblemsCopy, m.Problems)
	}
	out, exit := report(m)
	if exit != 3 || !strings.Contains(out, "~/Documents/secret: your user cannot read it") || !strings.Contains(out, "1 more are inside things that are not copied") {
		t.Errorf("exit %d, report:\n%s", exit, out)
	}

	choices := filepath.Join(t.TempDir(), "c.txt")
	if err := os.WriteFile(choices, []byte("skip\tDocuments/secret\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	m = scanHome(t, home, func(o *scanOptions) { o.choices = choices })
	if _, exit := report(m); exit != 0 || m.ProblemsCopy != 0 {
		t.Errorf("skipping the unreadable folder should settle it: exit %d, %+v", exit, m.Problems)
	}
}

// A container that can be listed but not entered: its children are known by name
// only, and the ones that would be copied still count as problems.
func TestScanUnenterableContainer(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can read everything")
	}
	home := t.TempDir()
	put(t, home, "Library/Mail/V10/x", 10)
	put(t, home, "Library/Caches/c", 10)
	p := filepath.Join(home, "Library")
	if err := os.Chmod(p, 0o644); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(p, 0o755) })
	m := scanHome(t, home, nil)
	if it := itemAt(t, m, "Library/Mail"); it.Label == "" || it.Label != it.Suggested {
		t.Errorf("Library/Mail has no label: %+v", it)
	}
	if it := itemAt(t, m, "Library/Caches"); it.Label != Leave {
		t.Errorf("Library/Caches: %+v", it)
	}
	if out, exit := report(m); exit != 3 || m.ProblemsCopy != 1 || m.ProblemsTotal != 2 {
		t.Errorf("exit %d, %d of %d problems count, report:\n%s", exit, m.ProblemsCopy, m.ProblemsTotal, out)
	}
}

func TestScanUnreadableContainer(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can read everything")
	}
	home := t.TempDir()
	put(t, home, "Library/Containers/com.x/f", 10)
	p := filepath.Join(home, "Library/Containers")
	if err := os.Chmod(p, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(p, 0o755) })
	m := scanHome(t, home, nil)
	it := itemAt(t, m, "Library/Containers")
	if it.Rule != "unreadable" || it.Measured || it.Label != Move {
		t.Fatalf("unreadable container: %+v", it)
	}
	if _, exit := report(m); exit != 3 {
		t.Errorf("exit %d", exit)
	}

	choices := filepath.Join(t.TempDir(), "c.txt")
	if err := os.WriteFile(choices, []byte("skip\tLibrary/Containers\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	m = scanHome(t, home, func(o *scanOptions) { o.choices = choices })
	if _, exit := report(m); exit != 0 || m.ProblemsCopy != 0 || m.ProblemsTotal != 1 {
		t.Errorf("skipping the unreadable container should settle it: exit %d, %d of %d, %+v", exit, m.ProblemsCopy, m.ProblemsTotal, m.Problems)
	}
}

func TestScanOwnFolders(t *testing.T) {
	home := t.TempDir()
	put(t, home, "migration-data/payload/x", 1000)
	put(t, home, "Documents/state/receipts/r", 100)
	put(t, home, "Documents/notes", 100)
	m := scanHome(t, home, func(o *scanOptions) {
		o.own = map[string]string{"data": filepath.Join(home, "migration-data"), "state": filepath.Join(home, "Documents/state"), "install": "/elsewhere"}
	})
	if it := itemAt(t, m, "migration-data"); it.Rule != "own-data" || it.Label != Leave || it.Unknown {
		t.Errorf("data folder: %+v", it)
	}
	if p := partAt(itemAt(t, m, "Documents"), "Documents/state"); p == nil || p.Rule != "own-state" || p.Label != Leave {
		t.Errorf("state folder inside Documents: %+v", p)
	}

	// --data given relative to where migrate runs.
	t.Chdir(home)
	m = scanHome(t, home, func(o *scanOptions) { o.own = map[string]string{"data": "migration-data"} })
	if it := itemAt(t, m, "migration-data"); it.Rule != "own-data" {
		t.Errorf("relative data folder: %+v", it)
	}

	// Choices never change migration-machine's own folders, at the top or nested,
	// whether made for the folder, inside it or above it.
	choices := filepath.Join(t.TempDir(), "c.txt")
	body := "move\tmigration-data\nmove\tmigration-data/payload\nmove\tDocuments\nmove\tDocuments/state\nskip\tDocuments/state/receipts\n"
	if err := os.WriteFile(choices, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	m = scanHome(t, home, func(o *scanOptions) {
		o.choices = choices
		o.own = map[string]string{"data": filepath.Join(home, "migration-data"), "state": filepath.Join(home, "Documents/state")}
	})
	data := itemAt(t, m, "migration-data")
	if data.Rule != "own-data" || data.Label != Leave || data.Choice != "" || len(data.Parts) != 0 {
		t.Errorf("a choice changed the data folder: %+v", data)
	}
	docs := itemAt(t, m, "Documents")
	if docs.Label != Move || docs.Choice != choiceMove {
		t.Errorf("Documents: %+v", docs)
	}
	if p := partAt(docs, "Documents/state"); p == nil || p.Rule != "own-state" || p.Label != Leave {
		t.Errorf("a choice changed the nested state folder: %+v", p)
	}
	if p := partAt(docs, "Documents/state/receipts"); p != nil {
		t.Errorf("a choice inside the state folder made a part: %+v", p)
	}
	for _, c := range m.Choices {
		if want := c.Path != "Documents"; c.Ignored != want {
			t.Errorf("choice %s: ignored %v, want %v", c.Path, c.Ignored, want)
		}
	}
	if out, _ := report(m); !strings.Contains(out, "move ~/Documents/state (migration-machine's own folder: a choice does not change it)") {
		t.Errorf("ignored choice not explained:\n%s", out)
	}

	// No part rules inside the install folder, and a choice on a container above an
	// own folder passes it by.
	put(t, home, "mm/site/package.json", 10)
	put(t, home, "mm/site/node_modules/x", 10)
	put(t, home, "Library/Application Support/mm-state/r", 10)
	put(t, home, "Library/Application Support/Other/o", 10)
	if err := os.WriteFile(choices, []byte("move\tLibrary\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	m = scanHome(t, home, func(o *scanOptions) {
		o.choices = choices
		o.own = map[string]string{"install": filepath.Join(home, "mm"), "state": filepath.Join(home, "Library/Application Support/mm-state")}
	})
	if it := itemAt(t, m, "mm"); it.Rule != "own-install" || it.Label != Rebuild || len(it.Parts) != 0 {
		t.Errorf("install folder: %+v", it)
	}
	if it := itemAt(t, m, "Library/Application Support/mm-state"); it.Rule != "own-state" || it.Label != Leave || it.Choice != "" {
		t.Errorf("a choice above changed the state folder: %+v", it)
	}
	if it := itemAt(t, m, "Library/Application Support/Other"); it.Label != Move || it.Choice != choiceMove {
		t.Errorf("the choice did not reach its neighbour: %+v", it)
	}
	put(t, home, "src/migration-machine/migrate", 10)
	put(t, home, "src/migration-machine/.git/HEAD", 10)
	put(t, home, ".migration-machine/migrate", 10)
	for dir, want := range map[string]string{"src/migration-machine": "code", ".migration-machine": "own-install"} {
		m = scanHome(t, home, func(o *scanOptions) { o.own = map[string]string{"install": filepath.Join(home, dir)} })
		it := itemAt(t, m, strings.SplitN(dir, "/", 2)[0])
		if it.Rule != want {
			t.Errorf("install folder %s: rule %s, want %s", dir, it.Rule, want)
		}
	}
}

func TestScanReportExitCodes(t *testing.T) {
	home := t.TempDir()
	put(t, home, "Documents/a", 10)
	m := scanHome(t, home, nil)
	out, exit := report(m)
	if exit != 0 || !strings.Contains(out, "Everything is decided.") || !strings.Contains(out, "user tester") {
		t.Errorf("exit %d:\n%s", exit, out)
	}
	put(t, home, ".zsh_history", 10)
	out, exit = report(scanHome(t, home, nil))
	if exit != 3 || !strings.Contains(out, "Not supported by --move") || strings.Contains(out, "--move ~/.zsh_history") {
		t.Errorf("exit %d:\n%s", exit, out)
	}
	for _, dash := range []string{"\u2014", "\u2013"} {
		if strings.Contains(out, dash) {
			t.Errorf("the report contains a long dash")
		}
	}
}

func TestScanSkipsMissingAndRefusesFiles(t *testing.T) {
	if _, err := buildMap(scanOptions{home: filepath.Join(t.TempDir(), "nope")}); err == nil {
		t.Error("a missing home folder was scanned")
	}
	f := filepath.Join(t.TempDir(), "file")
	put(t, filepath.Dir(f), "file", 1)
	_, err := buildMap(scanOptions{home: f})
	if err == nil || exitCode(err) != 2 {
		t.Errorf("a file as home: %v", err)
	}
}

func TestCmdScan(t *testing.T) {
	home := t.TempDir()
	put(t, home, "Documents/a", 10)
	put(t, home, "migration-data/x", 10)
	out := filepath.Join(home, "scan.json")
	var so, se bytes.Buffer
	code := run([]string{"scan", "--home", home, "--out", out, "--apps", t.TempDir(), "--caskroom", "", "--command", "migrate --data X scan"}, nil, &so, &se)
	if code != 0 {
		t.Fatalf("exit %d\n%s\n%s", code, so.String(), se.String())
	}
	fi, err := os.Stat(out)
	if err != nil || fi.Mode().Perm() != 0o600 {
		t.Fatalf("map file: %v %v", fi, err)
	}
	var m Map
	b, _ := os.ReadFile(out)
	if err := json.Unmarshal(b, &m); err != nil || m.Schema != scanSchema || len(m.Items) == 0 {
		t.Fatalf("map file: %v %+v", err, m)
	}
	if it := itemAt(t, &m, "migration-data"); it.Rule != "own-data" {
		t.Errorf("default data folder: %+v", it)
	}
	if !strings.Contains(so.String(), "Scanning this Mac (read-only)") || !strings.Contains(so.String(), "saved in ~/scan.json") {
		t.Errorf("report:\n%s", so.String())
	}

	so.Reset()
	put(t, home, ".bash_history", 10)
	code = run([]string{"scan", "--home", home, "--json", "--apps", t.TempDir(), "--caskroom", ""}, nil, &so, &se)
	if code != 3 {
		t.Errorf("--json exit %d", code)
	}
	if err := json.Unmarshal(so.Bytes(), &m); err != nil {
		t.Errorf("--json output is not JSON: %v\n%s", err, so.String())
	}

	se.Reset()
	if code := run([]string{"scan", "--home", home, "--choices", writeTemp(t, "bad line\n")}, nil, &so, &se); code != 2 || !strings.Contains(se.String(), "ERROR:") {
		t.Errorf("bad choices: exit %d %s", code, se.String())
	}
}

func writeTemp(t *testing.T, body string) string {
	t.Helper()
	f := filepath.Join(t.TempDir(), "f")
	if err := os.WriteFile(f, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	return f
}

func TestScanHelpers(t *testing.T) {
	managed, server := parseEnrollment("Enrolled via DEP: Yes\nMDM enrollment: Yes (User Approved)\nMDM server: https://github.jamfcloud.com/mdm/ServerURL\n")
	if !managed || server != "github.jamfcloud.com" {
		t.Errorf("enrollment: %v %q", managed, server)
	}
	if managed, _ := parseEnrollment("Enrolled via DEP: No\nMDM enrollment: No\n"); managed {
		t.Error("an unmanaged Mac read as managed")
	}
	for in, want := range map[string]string{
		"OneDrive-Personal": "OneDrive (Personal)", "GoogleDrive-me@x.com": "Google Drive (me@x.com)",
		"GoogleDrive-me@x.com (17-09-2022 7:45 AM)": "Google Drive me@x.com (17-09-2022 7:45 AM)",
		"Dropbox": "Dropbox", "Acme-Work": "Acme (Work)", "Plain": "Plain",
	} {
		if got := providerName(in); got != want {
			t.Errorf("providerName(%q) = %q, want %q", in, got, want)
		}
	}
	for in, want := range map[string]string{".ssh": "~/.ssh", "Library/Application Support/X": "~/'Library/Application Support/X'", "it's": `~/'it'\''s'`, "a;rm -rf": "~/'a;rm -rf'"} {
		if got := shellTilde(in); got != want {
			t.Errorf("shellTilde(%q) = %q, want %q", in, got, want)
		}
	}
	for in, want := range map[int64]string{0: "0", 999: "999", 1000: "1,000", 1234567: "1,234,567"} {
		if got := groupDigits(in); got != want {
			t.Errorf("groupDigits(%d) = %q", in, got)
		}
	}
}

// Folders the part rules name are recognised as items too, with nothing inside them
// split off, and a choice still beats them.
func TestScanPartRulesOnItems(t *testing.T) {
	home := t.TempDir()
	put(t, home, ".venv/pyvenv.cfg", 10)
	put(t, home, ".venv/lib/__pycache__/x", 10)
	put(t, home, "Photos.photoslibrary/database/x", 10)
	put(t, home, "Guest.utm/disk", 10)
	put(t, home, "venv/no-config", 10)
	m := scanHome(t, home, nil)
	for rel, want := range map[string]struct {
		rule  string
		label Label
	}{".venv": {"python-venv", Rebuild}, "Photos.photoslibrary": {"photos-library", Ask}, "Guest.utm": {"vm-bundles", Ask}, "venv": {"home-other", Move}} {
		if it := itemAt(t, m, rel); it.Rule != want.rule || it.Label != want.label || len(it.Parts) != 0 {
			t.Errorf("%s: %+v, want %s %s", rel, it, want.rule, want.label)
		}
	}
	if _, exit := report(m); exit != 3 {
		t.Errorf("exit %d with two Ask items", exit)
	}
	choices := filepath.Join(t.TempDir(), "c.txt")
	if err := os.WriteFile(choices, []byte("skip\tPhotos.photoslibrary\nmove\tGuest.utm\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	m = scanHome(t, home, func(o *scanOptions) { o.choices = choices })
	if it := itemAt(t, m, "Photos.photoslibrary"); it.Label != Leave || it.Suggested != Ask {
		t.Errorf("choice on a Photos library: %+v", it)
	}
	if it := itemAt(t, m, "Guest.utm"); it.Label != Move {
		t.Errorf("choice on a VM: %+v", it)
	}
}

// The app inventory never opens a cloud folder, also when a link leads into one.
func TestScanAppsSkipCloud(t *testing.T) {
	home, extra := t.TempDir(), t.TempDir()
	plist := func(root, rel, id string) {
		writeAt(t, root, rel, []byte(`<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>`+id+`</string></dict></plist>`))
	}
	plist(home, "Applications/Remote.app/Contents/Info.plist", "com.example.remote")
	plist(home, "Library/Mobile Documents/com~apple~CloudDocs/Linked.app/Contents/Info.plist", "com.example.linked")
	plist(home, "Library/Mobile Documents/com~apple~CloudDocs/Kit/Inner.app/Contents/Info.plist", "com.example.inner")
	plist(extra, "Local.app/Contents/Info.plist", "com.example.local")
	link(t, filepath.Join(home, "Library/Mobile Documents/com~apple~CloudDocs/Linked.app"), extra, "Linked.app")
	link(t, filepath.Join(home, "Library/Mobile Documents/com~apple~CloudDocs"), extra, "Drive")
	plist(home, "Tools/Synced/Team.app/Contents/Info.plist", "com.example.team")
	plist(home, "Tools/Mine.app/Contents/Info.plist", "com.example.mine")
	writeAt(t, home, ".dropbox/info.json", []byte(`{"personal":{"path":"`+filepath.Join(home, "Applications")+
		`"},"business":{"path":"`+filepath.Join(home, "Tools/Synced")+`"}}`))
	var mu sync.Mutex
	var listed []string
	old := appListDir
	appListDir = func(dir string) ([]os.DirEntry, error) {
		mu.Lock()
		listed = append(listed, dir)
		mu.Unlock()
		return old(dir)
	}
	t.Cleanup(func() { appListDir = old })
	m := scanHome(t, home, func(o *scanOptions) {
		o.appDirs = []string{filepath.Join(home, "Applications"), extra, filepath.Join(extra, "Drive"), filepath.Join(home, "Tools")}
	})
	if it := itemAt(t, m, "Applications"); it.Label != Cloud {
		t.Fatalf("Applications in Dropbox: %+v", it)
	}
	var names []string
	for _, a := range m.Apps {
		names = append(names, a.Name)
	}
	if strings.Join(names, ",") != "Local,Mine" {
		t.Errorf("apps %v, want Local and Mine", names)
	}
	for _, d := range listed {
		if b := filepath.Base(d); b == "Applications" || b == "Drive" || b == "Synced" {
			t.Errorf("listed the cloud folder %s", d)
		}
	}
}

// A container Dropbox syncs stays one item: it is never listed.
func TestScanDropboxContainer(t *testing.T) {
	home := t.TempDir()
	put(t, home, ".config/secret-tool/x", 10)
	put(t, home, ".config/git/config", 10)
	writeAt(t, home, ".dropbox/info.json", []byte(`{"personal":{"path":"`+filepath.Join(home, ".config")+`"}}`))
	m := scanHome(t, home, nil)
	if it := itemAt(t, m, ".config"); it.Label != Cloud || it.Measured || it.Files != 0 {
		t.Errorf(".config in Dropbox: %+v", it)
	}
	for _, it := range m.Items {
		if strings.HasPrefix(it.Path, ".config/") {
			t.Errorf("listed %s inside a Dropbox folder", it.Path)
		}
	}
}

// An apps folder that cannot be listed is a problem that counts; one that does not
// exist is not. Inside the home folder, the walk reports it once.
func TestScanAppsUnreadable(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can read everything")
	}
	home, apps := t.TempDir(), t.TempDir()
	put(t, apps, "Locked/Tool.app/Contents/MacOS/tool", 10)
	put(t, apps, "Open.app/Contents/MacOS/open", 10)
	put(t, home, "Applications/Mine.app/Contents/MacOS/mine", 10)
	for _, p := range []string{filepath.Join(apps, "Locked"), filepath.Join(home, "Applications")} {
		if err := os.Chmod(p, 0o000); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { os.Chmod(p, 0o755) })
	}
	shut := t.TempDir()
	if err := os.Chmod(shut, 0o000); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(shut, 0o755) })
	m := scanHome(t, home, func(o *scanOptions) {
		o.appDirs = []string{apps, shut, filepath.Join(apps, "missing"), filepath.Join(home, "Applications")}
	})
	var paths []string
	for _, p := range m.Problems {
		paths = append(paths, p.Path)
	}
	want := []string{"Applications", filepath.Join(apps, "Locked"), shut}
	sort.Strings(want)
	sort.Strings(paths)
	if strings.Join(paths, "|") != strings.Join(want, "|") || m.ProblemsCopy != 3 {
		t.Errorf("problems %v (%d count), want %v", paths, m.ProblemsCopy, want)
	}
	out, exit := report(m)
	if exit != 3 || !strings.Contains(out, shut+": your user cannot read it") || strings.Contains(out, "~/"+shut) {
		t.Errorf("exit %d, report:\n%s", exit, out)
	}
	if len(m.Apps) != 1 || m.Apps[0].Name != "Open" {
		t.Errorf("apps: %+v", m.Apps)
	}
}

// A choice for an app in the home folder sets its label in the apps list too.
func TestScanAppsFollowChoices(t *testing.T) {
	home := t.TempDir()
	put(t, home, "Applications/MyTool.app/Contents/MacOS/tool", 10)
	put(t, home, "Applications/Other.app/Contents/MacOS/other", 10)
	put(t, home, "Applications/Plain.app/Contents/MacOS/plain", 10)
	choices := filepath.Join(t.TempDir(), "c.txt")
	body := "move\tApplications/Other.app\nskip\tApplications/MyTool.app\n"
	if err := os.WriteFile(choices, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	m := scanHome(t, home, func(o *scanOptions) {
		o.choices = choices
		o.appDirs = []string{filepath.Join(home, "Applications")}
	})
	got := map[string]App{}
	for _, a := range m.Apps {
		got[a.Name] = a
	}
	if a := got["MyTool"]; a.Choice != choiceSkip || a.Label != Leave {
		t.Errorf("MyTool: %+v", a)
	}
	if a := got["Other"]; a.Choice != choiceMove || a.Label != Move {
		t.Errorf("Other: %+v", a)
	}
	if a := got["Plain"]; a.Choice != "" || a.Source != "by-hand" {
		t.Errorf("Plain: %+v", a)
	}
	out, _ := report(m)
	for _, re := range []string{`1 installed by hand: moved as they are\n\s+Plain\n`, `1 by your choice: moved\n\s+Other\n`, `1 by your choice: left on this Mac\n\s+MyTool\n`} {
		if !regexp.MustCompile(re).MatchString(out) {
			t.Errorf("report lacks %q:\n%s", re, out)
		}
	}
}

// A home folder that is itself a link is scanned, and what other apps say about it
// with its real path still counts.
func TestScanLinkedHome(t *testing.T) {
	real, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	put(t, real, "Dropbox/x", 10)
	put(t, real, "notes", 10)
	link(t, filepath.Join(real, "Dropbox/shared"), real, "Shared")
	writeAt(t, real, ".dropbox/info.json", []byte(`{"personal":{"path":"`+filepath.Join(real, "Dropbox")+`"}}`))
	home := filepath.Join(t.TempDir(), "home")
	if err := os.Symlink(real, home); err != nil {
		t.Fatal(err)
	}
	m := scanHome(t, home, nil)
	if it := itemAt(t, m, "notes"); it.Label != Move || it.Size != 10 {
		t.Errorf("notes: %+v", it)
	}
	if it := itemAt(t, m, "Dropbox"); it.Label != Cloud {
		t.Errorf("Dropbox by its real path: %+v", it)
	}
	if it := itemAt(t, m, "Shared"); it.Label != Cloud {
		t.Errorf("a link into Dropbox by its real path: %+v", it)
	}
}

// A container on another disk is not listed: it stays one item, which the walk
// reports as another disk.
func TestListUnitsOtherDisk(t *testing.T) {
	home := t.TempDir()
	put(t, home, ".config/tool/x", 10)
	fi, err := os.Lstat(filepath.Join(home, ".config"))
	if err != nil {
		t.Fatal(err)
	}
	dev := statOf(fi).dev
	for _, c := range []struct {
		root uint64
		want string
	}{{dev, ".config/tool"}, {dev + 1, ".config"}} {
		s := &scanner{o: scanOptions{home: home}, rootDev: c.root}
		var got []string
		for _, it := range s.listUnits("", home) {
			got = append(got, it.Path)
		}
		if strings.Join(got, ",") != c.want {
			t.Errorf("home disk %d, .config disk %d: items %v, want %s", c.root, dev, got, c.want)
		}
	}
}

// A FIFO where scan expects a file or a folder must not make it wait forever.
func TestScanFIFOsDoNotHang(t *testing.T) {
	within := func(what string, f func()) {
		t.Helper()
		done := make(chan struct{})
		go func() { defer close(done); f() }()
		select {
		case <-done:
		case <-time.After(10 * time.Second):
			t.Fatalf("%s: still waiting after 10s", what)
		}
	}
	fifo := func(root, rel string) string {
		p := filepath.Join(root, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := syscall.Mkfifo(p, 0o600); err != nil {
			t.Fatal(err)
		}
		return p
	}
	home, apps, casks := t.TempDir(), t.TempDir(), t.TempDir()
	put(t, home, "notes", 10)
	fifo(home, ".dropbox/info.json")
	fifo(apps, "Piped.app/Contents/Info.plist")
	fifo(casks, "piped/.metadata/1.0/20240101.1/Casks/piped.json")
	choices := fifo(t.TempDir(), "choices.txt")
	within("Dropbox info, Info.plist and cask file", func() {
		m := scanHome(t, home, func(o *scanOptions) { o.appDirs, o.caskrooms = []string{apps}, []string{casks} })
		if len(m.Apps) != 1 || m.Apps[0].ID != "" {
			t.Errorf("apps: %+v", m.Apps)
		}
	})
	within("choices file", func() {
		if _, err := buildMap(scanOptions{home: home, choices: choices}); err == nil || !strings.Contains(err.Error(), "not a regular file") {
			t.Errorf("a FIFO as the choices file: %v", err)
		}
	})
	within("a FIFO listed as a folder", func() {
		if _, err := readDir(fifo(home, "pipe")); err == nil {
			t.Error("listed a FIFO")
		}
	})
	within("a link to a FIFO", func() {
		link(t, filepath.Join(home, "pipe"), home, "to-pipe")
		if _, err := openRegular(filepath.Join(home, "to-pipe")); !errors.Is(err, errNotRegular) {
			t.Errorf("opened a link to a FIFO: %v", err)
		}
	})
}
