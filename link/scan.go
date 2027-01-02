package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

// `mm-link scan` builds the migration map: every item in a home folder, what it
// would weigh, and what happens to it (see scan_rules.go). It reads names and sizes
// only. It never opens a file's contents (apart from apps' Info.plist, Finder's
// settings and cloud apps' folder lists), never follows a link, never leaves the
// home folder's disk, and never lists a cloud folder, because listing one can make
// its app download everything.

const scanSchema = 1

type Map struct {
	Schema          int            `json:"schema"`
	Tool            string         `json:"tool"`
	Created         string         `json:"created"`
	Home            string         `json:"home"`
	Mac             MacInfo        `json:"mac"`
	Totals          Totals         `json:"totals"`
	Items           []*Item        `json:"items"`
	Apps            []App          `json:"apps"`
	Choices         []Choice       `json:"choices"`
	Developer       []string       `json:"developer_selections,omitempty"`
	LocalFolders    []string       `json:"local_folders,omitempty"`
	AppData         []AppData      `json:"app_data,omitempty"`
	Bookmarks       []BookmarkFile `json:"bookmarks,omitempty"`
	BrowserSettings []BookmarkFile `json:"browser_settings,omitempty"`
	Dictionaries    []BookmarkFile `json:"browser_dictionaries,omitempty"`
	Uploads         *Uploads       `json:"uploads,omitempty"`
	Problems        []Problem      `json:"problems"`
	ProblemsTotal   int            `json:"problems_total"`
	ProblemsCopy    int            `json:"problems_copied"` // problems inside things that would be copied
	Seconds         float64        `json:"seconds"`
}

type MacInfo struct {
	Model     string `json:"model,omitempty"`
	OS        string `json:"os,omitempty"`
	Build     string `json:"build,omitempty"`
	Chip      string `json:"chip,omitempty"`
	User      string `json:"user,omitempty"`
	Managed   bool   `json:"managed"`
	MDMServer string `json:"mdm_server,omitempty"`
}

// Item is one entry of the map. Bytes is the space it takes on disk (what Finder
// shows), Size the sum of the files' lengths. Both include its parts.
type Item struct {
	Path      string  `json:"path"`
	Label     Label   `json:"label"`
	Suggested Label   `json:"suggested"`
	Choice    string  `json:"choice,omitempty"`
	Rule      string  `json:"rule"`
	Kind      string  `json:"kind"`
	Why       string  `json:"why"`
	Unknown   bool    `json:"unknown,omitempty"`
	Measured  bool    `json:"measured"`
	Bytes     int64   `json:"bytes"`
	Size      int64   `json:"size"`
	Files     int64   `json:"files"`
	Link      string  `json:"link,omitempty"`
	Parts     []*Part `json:"parts,omitempty"`
	Problems  int     `json:"problems,omitempty"`

	parts        map[string]*Part
	localDir     bool
	appDir       bool
	assets       []string
	bookmarks    []BookmarkFile
	settings     []BookmarkFile
	dictionaries []BookmarkFile
	unreadable   bool
	whole        bool           // matched by a part rule itself (a virtual environment, a Photos library): no rules inside
	mu           sync.Mutex     // guards the counts and parts while folders are walked in parallel
	wg           sync.WaitGroup // folders of this item being walked by helpers
}

// Part is a group of folders (or files) inside an item that get another label. Parts
// the user decides (Ask, or a choice) are one path each; the others are grouped by
// rule, with up to maxPartPaths examples.
type Part struct {
	Rule   string   `json:"rule"`
	Label  Label    `json:"label"`
	Choice string   `json:"choice,omitempty"`
	Kind   string   `json:"kind"`
	Why    string   `json:"why"`
	Count  int      `json:"count"`
	Paths  []string `json:"paths"`
	Bytes  int64    `json:"bytes"`
	Size   int64    `json:"size"`
	Files  int64    `json:"files"`
}

type Totals struct {
	Bytes  int64           `json:"bytes"`
	Size   int64           `json:"size"`
	Files  int64           `json:"files"`
	Labels map[Label]Tally `json:"labels"`
}

type Tally struct {
	Items int   `json:"items"`
	Bytes int64 `json:"bytes"`
	Files int64 `json:"files"`
}

// Choice is one line of the choices file: the user's decision for a path.
type Choice struct {
	Path      string `json:"path"`
	Choice    string `json:"choice"`
	Missing   bool   `json:"missing,omitempty"`
	Ignored   bool   `json:"ignored,omitempty"` // at or inside one of migration-machine's own folders
	automatic bool
}

// Problem is a place the scan could not look into.
type Problem struct {
	Path   string `json:"path"`
	Reason string `json:"reason"` // protected | no-permission | other-disk | too-deep | error
	Error  string `json:"error,omitempty"`
	Label  Label  `json:"label"`
}

const (
	maxPartPaths = 20
	maxProblems  = 500
	maxDepth     = 512
	choiceMove   = "move"
	choiceSkip   = "skip"
)

type scanOptions struct {
	home      string
	appDirs   []string
	caskrooms []string
	choices   string
	own       map[string]string // "install", "state", "data": migration-machine's own folders
	jobs      int
	progress  io.Writer
	every     time.Duration

	// Hooks, so tests can stand in for macOS.
	cloudDomain func(abs string) string // the File Provider domain of a folder, or ""
	uploads     func(string) (Uploads, error)
	sysInfo     func(home string) MacInfo
	pkgOf       func(app string) string // the installer package an app came from, or ""
}

