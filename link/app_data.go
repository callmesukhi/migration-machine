package main

import (
	"path"
	"strings"
)

// A storage path can outlive its app. A display-name match is a hint, not
// evidence of ownership. Never use it to redirect files to another path.
type AppData struct {
	Path       string   `json:"path"`
	App        string   `json:"app,omitempty"`
	Match      string   `json:"match,omitempty"`
	Bytes      int64    `json:"bytes"`
	Files      int64    `json:"files"`
	Incomplete bool     `json:"incomplete,omitempty"`
	Folders    []string `json:"selectable,omitempty"`
}

const appSupport = "Library/Application Support/"
const appContainers = "Library/Containers/"

// Use the catalog's order even when a case-insensitive volume accepts aliases.
var appStorageRules = func() []rule {
	var rules []rule
	for _, r := range unitRules {
		if len(r.segs) == 3 && r.segs[0] == "Library" {
			r.Path = strings.ToLower(r.Path)
			rules = append(rules, r)
		}
	}
	return rules
}()

// Keep selection narrower than the inventory. Never accept a whole profile,
// a container's system files or an arbitrary Application Support subtree.
func appAssetRoot(rel string) string {
	var root, base, rest string
	switch {
	case strings.HasPrefix(rel, appSupport):
		name, tail, ok := strings.Cut(rel[len(appSupport):], "/")
		if !ok || strings.HasPrefix(name, ".") || strings.HasPrefix(strings.ToLower(name), "com.apple.") {
			return ""
		}
		root = appSupport + name
		base, rest = root, tail
	case strings.HasPrefix(rel, appContainers):
		id, tail, ok := strings.Cut(rel[len(appContainers):], "/")
		if !ok || !strings.Contains(id, ".") || strings.HasPrefix(id, ".") {
			return ""
		}
		const sub = "Data/Library/Application Support/"
		if !strings.HasPrefix(tail, sub) {
			return ""
		}
		root = appContainers + id
		base, rest = root+"/"+strings.TrimSuffix(sub, "/"), tail[len(sub):]
	default:
		return ""
	}
	folder, _, _ := strings.Cut(rest, "/")
	switch strings.ToLower(folder) {
	case "templates", "presets", "snippets", "themes", "palettes", "brushes",
		"keymaps", "keybindings", "color schemes", "dictionaries", "swatches", "styles", "layouts":
	default:
		return ""
	}
	if strings.ContainsAny(root, "\x00\t\r\n") {
		return ""
	}
	root = strings.ToLower(root)
	for _, r := range appStorageRules {
		if ok, _ := path.Match(r.Path, root); ok {
			if r.ID == "app-support" || r.ID == "containers" {
				return base + "/" + folder
			}
			break
		}
	}
	return ""
}

func appInventory(items []*Item, apps []App) []AppData {
	ids, names := map[string]string{}, map[string]string{}
	for _, a := range apps {
		if a.ID != "" {
			key := strings.ToLower(a.ID)
			if previous, exists := ids[key]; exists && previous != a.Name {
				ids[key] = ""
			} else {
				ids[key] = a.Name
			}
		}
		key := strings.ToLower(a.Name)
		if _, exists := names[key]; exists {
			names[key] = ""
		} else {
			names[key] = a.Name
		}
	}
	var rows []AppData
	for _, it := range items {
		if !it.appDir {
			continue
		}
		row := AppData{Path: it.Path, Bytes: it.Bytes, Files: it.Files, Incomplete: it.Problems > 0, Folders: it.assets}
		key := strings.ToLower(path.Base(it.Path))
		if name := ids[key]; name != "" {
			row.App, row.Match = name, "bundle-id"
		} else if strings.HasPrefix(it.Path, appSupport) && names[key] != "" {
			row.App, row.Match = names[key], "name"
		}
		rows = append(rows, row)
	}
	return rows
}
