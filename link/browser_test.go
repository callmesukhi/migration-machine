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

func TestPortableBrowserSettings(t *testing.T) {
	home, state, data, install := t.TempDir(), t.TempDir(), t.TempDir(), t.TempDir()
	rel := appSupport + "Google/Chrome/Profile 3/Preferences"
	raw := `{"account_info":[{"name":"not portable"}],"browser":{"show_home_button":false,"show_forward_button":"not a boolean"},"webkit":{"webprefs":{"default_font_size":18,"default_fixed_font_size":999}},"download":{"prompt_for_download":true,"default_directory":"/old"}}`
	const want = `{"browser":{"show_home_button":false},"download":{"prompt_for_download":true},"webkit":{"webprefs":{"default_font_size":18}}}`
	writeAt(t, home, rel, []byte(raw))
	m := scanHome(t, home, nil)
	if len(m.BrowserSettings) != 1 || m.BrowserSettings[0].Profile != "Profile 3" {
		t.Fatalf("profile not discovered: %v", m.BrowserSettings)
	}
	writeAt(t, state, "scan/choices.txt", []byte("move\t"+rel+"\n"))
	var preview bytes.Buffer
	if err := stageSelected(home, state, data, install, "", &preview); err != nil || !strings.Contains(preview.String(), fmt.Sprintf("1 file(s), %d bytes", len(want))) {
		t.Fatalf("preview %q: %v", preview.String(), err)
	}
	dest := filepath.Join(t.TempDir(), "selected")
	if err := stageSelected(home, state, data, install, dest, io.Discard); err != nil {
		t.Fatal(err)
	}
	if b, err := os.ReadFile(filepath.Join(dest, rel)); err != nil || string(b) != want {
		t.Fatalf("unexpected settings: %q, %v", b, err)
	}
	if err := listSelected([]string{dest, "1"}, io.Discard); err != nil {
		t.Fatal(err)
	}
	writeAt(t, dest, rel, []byte(raw))
	if err := listSelected([]string{dest, "1"}, io.Discard); err == nil {
		t.Fatal("accepted unfiltered profile")
	}
}

func TestProfileBookmarks(t *testing.T) {
	home, state := t.TempDir(), t.TempDir()
	paths := []string{
		appSupport + "Google/Chrome/Default/Bookmarks",
		appSupport + "Google/Chrome/Profile 12/Bookmarks",
		appSupport + "BraveSoftware/Brave-Browser/Profile 1/Bookmarks",
		appSupport + "Microsoft Edge/Default/Bookmarks",
		appSupport + "Firefox/Profiles/abc.default/bookmarkbackups/bookmarks-2026.jsonlz4",
		"Library/Safari/Bookmarks.plist",
	}
	for _, p := range paths {
		put(t, home, p, 11)
	}
	for _, p := range []string{"Google/Chrome/Profile 12/Cookies", "Google/Chrome/Default/Login Data", "Firefox/Profiles/abc.default/places.sqlite", "Google/Chrome/Profile foo/Bookmarks"} {
		put(t, home, appSupport+p, 3)
		if selectable(appSupport+p, false) {
			t.Fatalf("unexpected profile data: %s", p)
		}
	}
	m := scanHome(t, home, nil)
	var got []string
	for _, b := range m.Bookmarks {
		got = append(got, b.Path)
	}
	slices.Sort(paths)
	if !slices.Equal(got, paths) {
		t.Fatalf("bookmark paths: %v", got)
	}
	if text, _ := report(m); !strings.Contains(text, "Chrome (Profile 12)") {
		t.Fatal(text)
	}
	p := appSupport + "Google/Chrome/Profile 12/Bookmarks"
	writeAt(t, state, "scan/choices.txt", []byte("move\t"+p+"\n"))
	dest := filepath.Join(t.TempDir(), "selected")
	if err := stageSelected(home, state, t.TempDir(), t.TempDir(), dest, io.Discard); err != nil {
		t.Fatal(err)
	}
	var list bytes.Buffer
	if err := listSelected([]string{dest, "1"}, &list); err != nil || list.String() != p+"\x00" {
		t.Fatalf("got %q (%v)", list.String(), err)
	}
}