type scanner struct {
	o        scanOptions
	rootDev  uint64
	realHome string // home with links resolved
	parts    *partIndex
	choiceAt map[string]string // choices for paths inside an item
	dropbox  map[string]bool   // folders the Dropbox app syncs, anywhere in home
	unitErrs []unitErr         // folders that could not be listed, recorded once labels are known
	own      map[string]*rule  // migration-machine's own folders inside home
	seenMu   sync.Mutex
	seen     map[[2]uint64]bool
	devMu    sync.Mutex
	devPaths []string
	helpers  chan struct{} // walks of big folders share idle workers
	probMu   sync.Mutex
	problems []Problem
	nprob    int
	ncopy    int
	files    atomic.Int64
	bytes    atomic.Int64
}

// unitErr is a folder listUnits could not (fully) list.
type unitErr struct {
	rel string
	err error
}

func buildMap(o scanOptions) (*Map, error) {
	home := filepath.Clean(o.home)
	// The home folder itself may be a link; nothing inside it is followed.
	fi, err := os.Stat(home)
	if err != nil {
		return nil, fatalf("cannot read the home folder %s: %v", home, err)
	}
	if !fi.IsDir() {
		return nil, refusef("%s is not a folder", home)
	}
	o.home = home
	if _, err := readDir(home); err != nil {
		return nil, fatalf("cannot list the home folder %s: %v", home, err)
	}
	if o.jobs < 1 {
		o.jobs = 8
	}
	s := &scanner{o: o, parts: newPartIndex(partRules), seen: map[[2]uint64]bool{}, choiceAt: map[string]string{}, own: map[string]*rule{},
		helpers: make(chan struct{}, 2*o.jobs)}
	if s.realHome, err = filepath.EvalSymlinks(home); err != nil {
		s.realHome = home
	}
	for k, d := range o.own {
		r := ownRules[k]
		if r == nil || d == "" {
			continue
		}
		// --data may be relative to where migrate was run.
		if d, err = filepath.Abs(d); err != nil {
			continue
		}
		// A git checkout of migration-machine may hold your own work: it moves like code.
		if _, err := os.Lstat(filepath.Join(d, ".git")); k == "install" && err == nil {
			continue
		}
		if rel, ok := s.relOf(d); ok && rel != "" {
			s.own[rel] = r
		}
	}
	s.rootDev = statOf(fi).dev
	s.dropbox = s.dropboxFolders()

	m := &Map{Schema: scanSchema, Tool: "mm-link " + version, Created: time.Now().UTC().Format(time.RFC3339), Home: home}
	if o.sysInfo != nil {
		m.Mac = o.sysInfo(home)
	}
	if m.Mac.User == "" {
		m.Mac.User = filepath.Base(home)
	}
	m.Choices, err = readChoices(o.choices, home)
	if err != nil {
		return nil, err
	}

	m.Items = s.listUnits("", home)
	s.classify(m.Items)
	icloud, other := false, len(s.dropbox) > 0
	for _, it := range m.Items {
		if it.Suggested != Cloud || it.Link != "" {
			continue
		}
		switch it.Rule {
		case "icloud-drive", "icloud-desktop-documents":
			icloud = true
		default:
			other = true
		}
	}
	m.Uploads = checkUploads(s.realHome, icloud, other, o.uploads)
	s.applyChoices(m.Items, m.Choices)
	// A folder that could not be listed counts as a problem only if it would be
	// copied, which is known now that rules and choices are applied.
	for _, u := range s.unitErrs {
		s.problem(u.rel, u.err, labelAt(u.rel, m.Items, m.Choices))
	}

	stop := s.startProgress()
	var wg sync.WaitGroup
	work := make(chan *Item)
	for i := 0; i < o.jobs; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for it := range work {
				s.measure(it)
			}
		}()
	}
	for _, it := range m.Items {
		work <- it
	}
	close(work)
	wg.Wait()
	stop()
	sort.Strings(s.devPaths)
	m.Developer = s.devPaths

	for _, it := range m.Items {
		it.finishParts()
	}
	sort.Slice(m.Items, func(i, j int) bool { return m.Items[i].Path < m.Items[j].Path })
	for _, it := range m.Items {
		m.Bookmarks = append(m.Bookmarks, it.bookmarks...)
		m.BrowserSettings = append(m.BrowserSettings, it.settings...)
		m.Dictionaries = append(m.Dictionaries, it.dictionaries...)
		if it.localDir {
			m.LocalFolders = append(m.LocalFolders, it.Path)
		}
	}
	m.Totals = totalsOf(m.Items)
	sort.Slice(m.Bookmarks, func(i, j int) bool { return m.Bookmarks[i].Path < m.Bookmarks[j].Path })
	sort.Slice(m.BrowserSettings, func(i, j int) bool { return m.BrowserSettings[i].Path < m.BrowserSettings[j].Path })
	sort.Slice(m.Dictionaries, func(i, j int) bool { return m.Dictionaries[i].Path < m.Dictionaries[j].Path })
	m.Apps = findApps(o, func(abs string) bool { return s.inCloud(abs, m.Items) }, func(abs string, err error) {
		// Inside the home folder, the walk has already reported it.
		if _, ok := s.relOf(abs); !ok {
			s.problem(abs, err, Move)
		}
	})
	m.AppData = appInventory(m.Items, m.Apps)
	for i := range m.Apps {
		a := &m.Apps[i]
		if rel, ok := s.relOf(a.Path); ok {
			if c := choiceAbove(rel, m.Choices); c != "" {
				a.Choice, a.Label = c, choiceLabel(c)
			}
		}
	}
	m.Problems, m.ProblemsTotal, m.ProblemsCopy = s.problems, s.nprob, s.ncopy
	sort.SliceStable(m.Problems, func(i, j int) bool { return m.Problems[i].Path < m.Problems[j].Path })
	return m, nil
}

