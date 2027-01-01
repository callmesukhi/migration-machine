package main

import (
	"path"
	"strings"
)

type BookmarkFile struct {
	Browser string `json:"browser"`
	Profile string `json:"profile"`
	Path    string `json:"path"`
	Size    int64  `json:"size"`
}

var chromiumRoots = map[string]string{
	"Google/Chrome":               "Chrome",
	"Google/Chrome Beta":          "Chrome Beta",
	"Google/Chrome Canary":        "Chrome Canary",
	"BraveSoftware/Brave-Browser": "Brave",
	"Microsoft Edge":              "Edge",
	"Chromium":                    "Chromium",
	"Vivaldi":                     "Vivaldi",
}

// Only portable bookmark files, never a browser profile or its sign-in state.
func bookmark(rel string) (browser, profile string) {
	if rel == "Library/Safari/Bookmarks.plist" {
		return "Safari", "Default"
	}
	if !strings.HasPrefix(rel, appSupport) {
		return "", ""
	}
	p := rel[len(appSupport):]
	if path.Base(p) == "Bookmarks" {
		parent := path.Dir(p)
		if name := chromiumRoots[path.Dir(parent)]; name != "" {
			id := path.Base(parent)
			if id == "Default" || (strings.HasPrefix(id, "Profile ") && len(id) > 8 && strings.Trim(id[8:], "0123456789") == "") {
				return name, id
			}
		}
	}
	if strings.HasPrefix(p, "Firefox/Profiles/") {
		parts := strings.Split(p, "/")
		if len(parts) == 5 && parts[3] == "bookmarkbackups" &&
			strings.HasPrefix(parts[4], "bookmarks-") && (strings.HasSuffix(parts[4], ".jsonlz4") || strings.HasSuffix(parts[4], ".json")) {
			return "Firefox", parts[2]
		}
	}
	return "", ""
}
