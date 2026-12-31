package main

import (
	"bytes"
	"strings"
	"testing"
)

func TestBrewAppIdentity(t *testing.T) {
	const input = `tap "team/tools"
brew "jq"
cask "team/tools/editor", args: { appdir: "~/Applications" }
mas "Viewer", id: 123
cask "missing"
`
	old := []App{
		{Name: "Editor", Cask: "editor", ID: "org.example.Edit", Version: "1.10", Path: "/private/home/Editor.app"},
		{Name: "Viewer", Source: "app-store", ID: "org.example.viewer", Version: "2"},
	}
	var captured, filtered, report bytes.Buffer
	if err := brewApps(strings.NewReader(input), &captured, &report, old, true); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(captured.String(), "/private/home") {
		t.Fatal("local path in capture")
	}
	for _, tc := range []struct {
		apps []App
		want string
	}{
		{nil, input},
		{[]App{{Name: "Renamed", ID: "org.example.edit", Version: "1.9"}, {Name: "Viewer", ID: "org.example.viewer", Version: "3"}}, "tap \"team/tools\"\nbrew \"jq\"\ncask \"missing\"\n"},
	} {
		filtered.Reset()
		if err := brewApps(strings.NewReader(captured.String()), &filtered, &report, tc.apps, false); err != nil || filtered.String() != tc.want {
			t.Fatalf("filter: %v, got %q, want %q", err, filtered.String(), tc.want)
		}
	}
	if strings.Count(report.String(), "old Mac has a newer version") != 1 || !strings.Contains(report.String(), `KEEP "Renamed"`) {
		t.Fatalf("unexpected report: %s", report.String())
	}
}

func TestBrewAppConflicts(t *testing.T) {
	var out bytes.Buffer
	for _, line := range []string{
		appComment + "bad\ncask \"foo\"\n",
		appComment + `[{"name":"Foo","id":"com.old"}]` + "\n",
		appComment + `[{"name":"Foo","id":"com.old"}]` + "\ncask \"foo\"\n",
		appComment + `[{"name":"Foo","id":"com.other"},{"name":"Bar","id":"com.bar"}]` + "\ncask \"both\"\n",
	} {
		if err := brewApps(strings.NewReader(line), &out, &out, []App{{Name: "Foo", ID: "com.other"}}, false); err == nil {
			t.Fatalf("accepted %q", line)
		}
	}
}