// listUnits returns the items under the folder rel: one per child, except that the
// children of a container folder are listed in its place.
func (s *scanner) listUnits(rel, abs string) []*Item {
	ents, err := readDir(abs)
	if err != nil {
		s.unitErrs = append(s.unitErrs, unitErr{rel, err})
	}
	if err != nil && len(ents) == 0 {
		if rel == "" {
			return nil
		}
		return []*Item{{Path: rel, unreadable: true, Problems: 1}}
	}
	var out []*Item
	for _, e := range ents {
		crel := joinRel(rel, e.Name())
		if containers[crel] && e.IsDir() && !s.inDropbox(crel) && s.onHomeDisk(filepath.Join(abs, e.Name())) {
			// A container Dropbox syncs, or another disk mounted there, stays one
			// item and is not listed: the walk reports another disk as a problem.
			out = append(out, s.listUnits(crel, filepath.Join(abs, e.Name()))...)
			continue
		}
		out = append(out, &Item{Path: crel})
	}
	return out
}

// onHomeDisk reports whether the folder abs is on the same disk as the home folder.
func (s *scanner) onHomeDisk(abs string) bool {
	fi, err := os.Lstat(abs)
	return err == nil && statOf(fi).dev == s.rootDev
}

func joinRel(rel, name string) string {
	if rel == "" {
		return name
	}
	return rel + "/" + name
}

func (s *scanner) abs(rel string) string {
	if rel == "" {
		return s.o.home
	}
	return filepath.Join(s.o.home, filepath.FromSlash(rel))
}

// classify gives each item its rule, then the cases a pattern cannot decide: cloud
// folders an app no longer syncs, Desktop and Documents in iCloud, a Dropbox folder
// its app still syncs, and links.
func (s *scanner) classify(items []*Item) {
	icloudDesk, icloudDocs := s.icloudFolders()
	for _, it := range items {
		r := s.ownRule(it.Path)
		if r == nil {
			r = unitRule(it.Path)
		}
		if r == nil || r.Last {
			// The rules for folders found inside items also name items of their own,
			// such as ~/.venv or ~/Photos.photoslibrary.
			if p := s.itemPartRule(it.Path); p != nil {
				r, it.whole = p, true
			}
		}
		if r == nil {
			r = &rule{ID: "home-other", Label: Move, Kind: kindOther, Why: whyUnknown, Unknown: true}
		}
		it.Rule, it.Suggested, it.Kind, it.Why, it.Unknown = r.ID, r.Label, r.Kind, r.Why, r.Unknown
		it.Label = it.Suggested // also when it cannot be looked at below
		it.Measured = !r.NoWalk
		if it.unreadable {
			it.Rule, it.Kind, it.Measured, it.Unknown = "unreadable", kindOther, false, false
			it.Why = "could not be listed, so what is inside is not known"
		}
		fi, err := os.Lstat(s.abs(it.Path))
		if err != nil {
			continue
		}
		isLink := fi.Mode()&fs.ModeSymlink != 0
		switch {
		case isLink:
			// Links are settled once every item has its label (below).
		case r.ID == "cloud-storage":
			name := path.Base(it.Path)
			if d := s.cloudDomain(s.abs(it.Path)); d != "" {
				it.Why = providerName(name) + " manages this folder; check uploads in the app"
			} else {
				it.Suggested, it.Measured = Ask, true
				it.Why = "an old " + providerName(name) + " folder that no longer syncs: its files may exist only on this Mac"
			}
		case (it.Path == "Desktop" && icloudDesk) || (it.Path == "Documents" && icloudDocs):
			it.Suggested, it.Kind, it.Measured, it.Rule = Cloud, kindCloud, false, "icloud-desktop-documents"
			it.Why = "iCloud Drive manages " + it.Path + "; check uploads in Finder"
		case s.inDropbox(it.Path):
			it.Suggested, it.Measured, it.Rule = Cloud, false, "dropbox-live"
			it.Why = whyDropbox
		}
		it.Label = it.Suggested
	}
	for _, it := range items {
		fi, err := os.Lstat(s.abs(it.Path))
		if err == nil && fi.Mode()&fs.ModeSymlink != 0 {
			s.classifyLink(it, items)
		}
	}
}

// ownRule returns the rule for one of migration-machine's own folders at or above rel.
func (s *scanner) ownRule(rel string) *rule {
	for p, r := range s.own {
		if rel == p || strings.HasPrefix(rel, p+"/") {
			return r
		}
	}
	return nil
}

