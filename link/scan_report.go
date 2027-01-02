package main

import (
	"fmt"
	"io"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

type reportOptions struct {
	all     bool
	top     int
	command string // how the user runs a scan, for the commands shown ("migrate scan")
	mapFile string // where the map was saved, as shown to the user
}

type reportEntry struct {
	path  string // home-relative
	more  int    // other paths like it (grouped parts)
	bytes int64
	why   string
	note  string
}

func section(w io.Writer, title string) { fmt.Fprintf(w, "\n==== %s ====\n", title) }
func info(w io.Writer, format string, a ...any) {
	fmt.Fprintf(w, "         "+format+"\n", a...)
}

// printReport prints the map for people and returns the exit code: 3 while something
// that would move could not be read or something is waiting for the user's decision.
func printReport(w io.Writer, m *Map, ro reportOptions) int {
	if ro.top < 1 {
		ro.top = 8
	}
	section(w, "This Mac")
	var mac []string
	for _, s := range []string{m.Mac.Model, joinNonEmpty(m.Mac.OS, paren(m.Mac.Build)), m.Mac.Chip} {
		if s != "" {
			mac = append(mac, s)
		}
	}
	mac = append(mac, "user "+m.Mac.User)
	info(w, "%s", strings.Join(mac, ", "))
	if m.Mac.Managed {
		by := ""
		if m.Mac.MDMServer != "" {
			by = " (" + m.Mac.MDMServer + ")"
		}
		info(w, "Managed by your company%s: what IT installs (apps, settings, certificates)", by)
		info(w, "comes back from IT on the new Mac, not from this tool.")
	}
	info(w, "Home folder: %s on disk in %s files (cloud folders are not opened, so not counted)",
		humanBytes(m.Totals.Bytes), groupDigits(m.Totals.Files))

	groups := map[Label][]reportEntry{}
	var undecided []reportEntry
	var unknown []string
	for _, it := range m.Items {
		own := it.Bytes
		var inside []string
		for _, p := range it.Parts {
			own -= p.Bytes
		}
		for _, l := range []Label{Rebuild, Leave, Move} {
			var b int64
			for _, p := range it.Parts {
				if p.Label == l {
					b += p.Bytes
				}
			}
			if b > 0 && l != it.Label {
				inside = append(inside, humanBytes(b)+" "+labelVerb(l))
			}
		}
		e := reportEntry{path: it.Path, bytes: own, why: itemWhy(it)}
		if len(inside) > 0 {
			e.note = "inside it, " + strings.Join(inside, ", ")
		}
		if !it.Measured && it.Label != Cloud {
			e.note = "not measured"
		}
		if it.Label == Ask {
			e.bytes = it.Bytes
			undecided = append(undecided, e)
		} else {
			groups[it.Label] = append(groups[it.Label], e)
		}
		if it.Unknown && it.Choice == "" {
			unknown = append(unknown, "~/"+it.Path)
		}
	}
	// Parts: those the user decides are listed one by one; the rest are grouped by rule.
	grouped := map[string]*reportEntry{}
	for _, it := range m.Items {
		for _, p := range it.Parts {
			switch {
			case p.Label == Ask && p.Choice == "":
				undecided = append(undecided, reportEntry{path: p.Paths[0], bytes: p.Bytes, why: p.Why})
			case p.Rule == "choice":
				groups[p.Label] = append(groups[p.Label], reportEntry{path: p.Paths[0], bytes: p.Bytes, why: "your choice: " + p.Choice})
			case p.Label == Cloud:
				groups[Cloud] = append(groups[Cloud], reportEntry{path: p.Paths[0], why: p.Why})
			default:
				key := string(p.Label) + "\x00" + p.Rule
				g := grouped[key]
				if g == nil {
					g = &reportEntry{path: p.Paths[0], why: p.Why, more: -1}
					grouped[key] = g
				}
				g.bytes += p.Bytes
				g.more += p.Count
			}
		}
	}
	for key, g := range grouped {
		l := Label(key[:strings.IndexByte(key, 0)])
		groups[l] = append(groups[l], *g)
	}

	titles := []struct {
		l     Label
		title string
	}{
		{Move, "Suggested for migration (select local folders below)"},
		{Rebuild, "Made again on the new Mac, not copied"},
		{Leave, "Left behind: not needed on the new Mac"},
	}
	for _, t := range titles {
		es := groups[t.l]
		var total int64
		for _, e := range es {
			total += e.bytes
		}
		section(w, fmt.Sprintf("%s: %s", t.title, humanBytes(total)))
		printEntries(w, es, ro, total)
	}

	section(w, "Cloud-managed folders: not copied, never opened")
	m.Uploads.print(w)
	cloud := groups[Cloud]
	sort.Slice(cloud, func(i, j int) bool { return cloud[i].path < cloud[j].path })
	if len(cloud) == 0 {
		info(w, "nothing found")
	}
	for _, e := range cloud {
		fmt.Fprintf(w, "  %9s  ~/%s\n", "", e.path)
		info(w, "  %s", e.why)
	}

	if len(unknown) > 0 {
		section(w, fmt.Sprintf("Not recognised yet: %d (review before migration)", len(unknown)))
		shown := unknown
		if !ro.all && len(shown) > 3*ro.top {
			shown = shown[:3*ro.top]
		}
		info(w, "%s", strings.Join(shown, ", "))
		if len(shown) < len(unknown) {
			info(w, "and %d more: %s --all", len(unknown)-len(shown), ro.command)
		}
		info(w, "Skip any you do not need with %s --skip PATH.", ro.command)
	}

	printApps(w, m, ro)
	printAppData(w, m, ro)
	if len(m.Bookmarks) > 0 {
		section(w, "Browser bookmarks by profile")
		info(w, "Quit browsers on both Macs. Existing bookmarks stay; browser sign-ins are not transferred.")
		for i, b := range m.Bookmarks {
			if !ro.all && i >= ro.top {
				info(w, "and %d more: %s --all", len(m.Bookmarks)-i, ro.command)
				break
			}
			info(w, "%s (%s), %s", b.Browser, b.Profile, humanBytes(b.Size))
			if c := choiceAbove(b.Path, m.Choices); c != "" {
				info(w, "  %s: %s", c, shellTilde(b.Path))
			} else {
				info(w, "  %s --move %s", ro.command, shellTilde(b.Path))
			}
		}
	}

	printSelections := func(title string, paths []string) {
		if len(paths) == 0 {
			return
		}
		section(w, title)
		for i, rel := range paths {
			if !ro.all && i >= ro.top {
				info(w, "and %d more: %s --all", len(paths)-i, ro.command)
				break
			}
			if choice := choiceAbove(rel, m.Choices); choice != "" {
				info(w, "%s: %s", choice, shellTilde(rel))
			} else {
				info(w, "%s --move %s", ro.command, shellTilde(rel))
			}
		}
	}
	printSelections("Local folders available to select (not automatically included)", m.LocalFolders)
	printSelections("Developer settings and local skills available for selected capture", m.Developer)
	var settings []string
	for _, b := range m.BrowserSettings {
		settings = append(settings, b.Path)
	}
	printSelections("Browser settings (portable display and download options only)", settings)
	var dictionaries []string
	for _, b := range m.Dictionaries {
		dictionaries = append(dictionaries, b.Path)
	}
	printSelections("Browser spelling dictionaries", dictionaries)

	if len(m.Choices) > 0 {
		section(w, fmt.Sprintf("Your choices: %d", len(m.Choices)))
		for _, c := range m.Choices {
			note := ""
			if c.Missing {
				note = " (it no longer exists)"
			} else if c.Ignored {
				note = " (migration-machine's own folder: a choice does not change it)"
			}
			info(w, "%s ~/%s%s", c.Choice, c.Path, note)
		}
		info(w, "Undo one with %s --reset PATH, or all with %s --reset all.", ro.command, ro.command)
	}

	unread := printProblems(w, m, ro)

	sort.Slice(undecided, func(i, j int) bool {
		if undecided[i].bytes != undecided[j].bytes {
			return undecided[i].bytes > undecided[j].bytes
		}
		return undecided[i].path < undecided[j].path
	})
	if len(undecided) > 0 {
		section(w, fmt.Sprintf("You decide: %d", len(undecided)))
		for _, e := range undecided {
			fmt.Fprintf(w, "  %9s  ~/%s\n", sizeOrBlank(e), e.path)
			info(w, "  %s", e.why)
			if e.note != "" && e.note != "not measured" {
				info(w, "  (%s)", e.note)
			}
			if selectable(e.path, true) || selectable(e.path, false) {
				info(w, "  Move it: %s --move %s", ro.command, shellTilde(e.path))
			} else {
				info(w, "  Not supported by --move. Back it up separately if needed.")
			}
			info(w, "  Skip it: %s --skip %s", ro.command, shellTilde(e.path))
		}
	}

	section(w, "Result")
	if ro.mapFile != "" {
		info(w, "The full map is saved in %s (names and sizes only).", ro.mapFile)
	}
	info(w, "This scan changed nothing. Capture and send apply your saved file choices.")
	info(w, "Review selected files and sizes first: %s --preview", ro.command)
	info(w, "For broader coverage, review %s --preview --home before migrate send --home.", ro.command)
	info(w, "For just the selected files, use migrate --data NEW_DIR capture --selected.")
	switch {
	case len(undecided) > 0 && unread > 0:
		info(w, "Decide the %d item(s) under \"You decide\", deal with what could not be read, then run %s again.", len(undecided), ro.command)
	case len(undecided) > 0:
		info(w, "Decide the %d item(s) under \"You decide\", then run %s again.", len(undecided), ro.command)
	case unread > 0:
		info(w, "Deal with what could not be read (see above), then run %s again.", ro.command)
	case m.Uploads.needsReview():
		info(w, "Cloud uploads need review before you retire this Mac.")
	default:
		info(w, "Everything is decided.")
	}
	if len(undecided) > 0 || unread > 0 || m.Uploads.needsReview() {
		return 3
	}
	return 0
}

func printEntries(w io.Writer, es []reportEntry, ro reportOptions, total int64) {
	sort.Slice(es, func(i, j int) bool {
		if es[i].bytes != es[j].bytes {
			return es[i].bytes > es[j].bytes
		}
		return es[i].path < es[j].path
	})
	if len(es) == 0 {
		info(w, "nothing")
		return
	}
	n := len(es)
	if !ro.all && n > ro.top {
		n = ro.top
	}
	var shown int64
	for _, e := range es[:n] {
		shown += e.bytes
		name := "~/" + e.path
		if e.more > 0 {
			name += fmt.Sprintf(" and %d more like it", e.more)
		}
		fmt.Fprintf(w, "  %9s  %s\n", sizeOrBlank(e), name)
		why := e.why
		if e.note != "" {
			why += " (" + e.note + ")"
		}
		info(w, "  %s", why)
	}
	if n < len(es) {
		info(w, "and %d more (%s): %s --all lists everything", len(es)-n, humanBytes(total-shown), ro.command)
	}
}

func sizeOrBlank(e reportEntry) string {
	if e.note == "not measured" {
		return ""
	}
	return humanBytes(e.bytes)
}

func printAppData(w io.Writer, m *Map, ro reportOptions) {
	if len(m.AppData) == 0 {
		return
	}
	section(w, "Local app data (whole folder sizes, not transfer sizes)")
	info(w, "Quit the app before copying. Only the listed asset folders can be selected here.")
	shown := 0
	for _, row := range m.AppData {
		if !ro.all && (len(row.Folders) == 0 || shown >= ro.top) {
			continue
		}
		shown++
		name := row.App
		if name == "" {
			name = "Unmatched"
		} else if row.Match == "name" {
			name += " (name match)"
		}
		note := ""
		if row.Incomplete {
			note = " (partial)"
		}
		info(w, "%s: %s in %d file(s)%s, %s", name, humanBytes(row.Bytes), row.Files, note, shellTilde(row.Path))
		for _, folder := range row.Folders {
			if choice := choiceAbove(folder, m.Choices); choice != "" {
				info(w, "  %s: %s", choice, shellTilde(folder))
			} else {
				info(w, "  %s --move %s", ro.command, shellTilde(folder))
			}
		}
	}
	if shown < len(m.AppData) {
		info(w, "%s --all shows all %d app data locations.", ro.command, len(m.AppData))
	}
}

func printApps(w io.Writer, m *Map, ro reportOptions) {
	section(w, fmt.Sprintf("Apps: %d", len(m.Apps)))
	if len(m.Apps) == 0 {
		info(w, "none found in /Applications or ~/Applications")
		return
	}
	bySource := map[string][]string{}
	for _, a := range m.Apps {
		key := a.Source
		if a.Choice != "" {
			key = "choice-" + a.Choice
		}
		bySource[key] = append(bySource[key], a.Name)
	}
	what := map[string]string{
		"homebrew": "installed again", "app-store": "downloaded again", "iphone-app": "downloaded again",
		"setapp": "install them again from Setapp", "adobe": "install them again from Creative Cloud",
		"web-app": "made again by the browser, or moved", "installer": "moved; if one does not start, run its installer again",
		"by-hand": "moved as they are", "apple": "nothing to do",
		"choice-move": "moved", "choice-skip": "left on this Mac",
	}
	groups := append(appSources[:len(appSources):len(appSources)],
		struct{ key, name string }{"choice-move", "by your choice"}, struct{ key, name string }{"choice-skip", "by your choice"})
	for _, s := range groups {
		names := bySource[s.key]
		if len(names) == 0 {
			continue
		}
		info(w, "%4d %s: %s", len(names), s.name, what[s.key])
		if s.key == "by-hand" || s.key == "installer" || strings.HasPrefix(s.key, "choice-") {
			shown := names
			if !ro.all && len(shown) > 3*ro.top {
				shown = shown[:3*ro.top]
			}
			line := strings.Join(shown, ", ")
			if len(shown) < len(names) {
				line += fmt.Sprintf(", and %d more", len(names)-len(shown))
			}
			info(w, "     %s", line)
		}
	}
	if m.Mac.Managed {
		info(w, "Apps your company installed come back from IT on the new Mac.")
	}
}

// printProblems lists what could not be read inside things that would move, and
// returns how many there are. Places that are left behind anyway are only counted.
func printProblems(w io.Writer, m *Map, ro reportOptions) int {
	var matter []Problem
	for _, p := range m.Problems {
		if copied(p.Label) {
			matter = append(matter, p)
		}
	}
	extra := m.ProblemsCopy - len(matter)
	ignored := m.ProblemsTotal - m.ProblemsCopy
	if len(matter) == 0 && extra == 0 {
		return 0
	}
	section(w, fmt.Sprintf("Could not look inside: %d", len(matter)+extra))
	n := len(matter)
	if !ro.all && n > 2*ro.top {
		n = 2 * ro.top
	}
	reasons := map[string]bool{}
	for _, p := range matter[:n] {
		reasons[p.Reason] = true
		what := map[string]string{
			"protected":     "macOS keeps it private",
			"no-permission": "your user cannot read it (often made by a command run as an administrator)",
			"other-disk":    "another disk is mounted here: it is not scanned",
			"too-deep":      "folders nested too deeply",
		}[p.Reason]
		if what == "" {
			what = p.Error
		}
		where := "~/" + p.Path
		if filepath.IsAbs(p.Path) {
			where = p.Path // an apps folder outside the home folder
		}
		info(w, "%s: %s", where, what)
	}
	if n < len(matter) {
		info(w, "and %d more: %s --all", len(matter)-n, ro.command)
	}
	if extra > 0 {
		info(w, "and %d more not listed in the map", extra)
	}
	if reasons["protected"] {
		info(w, "To include these, open System Settings > Privacy & Security > Full Disk Access,")
		info(w, "turn on the app you run this in (Terminal, iTerm, ...), then scan again.")
	}
	info(w, "Or skip a place you do not need: %s --skip PATH.", ro.command)
	if ignored > 0 {
		info(w, "(%d more are inside things that are not copied anyway, so they do not matter.)", ignored)
	}
	return len(matter) + extra
}

func itemWhy(it *Item) string {
	switch it.Choice {
	case choiceMove:
		return "your choice: move (" + it.Why + ")"
	case choiceSkip:
		return "your choice: skip (" + it.Why + ")"
	}
	return it.Why
}

func labelVerb(l Label) string {
	switch l {
	case Rebuild:
		return "is made again"
	case Leave:
		return "is left behind"
	case Move:
		return "is moved"
	}
	return string(l)
}

func joinNonEmpty(a, b string) string {
	if b == "" {
		return a
	}
	if a == "" {
		return ""
	}
	return a + " " + b
}

func paren(s string) string {
	if s == "" {
		return ""
	}
	return "(" + s + ")"
}

var shellSafe = regexp.MustCompile(`^[A-Za-z0-9._/@%+=:,-]+$`)

// shellTilde writes a home-relative path so it can be pasted into a shell.
func shellTilde(rel string) string {
	if shellSafe.MatchString(rel) {
		return "~/" + rel
	}
	return "~/'" + strings.ReplaceAll(rel, "'", `'\''`) + "'"
}
