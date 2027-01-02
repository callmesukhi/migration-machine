package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path"
	"path/filepath"
	"strings"
)

func browserDictionary(rel string) (string, string) {
	if path.Base(rel) == "Custom Dictionary.txt" {
		return bookmark(path.Dir(rel) + "/Bookmarks")
	}
	if strings.HasPrefix(rel, appSupport+"Firefox/Profiles/") && path.Base(rel) == "persdict.dat" &&
		path.Dir(path.Dir(rel)) == appSupport+"Firefox/Profiles" {
		return "Firefox", path.Base(path.Dir(rel))
	}
	return "", ""
}

func browserSettings(rel string) (string, string) {
	if path.Base(rel) != "Preferences" {
		return "", ""
	}
	return bookmark(path.Dir(rel) + "/Bookmarks")
}

// A deliberately small set of typed settings. Never copy the original
// Preferences document: it can contain account and device-specific data.
func portableSettings(file string, before os.FileInfo) ([]byte, error) {
	const limit = 16 << 20
	f, err := openRegular(file)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil || !os.SameFile(before, fi) || fi.Size() > limit {
		return nil, refusef("browser settings changed or exceed 16 MiB: %s", file)
	}
	b, err := io.ReadAll(io.LimitReader(f, limit+1))
	if err != nil {
		return nil, err
	}
	after, err := f.Stat()
	if err != nil || int64(len(b)) != before.Size() || !after.ModTime().Equal(before.ModTime()) {
		return nil, refusef("browser settings changed during capture: %s", file)
	}
	var raw map[string]any
	if json.Unmarshal(b, &raw) != nil || raw == nil {
		return nil, refusef("cannot read browser settings: %s", file)
	}
	selected := map[string]any{}
	for _, field := range []string{"bookmark_bar.show_on_all_tabs", "browser.show_home_button", "browser.show_forward_button", "download.prompt_for_download", "webkit.webprefs.default_font_size", "webkit.webprefs.default_fixed_font_size"} {
		parts := strings.Split(field, ".")
		obj := raw
		for _, k := range parts[:len(parts)-1] {
			obj, _ = obj[k].(map[string]any)
		}
		key := parts[len(parts)-1]
		v := obj[key]
		if strings.HasSuffix(key, "_font_size") {
			n, ok := v.(float64)
			if !ok || n < 1 || n > 96 || float64(int(n)) != n {
				continue
			}
		} else if _, ok := v.(bool); !ok {
			continue
		}
		dst := selected
		for _, k := range parts[:len(parts)-1] {
			if dst[k] == nil {
				dst[k] = map[string]any{}
			}
			dst = dst[k].(map[string]any)
		}
		dst[key] = v
	}
	if len(selected) == 0 {
		return nil, nil
	}
	return json.Marshal(selected)
}

func validateBrowserSettings(file string, info os.FileInfo) error {
	clean, err := portableSettings(file, info)
	if err != nil {
		return err
	}
	if len(clean) == 0 || info.Size() != int64(len(clean)) {
		return refusef("unexpected browser settings in %s", file)
	}
	f, err := openRegular(file)
	if err != nil {
		return err
	}
	defer f.Close()
	b, err := io.ReadAll(io.LimitReader(f, int64(len(clean)+1)))
	if err != nil || !bytes.Equal(b, clean) {
		return refusef("non-portable browser settings in %s", file)
	}
	return nil
}

func writeSettings(dest, rel string, b []byte) error {
	dst := filepath.Join(dest, rel)
	if err := os.MkdirAll(filepath.Dir(dst), 0700); err != nil {
		return err
	}
	f, err := os.OpenFile(dst, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	_, err = f.Write(b)
	closeErr := f.Close()
	if err != nil {
		return fmt.Errorf("write browser settings: %w", err)
	}
	return closeErr
}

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