// itemPartRule returns the part rule that matches the item at rel itself, if any.
func (s *scanner) itemPartRule(rel string) *rule {
	fi, err := os.Lstat(s.abs(rel))
	if err != nil || fi.Mode()&fs.ModeSymlink != 0 {
		return nil
	}
	return s.parts.find(rel, path.Base(rel), !fi.IsDir(), s.exists)
}

// isOwn reports whether a rule is one of migration-machine's own folders. Choices
// never change those: the data folder is how the files travel, and the state folder
// holds this Mac's undo backups.
func isOwn(ruleID string) bool {
	for _, r := range ownRules {
		if r.ID == ruleID {
			return true
		}
	}
	return false
}

func (s *scanner) cloudDomain(abs string) string {
	if s.o.cloudDomain == nil {
		return ""
	}
	return s.o.cloudDomain(abs)
}

// classifyLink labels a link by where it points: into a cloud folder (OneDrive's
// "Known Folder Move" turns ~/Desktop into one), to another item, or out of home.
func (s *scanner) classifyLink(it *Item, items []*Item) {
	target, err := os.Readlink(s.abs(it.Path))
	if err != nil {
		return
	}
	it.Link = target
	it.Kind = kindOther
	if it.Path == "Desktop" || it.Path == "Documents" || it.Path == "Downloads" {
		it.Kind = kindFiles
	}
	t := target
	if !filepath.IsAbs(t) {
		t = filepath.Join(filepath.Dir(s.abs(it.Path)), t)
	}
	t = filepath.Clean(t)
	it.Rule, it.Unknown = "link", false
	rel, inside := relInside(s.o.home, t)
	if !inside {
		rel, inside = relInside(s.realHome, t)
	}
	if !inside {
		if strings.HasPrefix(t, "/Volumes/") {
			it.Suggested = Ask
			it.Why = "a link to " + t + ", on another disk: that disk is not scanned; copy what you need from it yourself, or skip it"
		} else {
			it.Suggested = Move
			it.Why = "a link to " + t + ", outside your home folder: only the link is moved"
		}
		it.Label = it.Suggested
		return
	}
	for _, o := range items {
		if o != it && (rel == o.Path || strings.HasPrefix(rel, o.Path+"/")) {
			if o.Suggested == Cloud {
				it.Suggested, it.Kind = Cloud, kindCloud
				it.Why = "a link into the cloud-managed folder " + o.Path
				it.Label = it.Suggested
				return
			}
			break
		}
	}
	it.Suggested = Move
	it.Why = "a link to ~/" + rel + ": the link is moved, and what it points to is listed on its own"
	it.Label = it.Suggested
}

// relInside returns p relative to root, and whether p is inside root.
func relInside(root, p string) (string, bool) {
	r, err := filepath.Rel(root, p)
	if err != nil || r == "." || r == ".." || strings.HasPrefix(r, "../") {
		return "", false
	}
	return filepath.ToSlash(r), true
}

var providers = []struct{ prefix, name string }{
	{"OneDrive", "OneDrive"}, {"GoogleDrive", "Google Drive"}, {"Dropbox", "Dropbox"},
	{"Box", "Box"}, {"iCloudDrive", "iCloud Drive"}, {"pCloud", "pCloud"}, {"Nextcloud", "Nextcloud"},
	{"ProtonDrive", "Proton Drive"}, {"Egnyte", "Egnyte"}, {"Synology", "Synology Drive"}, {"MEGA", "MEGA"},
}

// providerName turns "OneDrive-Personal" into "OneDrive (Personal)", and
// "GoogleDrive-me@x.com (17-09-2022)" into "Google Drive me@x.com (17-09-2022)".
func providerName(folder string) string {
	for _, p := range providers {
		if strings.HasPrefix(folder, p.prefix) {
			rest := strings.TrimLeft(strings.TrimPrefix(folder, p.prefix), "-")
			if rest == "" {
				return p.name
			}
			if strings.ContainsAny(rest, "()") {
				return p.name + " " + rest
			}
			return p.name + " (" + rest + ")"
		}
	}
	if i := strings.IndexByte(folder, '-'); i > 0 {
		return folder[:i] + " (" + folder[i+1:] + ")"
	}
	return folder
}

// icloudFolders reads Finder's settings for "Desktop and Documents Folders" in iCloud.
func (s *scanner) icloudFolders() (desktop, documents bool) {
	v, err := readPlistFile(s.abs("Library/Preferences/com.apple.finder.plist"))
	if err != nil {
		return false, false
	}
	desktop, _ = plistBool(v, "FXICloudDriveDesktop")
	documents, _ = plistBool(v, "FXICloudDriveDocuments")
	return desktop, documents
}

// dropboxFolders returns the folders in home the Dropbox app says it syncs.
func (s *scanner) dropboxFolders() map[string]bool {
	out := map[string]bool{}
	f, err := openRegular(s.abs(".dropbox/info.json"))
	if err != nil {
		return out
	}
	defer f.Close()
	var info map[string]struct {
		Path string `json:"path"`
	}
	if json.NewDecoder(io.LimitReader(f, 1<<20)).Decode(&info) != nil {
		return out
	}
	for _, a := range info {
		if rel, ok := s.relOf(a.Path); ok && rel != "" {
			out[rel] = true
		}
	}
	return out
}

