package main

import (
	"bytes"
	"io"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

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