// inDropbox reports whether rel is a folder Dropbox syncs, or inside one.
func (s *scanner) inDropbox(rel string) bool {
	for r := range s.dropbox {
		if rel == r || strings.HasPrefix(rel, r+"/") {
			return true
		}
	}
	return false
}

// inCloud reports whether abs is in a place a cloud service keeps, which the scan
// leaves unopened, also when a link leads there.
func (s *scanner) inCloud(abs string, items []*Item) bool {
	paths := []string{abs}
	if real, err := filepath.EvalSymlinks(abs); err == nil && real != abs {
		paths = append(paths, real)
	}
	for _, p := range paths {
		rel, ok := s.relOf(p)
		if !ok {
			continue
		}
		if s.inDropbox(rel) {
			return true
		}
		for _, it := range items {
			if it.Suggested == Cloud && (rel == it.Path || strings.HasPrefix(rel, it.Path+"/")) {
				return true
			}
		}
	}
	return false
}

// relOf returns abs relative to the home folder, as given or with links resolved.
func (s *scanner) relOf(abs string) (string, bool) {
	abs = filepath.Clean(abs)
	if rel, ok := relInside(s.o.home, abs); ok {
		return rel, true
	}
	if real, err := filepath.EvalSymlinks(abs); err == nil {
		return relInside(s.realHome, real)
	}
	return relInside(s.realHome, abs)
}

const whyDropbox = "Dropbox manages this folder; check uploads in Dropbox"

// labelAt returns the label of the item at rel, or else of the closest choice at or
// above rel, or else Move: for a folder that could not be listed, what is inside is
// not known, so it may need copying.
func labelAt(rel string, items []*Item, choices []Choice) Label {
	for _, it := range items {
		if it.Path == rel {
			return it.Label
		}
	}
	if c := choiceAbove(rel, choices); c != "" {
		return choiceLabel(c)
	}
	return Move
}

// applyChoices sets each item's label from the user's closest choice above or at it,
// and remembers choices for paths inside items, which the walk turns into parts.
func (s *scanner) applyChoices(items []*Item, choices []Choice) {
	for i := range choices {
		c := &choices[i]
		if _, err := os.Lstat(s.abs(c.Path)); err != nil {
			c.Missing = true
			continue
		}
		if s.ownRule(c.Path) != nil {
			c.Ignored = true
			continue
		}
		inside := false
		for _, it := range items {
			if strings.HasPrefix(c.Path, it.Path+"/") {
				inside = true
				break
			}
		}
		if inside {
			s.choiceAt[c.Path] = c.Choice
		}
	}
	for _, it := range items {
		if isOwn(it.Rule) {
			continue
		}
		best := ""
		for _, c := range choices {
			if !c.Missing && !c.Ignored && (it.Path == c.Path || strings.HasPrefix(it.Path, c.Path+"/")) && len(c.Path) >= len(best) {
				best, it.Choice = c.Path, c.Choice
			}
		}
		if it.Choice != "" {
			it.Label = choiceLabel(it.Choice)
		}
	}
}

// choiceAbove returns the closest choice at or above rel that applies, or "".
func choiceAbove(rel string, choices []Choice) string {
	best, out := -1, ""
	for _, c := range choices {
		if !c.Missing && !c.Ignored && (rel == c.Path || strings.HasPrefix(rel, c.Path+"/")) && len(c.Path) > best {
			best, out = len(c.Path), c.Choice
		}
	}
	return out
}

func choiceLabel(c string) Label {
	if c == choiceMove {
		return Move
	}
	return Leave
}

// readChoices reads the choices file. A missing file means no choices; a line that
// is not "move<TAB>path" or "skip<TAB>path" (path relative to home, no ..) is refused.
func readChoices(file, home string) ([]Choice, error) {
	if file == "" {
		return nil, nil
	}
	f, err := openRegular(file)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, fatalf("cannot read your choices (%s): %v", file, err)
	}
	defer f.Close()
	var out []Choice
	byPath := map[string]int{}
	const maxChoices = 4 << 20
	limited := &io.LimitedReader{R: f, N: maxChoices + 1}
	sc := bufio.NewScanner(limited)
	sc.Buffer(make([]byte, 64<<10), 64<<10)
	for n := 1; sc.Scan(); n++ {
		line := sc.Text()
		if strings.TrimSpace(line) == "" || strings.HasPrefix(line, "#") {
			continue
		}
		c, p, ok := strings.Cut(line, "\t")
		if !ok || (c != choiceMove && c != choiceSkip) || p == "" || strings.HasPrefix(p, "/") ||
			path.Clean(p) != p || p == "." || p == ".." || strings.HasPrefix(p, "../") {
			return nil, refusef("%s line %d is not \"move\" or \"skip\", a tab, and a path inside your home folder", file, n)
		}
		if i, dup := byPath[p]; dup {
			out[i].Choice = c
			continue
		}
		byPath[p] = len(out)
		out = append(out, Choice{Path: p, Choice: c})
	}
	if err := sc.Err(); err != nil {
		return nil, fatalf("cannot read your choices (%s): %v", file, err)
	}
	if limited.N == 0 {
		return nil, refusef("choices exceed 4 MiB; refusing to ignore later choices")
	}
	return out, nil
}

// measure walks one item, unless it must not be opened.
func (s *scanner) measure(it *Item) {
	if !it.Measured {
		return
	}
	abs := s.abs(it.Path)
	fi, err := os.Lstat(abs)
	if err != nil {
		if !errors.Is(err, fs.ErrNotExist) {
			it.trouble()
			s.problem(it.Path, err, it.Label)
		}
		return
	}
	st := statOf(fi)
	if !isOwn(it.Rule) && st.dev == s.rootDev {
		s.noteDeveloper(it.Path, fi)
	}
	if !fi.IsDir() {
		s.count(it, nil, st)
		return
	}
	if st.dev != s.rootDev {
		it.Measured = false
		s.problemReason(it.Path, "other-disk", "", it.Label)
		return
	}
	it.localDir = it.Suggested == Move && !isOwn(it.Rule) && localFolder(it.Path)
	it.appDir = !isOwn(it.Rule) && (strings.HasPrefix(it.Path, appSupport) || strings.HasPrefix(it.Path, appContainers))
	s.walk(it, abs, it.Path, nil, 0)
	it.wg.Wait()
	sort.Strings(it.assets)
}

func (it *Item) trouble() {
	it.mu.Lock()
	it.Problems++
	it.mu.Unlock()
}

func (it *Item) partsAllowed() bool {
	return it.Label == Move || it.Label == Ask || it.Label == Rebuild || it.Rule == "keychains"
}

// walk counts everything under the folder abs (rel inside home). cur is the part the
// files belong to, or nil for the item itself.
func (s *scanner) walk(it *Item, abs, rel string, cur *Part, depth int) {
	if depth > maxDepth {
		it.trouble()
		s.problemReason(rel, "too-deep", "", it.Label)
		return
	}
	ents, err := readDir(abs)
	if err != nil {
		it.trouble()
		s.problem(rel, err, labelOf(it, cur))
	}
	for _, e := range ents {
		name := e.Name()
		crel, cabs := rel+"/"+name, abs+string(filepath.Separator)+name
		fi, err := e.Info()
		if err != nil {
			if !errors.Is(err, fs.ErrNotExist) {
				it.trouble()
				s.problem(crel, err, labelOf(it, cur))
			}
			continue
		}
		dir := fi.IsDir()
		if dir && s.dropbox[crel] {
			// A folder Dropbox syncs is never opened, whatever the choices say.
			it.part(crel, "dropbox-live", Cloud, kindCloud, whyDropbox, "")
			continue
		}
		target := cur
		if r := s.own[crel]; r != nil {
			target = it.part(crel, r.ID, r.Label, r.Kind, r.Why, "")
		} else if (cur != nil && isOwn(cur.Rule)) || (cur == nil && isOwn(it.Rule)) {
			// Inside migration-machine's own folders, nothing else applies.
		} else if c, ok := s.choiceAt[crel]; ok {
			target = it.part(crel, "choice", choiceLabel(c), kindOf(it, cur), "your choice", c)
		} else if cur == nil && it.Choice == "" && !it.whole && it.partsAllowed() {
			// Inside a choice, the choice covers everything: rules do not apply.
			if r := s.parts.find(crel, name, !dir, s.exists); r != nil {
				target = it.part(crel, r.ID, r.Label, r.Kind, r.Why, "")
			}
		}
		st := statOf(fi)
		if it.Kind == kindBrowser && fi.Mode().IsRegular() && st.dev == s.rootDev &&
			(target == nil || !isOwn(target.Rule)) && !strings.ContainsAny(crel, "\t\r\n") {
			if browser, profile := bookmark(crel); browser != "" {
				it.mu.Lock()
				it.bookmarks = append(it.bookmarks, BookmarkFile{browser, profile, crel, fi.Size()})
				it.mu.Unlock()
			} else if browser, profile := browserSettings(crel); browser != "" {
				it.mu.Lock()
				it.settings = append(it.settings, BookmarkFile{browser, profile, crel, fi.Size()})
				it.mu.Unlock()
			} else if browser, profile := browserDictionary(crel); browser != "" {
				it.mu.Lock()
				it.dictionaries = append(it.dictionaries, BookmarkFile{browser, profile, crel, fi.Size()})
				it.mu.Unlock()
			}
		}
		if (it.Kind == kindAgents || it.Path == "Library/Developer" || strings.HasPrefix(it.Path, "Library/Application Support/")) &&
			depth <= 3 && st.dev == s.rootDev && !isOwn(it.Rule) && (target == nil || !isOwn(target.Rule)) {
			s.noteDeveloper(crel, fi)
		}
		if dir {
			if st.dev != s.rootDev {
				it.trouble()
				s.problemReason(crel, "other-disk", "", labelOf(it, target))
				continue
			}
			if it.appDir && (depth == 0 || depth == 3) && (target == nil || !isOwn(target.Rule)) && appAssetRoot(crel) == crel {
				it.mu.Lock()
				it.assets = append(it.assets, crel)
				it.mu.Unlock()
			}
			select {
			case s.helpers <- struct{}{}:
				it.wg.Add(1)
				go func(cabs, crel string, target *Part) {
					defer func() { <-s.helpers; it.wg.Done() }()
					s.walk(it, cabs, crel, target, depth+1)
				}(cabs, crel, target)
			default:
				s.walk(it, cabs, crel, target, depth+1)
			}
			continue
		}
		s.count(it, target, st)
	}
}

func labelOf(it *Item, p *Part) Label {
	if p != nil {
		return p.Label
	}
	return it.Label
}

func kindOf(it *Item, p *Part) string {
	if p != nil {
		return p.Kind
	}
	return it.Kind
}

func (s *scanner) exists(rel string) bool {
	_, err := os.Lstat(s.abs(rel))
	return err == nil
}

// part returns the part for a match at rel. Parts the user decides are one per path;
// the others are grouped by rule.
func (it *Item) part(rel, ruleID string, l Label, kind, why, choice string) *Part {
	key := ruleID
	if l == Ask || l == Cloud || ruleID == "choice" {
		key = ruleID + "\x00" + rel
	}
	it.mu.Lock()
	defer it.mu.Unlock()
	if it.parts == nil {
		it.parts = map[string]*Part{}
	}
	p := it.parts[key]
	if p == nil {
		p = &Part{Rule: ruleID, Label: l, Kind: kind, Why: why, Choice: choice}
		it.parts[key] = p
	}
	p.Count++
	if len(p.Paths) < maxPartPaths {
		p.Paths = append(p.Paths, rel)
	}
	return p
}

func (s *scanner) count(it *Item, p *Part, st fileStat) {
	if st.nlink > 1 && st.ok {
		id := [2]uint64{st.dev, st.ino}
		s.seenMu.Lock()
		dup := s.seen[id]
		s.seen[id] = true
		s.seenMu.Unlock()
		if dup {
			return
		}
	}
	it.mu.Lock()
	it.Bytes += st.blocks
	it.Size += st.size
	it.Files++
	if p != nil {
		p.Bytes += st.blocks
		p.Size += st.size
		p.Files++
	}
	it.mu.Unlock()
	s.files.Add(1)
	s.bytes.Add(st.blocks)
}

func (it *Item) finishParts() {
	for _, p := range it.parts {
		sort.Strings(p.Paths)
		it.Parts = append(it.Parts, p)
	}
	sort.Slice(it.Parts, func(i, j int) bool {
		if it.Parts[i].Bytes != it.Parts[j].Bytes {
			return it.Parts[i].Bytes > it.Parts[j].Bytes
		}
		return it.Parts[i].Paths[0] < it.Parts[j].Paths[0]
	})
	it.parts = nil
}

func totalsOf(items []*Item) Totals {
	t := Totals{Labels: map[Label]Tally{}}
	add := func(l Label, items int, b, f int64) {
		x := t.Labels[l]
		x.Items += items
		x.Bytes += b
		x.Files += f
		t.Labels[l] = x
	}
	for _, it := range items {
		t.Bytes += it.Bytes
		t.Size += it.Size
		t.Files += it.Files
		ob, of := it.Bytes, it.Files
		for _, p := range it.Parts {
			ob -= p.Bytes
			of -= p.Files
			add(p.Label, 0, p.Bytes, p.Files)
		}
		add(it.Label, 1, ob, of)
	}
	return t
}

func (s *scanner) problem(rel string, err error, l Label) {
	reason := "error"
	switch {
	case errors.Is(err, syscall.EPERM):
		reason = "protected"
	case errors.Is(err, fs.ErrPermission):
		reason = "no-permission"
	}
	msg := err.Error()
	var pe *fs.PathError
	if errors.As(err, &pe) {
		msg = pe.Err.Error()
	}
	s.problemReason(rel, reason, msg, l)
}

func (s *scanner) problemReason(rel, reason, msg string, l Label) {
	s.probMu.Lock()
	defer s.probMu.Unlock()
	s.nprob++
	if copied(l) {
		s.ncopy++
	}
	if len(s.problems) < maxProblems {
		s.problems = append(s.problems, Problem{Path: rel, Reason: reason, Error: msg, Label: l})
	}
}

// copied reports whether things with label l are copied to the new Mac (or may be).
func copied(l Label) bool { return l == Move || l == Ask }

// readDir lists a folder without sorting it (the map is sorted at the end). It
// opens without waiting, so a FIFO put in the folder's place cannot hang the scan.
func readDir(abs string) ([]fs.DirEntry, error) {
	f, err := os.OpenFile(abs, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return f.ReadDir(-1)
}

var errNotRegular = errors.New("not a regular file")

// openRegular opens path for reading only if it is a regular file. Anything else
// (a FIFO, a device) is refused before it is opened, and the file is opened without
// waiting and checked again, so one swapped in meanwhile cannot hang the scan.
func openRegular(path string) (*os.File, error) {
	if fi, err := os.Stat(path); err != nil {
		return nil, err
	} else if !fi.Mode().IsRegular() {
		return nil, &fs.PathError{Op: "open", Path: path, Err: errNotRegular}
	}
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	if fi, err := f.Stat(); err != nil || !fi.Mode().IsRegular() {
		f.Close()
		if err == nil {
			err = &fs.PathError{Op: "open", Path: path, Err: errNotRegular}
		}
		return nil, err
	}
	return f, nil
}

func (s *scanner) startProgress() func() {
	if s.o.progress == nil || s.o.every <= 0 {
		return func() {}
	}
	done := make(chan struct{})
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		t := time.NewTicker(s.o.every)
		defer t.Stop()
		for {
			select {
			case <-done:
				return
			case <-t.C:
				fmt.Fprintf(s.o.progress, "  Looked at %s files so far (%s)\n", groupDigits(s.files.Load()), humanBytes(s.bytes.Load()))
			}
		}
	}()
	return func() { close(done); wg.Wait() }
}

// groupDigits writes 1234567 as 1,234,567.
func groupDigits(n int64) string {
	s := fmt.Sprint(n)
	if n < 0 {
		return s
	}
	for i := len(s) - 3; i > 0; i -= 3 {
		s = s[:i] + "," + s[i:]
	}
	return s
}

// writeMapFile writes the map where only this user can read it, replacing the old
// one in a single step.
func writeMapFile(m *Map, file string) error {
	b, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(file), ".map-*.json")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	if err := tmp.Chmod(0o600); err != nil {
		tmp.Close()
		return err
	}
	if _, err := tmp.Write(append(b, '\n')); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), file)
}

// parseEnrollment reads `profiles status -type enrollment`: "MDM enrollment: Yes
// (User Approved)" and "MDM server: https://host/...".
func parseEnrollment(out string) (managed bool, server string) {
	sc := bufio.NewScanner(strings.NewReader(out))
	for sc.Scan() {
		k, v, ok := strings.Cut(sc.Text(), ":")
		if !ok {
			continue
		}
		v = strings.TrimSpace(v)
		switch strings.TrimSpace(k) {
		case "MDM enrollment":
			managed = strings.HasPrefix(v, "Yes")
		case "MDM server":
			if u, err := url.Parse(v); err == nil {
				server = u.Hostname()
			}
		}
	}
	return managed, server
}

func cmdScan(args []string, out, errw io.Writer) int {
	fs := flag.NewFlagSet("scan", flag.ContinueOnError)
	home := fs.String("home", "", "")
	outFile := fs.String("out", "", "")
	asJSON := fs.Bool("json", false, "")
	all := fs.Bool("all", false, "")
	top := fs.Int("top", 8, "")
	choices := fs.String("choices", "", "")
	apps := fs.String("apps", "", "")
	caskroom := fs.String("caskroom", "/opt/homebrew/Caskroom:/usr/local/Caskroom", "")
	command := fs.String("command", "migrate scan", "")
	ownInstall := fs.String("own-install", "", "")
	ownState := fs.String("own-state", "", "")
	ownData := fs.String("own-data", "", "")
	fail := func(err error) int {
		fmt.Fprintf(errw, "ERROR: %s\n", err)
		return exitCode(err)
	}
	if err := parseFlags(fs, args); err != nil {
		return fail(err)
	}
	if *home == "" {
		h, err := os.UserHomeDir()
		if err != nil {
			return fail(fatalf("cannot tell which folder is your home: %v", err))
		}
		*home = h
	}
	defaults := map[*string]string{ownInstall: ".migration-machine", ownState: ".migration-machine-state", ownData: "migration-data"}
	for f, d := range defaults {
		if *f == "" {
			*f = filepath.Join(*home, d)
		}
	}
	if *apps == "" {
		*apps = "/Applications:" + filepath.Join(*home, "Applications")
	}
	o := scanOptions{
		home: *home, appDirs: splitList(*apps), caskrooms: splitList(*caskroom), choices: *choices,
		own:      map[string]string{"install": *ownInstall, "state": *ownState, "data": *ownData},
		progress: errw, every: 5 * time.Second,
		cloudDomain: defaultCloudDomain, uploads: defaultUploads, sysInfo: defaultSysInfo, pkgOf: defaultPkgOf,
	}
	if !*asJSON {
		section(out, "Scanning this Mac (read-only)")
		info(out, "Only names and sizes are read: no file is changed, and cloud folders are not opened.")
		info(out, "macOS may ask whether this terminal may see your files or other apps' data.")
		info(out, "Allow it to get a complete map; the scan lists whatever it could not read.")
	}
	start := time.Now()
	m, err := buildMap(o)
	if err != nil {
		return fail(err)
	}
	m.Seconds = time.Since(start).Round(time.Second).Seconds()
	if *outFile != "" {
		if err := writeMapFile(m, *outFile); err != nil {
			return fail(fatalf("cannot save the map: %v", err))
		}
	}
	ro := reportOptions{all: *all, top: *top, command: *command, mapFile: *outFile}
	if abs, err := filepath.Abs(*outFile); err == nil && *outFile != "" {
		if rel, ok := relInside(m.Home, abs); ok {
			ro.mapFile = shellTilde(rel)
		}
	}
	if *asJSON {
		b, err := json.MarshalIndent(m, "", "  ")
		if err != nil {
			return fail(err)
		}
		fmt.Fprintf(out, "%s\n", b)
		return printReport(io.Discard, m, ro)
	}
	return printReport(out, m, ro)
}

func splitList(s string) []string {
	var out []string
	for _, p := range strings.Split(s, ":") {
		if p != "" {
			out = append(out, p)
		}
	}
	return out
}
