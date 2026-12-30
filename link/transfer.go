package main

import (
	"bufio"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"hash"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// What a data folder may hold, and what is sent: the same files SHA256SUMS covers
// (see lib/integrity.sh), plus SHA256SUMS itself.
var topDirs = []string{"payload", "manifest", "secrets"}

const (
	sumsName    = "SHA256SUMS"
	maxEntries  = 2000000
	maxFileSize = 1 << 40
	maxLinkLen  = 4096
	stateName   = "state.json"
	freeMargin  = 64 << 20
)

type entry struct {
	Path   string `json:"p"`
	Type   string `json:"t"` // "d" folder, "f" file, "l" link
	Mode   uint32 `json:"m"`
	Size   int64  `json:"s,omitempty"`
	SHA256 string `json:"h,omitempty"`
	MTime  int64  `json:"mt,omitempty"` // Unix nanoseconds
	Target string `json:"l,omitempty"`
}

type listMsg struct {
	Entries []entry `json:"entries"`
}

type listEnd struct {
	Fingerprint string `json:"fingerprint"`
	Entries     int    `json:"entries"`
}

type needItem struct {
	I   int   `json:"i"`
	Off int64 `json:"off"`
}

type needMsg struct {
	Need []needItem `json:"need"`
}

type fileMsg struct {
	I   int   `json:"i"`
	Off int64 `json:"off"`
}

type resultMsg struct {
	Files int   `json:"files"`
	Bytes int64 `json:"bytes"`
}

func isTop(p string) bool {
	for _, t := range topDirs {
		if p == t {
			return true
		}
	}
	return false
}

// skipped mirrors integrity_compute: Finder litter, an unfinished bundle copy, and
// names with a line break are not part of a data folder.
func skipped(p string, d fs.DirEntry) bool {
	if strings.ContainsAny(p, "\n") {
		return true
	}
	if d.Type().IsRegular() && (d.Name() == ".DS_Store" || d.Name() == ".capture-in-progress") {
		return true
	}
	return p == "secrets/secrets.dmg.new"
}

func sha256Hex(r io.Reader) (string, int64, error) {
	h := sha256.New()
	n, err := io.Copy(h, r)
	return hex.EncodeToString(h.Sum(nil)), n, err
}

func isHex64(s string) bool {
	if len(s) != 64 {
		return false
	}
	_, err := hex.DecodeString(s)
	return err == nil && strings.ToLower(s) == s
}

// ----------------------------------------------------------------------------
// Sender: list and hash the data folder.

type outbox struct {
	root        *os.Root
	entries     []entry
	fingerprint string
	files       int
	bytes       int64
}

// scanFolder lists what will be sent. It reads through os.Root, so nothing outside
// the data folder is ever read, even through a link.
func scanFolder(dir string) (*outbox, error) {
	root, err := os.OpenRoot(dir)
	if err != nil {
		return nil, refusef("cannot open the data folder %s: %v", dir, err)
	}
	if _, err := root.Lstat(".capture-in-progress"); err == nil {
		return nil, refusef("the capture in %s did not finish; run migrate capture again first", dir)
	}
	fi, err := root.Lstat(sumsName)
	if err != nil || !fi.Mode().IsRegular() {
		return nil, refusef("%s has no %s, so it cannot be checked on the new Mac; run migrate capture first", dir, sumsName)
	}
	ob := &outbox{root: root}
	for _, top := range topDirs {
		ti, err := root.Lstat(top)
		if errors.Is(err, fs.ErrNotExist) && top == "secrets" {
			continue
		}
		if err != nil || !ti.IsDir() {
			return nil, refusef("%s has no %s folder; is it a data folder made by migrate capture?", dir, top)
		}
		err = fs.WalkDir(root.FS(), top, func(p string, d fs.DirEntry, err error) error {
			if err != nil {
				return err
			}
			if skipped(p, d) {
				if d.IsDir() {
					return fs.SkipDir
				}
				return nil
			}
			e, err := ob.describe(p, d)
			if err != nil {
				return err
			}
			ob.add(e)
			return nil
		})
		if err != nil {
			if isFatal(err) {
				return nil, err
			}
			return nil, fatalf("could not read the data folder: %v", err)
		}
	}
	sums, err := ob.describeFile(sumsName)
	if err != nil {
		return nil, err
	}
	ob.add(sums)
	// The fingerprint `capture` prints is the SHA-256 of SHA256SUMS.
	ob.fingerprint = sums.SHA256
	return ob, nil
}

func (ob *outbox) add(e entry) {
	ob.entries = append(ob.entries, e)
	if e.Type == "f" {
		ob.files++
		ob.bytes += e.Size
	}
}

func (ob *outbox) describe(p string, d fs.DirEntry) (entry, error) {
	info, err := d.Info()
	if err != nil {
		return entry{}, err
	}
	switch {
	case d.Type()&fs.ModeSymlink != 0:
		target, err := ob.root.Readlink(p)
		if err != nil {
			return entry{}, err
		}
		return entry{Path: p, Type: "l", Target: target}, nil
	case d.IsDir():
		return entry{Path: p, Type: "d", Mode: uint32(info.Mode().Perm())}, nil
	case d.Type().IsRegular():
		return ob.describeFile(p)
	default:
		return entry{}, refusef("%s is not a file, folder or link, so it cannot be sent", p)
	}
}

func (ob *outbox) describeFile(p string) (entry, error) {
	f, err := ob.root.Open(p)
	if err != nil {
		return entry{}, fatalf("could not read %s: %v", p, err)
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() {
		return entry{}, fatalf("%s changed while the folder was being listed; run send again", p)
	}
	sum, n, err := sha256Hex(f)
	if err != nil {
		return entry{}, fatalf("could not read %s: %v", p, err)
	}
	if n != info.Size() {
		return entry{}, fatalf("%s changed while the folder was being listed; run send again", p)
	}
	return entry{Path: p, Type: "f", Mode: uint32(info.Mode().Perm()), Size: n, SHA256: sum, MTime: info.ModTime().UnixNano()}, nil
}

// ----------------------------------------------------------------------------
// Receiver: check that what the old Mac lists is a data folder and nothing more.

// checkPath accepts only clean, relative paths with no "." or ".." part.
func checkPath(p string) error {
	if p == "" || len(p) > 4096 || strings.ContainsAny(p, "\x00\n\r") {
		return fmt.Errorf("unsafe path %q", p)
	}
	if path.IsAbs(p) || path.Clean(p) != p {
		return fmt.Errorf("unsafe path %q", p)
	}
	for _, c := range strings.Split(p, "/") {
		if c == "" || c == "." || c == ".." {
			return fmt.Errorf("unsafe path %q", p)
		}
	}
	return nil
}

// validateEntries rejects anything that is not exactly a data folder: an unsafe path,
// a duplicate, something top-level other than payload/, manifest/, secrets/ and
// SHA256SUMS, or an entry whose parent is not a listed folder (so nothing can be
// placed inside a link).
func validateEntries(entries []entry) error {
	if len(entries) > maxEntries {
		return fatalf("the old Mac listed too many files (%d)", len(entries))
	}
	kind := make(map[string]string, len(entries))
	for _, e := range entries {
		if err := checkPath(e.Path); err != nil {
			return fatalf("the old Mac listed an %v; nothing was written", err)
		}
		if _, dup := kind[e.Path]; dup {
			return fatalf("the old Mac listed %s twice; nothing was written", e.Path)
		}
		if e.Mode&^0o777 != 0 {
			return fatalf("the old Mac listed odd permissions for %s; nothing was written", e.Path)
		}
		switch e.Type {
		case "d":
			if e.Size != 0 || e.SHA256 != "" || e.Target != "" {
				return fatalf("the old Mac listed a malformed folder %s", e.Path)
			}
		case "f":
			if e.Size < 0 || e.Size > maxFileSize || !isHex64(e.SHA256) || e.Target != "" {
				return fatalf("the old Mac listed a malformed file %s", e.Path)
			}
		case "l":
			if e.Target == "" || len(e.Target) > maxLinkLen || strings.ContainsAny(e.Target, "\x00") || e.Size != 0 || e.SHA256 != "" {
				return fatalf("the old Mac listed a malformed link %s", e.Path)
			}
		default:
			return fatalf("the old Mac listed %s with an unknown type", e.Path)
		}
		kind[e.Path] = e.Type
	}
	for _, e := range entries {
		parent := path.Dir(e.Path)
		if parent == "." {
			if (e.Type == "d" && isTop(e.Path)) || (e.Type == "f" && e.Path == sumsName) {
				continue
			}
			return fatalf("the old Mac listed %s, which does not belong in a data folder; nothing was written", e.Path)
		}
		if kind[parent] != "d" {
			return fatalf("the old Mac listed %s inside something that is not a listed folder; nothing was written", e.Path)
		}
	}
	if kind[sumsName] != "f" || kind["payload"] != "d" || kind["manifest"] != "d" {
		return fatalf("what the old Mac listed is not a complete data folder; nothing was written")
	}
	return nil
}

// ----------------------------------------------------------------------------
// Receiver: the staging folder.
//
// Everything arrives in TARGET.incoming/ next to the data folder:
//
//	tree/        the data folder as it is being built
//	parts/       files still arriving, named by a hash of their path
//	state.json   the fingerprint the parts belong to
//
// Only when every file is in and checked is tree/ renamed to TARGET, so the data
// folder never exists half-written. A stopped or failed transfer leaves .incoming
// in place, and the next receive into the same folder picks up from there.

type stage struct {
	target   string
	dir      string
	root     *os.Root
	fp       string
	verified map[string]string    // path -> sha256 of files checked by this process
	prefix   map[string]hash.Hash // path -> hash of the part already here, for parts being continued

	// --first and --early: files asked for before the rest, and the folder each is
	// copied to as soon as it is proven (see publishEarly).
	first     []string
	early     string
	published map[string]bool
}

type stageState struct {
	V           int    `json:"v"`
	Fingerprint string `json:"fingerprint"`
}

func incomingDir(target string) string { return target + ".incoming" }

func openStage(target string) (*stage, error) {
	target, err := filepath.Abs(target)
	if err != nil {
		return nil, refusef("bad data folder path: %v", err)
	}
	if fi, err := os.Lstat(target); err == nil {
		if !fi.IsDir() || !dirEmpty(target) {
			return nil, refusef("%s already exists. Move it away, or choose another folder with --data", target)
		}
	} else if !errors.Is(err, fs.ErrNotExist) {
		return nil, refusef("cannot check %s: %v", target, err)
	}
	if err := os.MkdirAll(filepath.Dir(target), 0o700); err != nil {
		return nil, refusef("cannot create %s: %v", filepath.Dir(target), err)
	}
	dir := incomingDir(target)
	if fi, err := os.Lstat(dir); err == nil {
		if !fi.IsDir() {
			return nil, refusef("%s is in the way; move it away and run receive again", dir)
		}
	} else if err := os.Mkdir(dir, 0o700); err != nil {
		return nil, refusef("cannot create %s: %v", dir, err)
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		return nil, refusef("cannot open %s: %v", dir, err)
	}
	s := &stage{target: target, dir: dir, root: root, verified: map[string]string{}, prefix: map[string]hash.Hash{}, published: map[string]bool{}}
	for _, d := range []string{"tree", "parts"} {
		if err := root.MkdirAll(d, 0o700); err != nil {
			return nil, refusef("cannot prepare %s: %v", dir, err)
		}
	}
	if b, err := root.ReadFile(stateName); err == nil {
		var st stageState
		if json.Unmarshal(b, &st) == nil && st.V == 1 {
			s.fp = st.Fingerprint
		}
	}
	// A finish that stopped half-way may have locked folders already; open them again.
	err = fs.WalkDir(root.FS(), "tree", func(p string, d fs.DirEntry, err error) error {
		if err == nil && d.IsDir() {
			if info, ierr := d.Info(); ierr == nil && info.Mode().Perm()&0o700 != 0o700 {
				return root.Chmod(p, info.Mode().Perm()|0o700)
			}
		}
		return err
	})
	if err != nil {
		return nil, refusef("cannot prepare %s: %v", dir, err)
	}
	return s, nil
}

func dirEmpty(dir string) bool {
	f, err := os.Open(dir)
	if err != nil {
		return false
	}
	defer f.Close()
	_, err = f.Readdirnames(1)
	return errors.Is(err, io.EOF)
}

func partName(p string) string {
	h := sha256.Sum256([]byte(p))
	return "parts/" + hex.EncodeToString(h[:]) + ".part"
}

func treePath(p string) string { return "tree/" + p }

// hashPrefix hashes the first n bytes of a part that is being continued.
var hashPrefix = func(r io.Reader, n int64) (hash.Hash, error) {
	h := sha256.New()
	if got, err := io.CopyN(h, r, n); err != nil || got != n {
		return nil, fmt.Errorf("could not read the first %d bytes", n)
	}
	return h, nil
}

func (s *stage) hashFile(p string) (string, int64, error) {
	f, err := s.root.Open(p)
	if err != nil {
		return "", 0, err
	}
	defer f.Close()
	return sha256Hex(f)
}

func (s *stage) writeState() error {
	b, _ := json.Marshal(stageState{V: 1, Fingerprint: s.fp})
	if err := s.root.WriteFile(stateName+".tmp", b, 0o600); err != nil {
		return err
	}
	return s.root.Rename(stateName+".tmp", stateName)
}

func entryType(m fs.FileMode) string {
	switch {
	case m&fs.ModeSymlink != 0:
		return "l"
	case m.IsDir():
		return "d"
	case m.IsRegular():
		return "f"
	}
	return "?"
}

// prune removes from tree/ whatever the list does not have, or has as another kind
// (left by an earlier, different capture), so the rest can be filled in safely.
func (s *stage) prune(entries []entry) error {
	kind := make(map[string]string, len(entries))
	for _, e := range entries {
		kind[treePath(e.Path)] = e.Type
	}
	return fs.WalkDir(s.root.FS(), "tree", func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if p == "tree" {
			return nil
		}
		if kind[p] == entryType(d.Type()) {
			return nil
		}
		if err := s.root.RemoveAll(p); err != nil {
			return err
		}
		if d.IsDir() {
			return fs.SkipDir
		}
		return nil
	})
}

// prepare works out which files still have to come, and from which offset. It also
// rereads what is already here (kept files and the start of parts), because the old
// Mac allows a long wait for this answer but only idleTimeout once it is sending.
func (s *stage) prepare(entries []entry, fp string) ([]needItem, int64, error) {
	clear(s.prefix)
	if s.fp != fp {
		// Parts of another capture cannot be continued.
		if err := s.root.RemoveAll("parts"); err != nil {
			return nil, 0, err
		}
		if err := s.root.Mkdir("parts", 0o700); err != nil {
			return nil, 0, err
		}
		s.fp = fp
		if err := s.writeState(); err != nil {
			return nil, 0, err
		}
	}
	if err := s.prune(entries); err != nil {
		return nil, 0, err
	}
	var need []needItem
	var bytes int64
	for i, e := range entries {
		if e.Type != "f" {
			continue
		}
		tp := treePath(e.Path)
		if fi, err := s.root.Lstat(tp); err == nil {
			if fi.Size() == e.Size {
				if s.verified[e.Path] == e.SHA256 {
					continue
				}
				if sum, _, err := s.hashFile(tp); err == nil && sum == e.SHA256 {
					s.verified[e.Path] = sum
					continue
				}
			}
			if err := s.root.Remove(tp); err != nil {
				return nil, 0, err
			}
		}
		off := int64(0)
		pn := partName(e.Path)
		if fi, err := s.root.Lstat(pn); err == nil {
			if fi.Mode().IsRegular() && fi.Size() <= e.Size {
				off = fi.Size()
			}
			if off > 0 {
				if h, err := s.hashPart(pn, off); err == nil {
					s.prefix[e.Path] = h
				} else {
					off = 0
				}
			}
			if off == 0 {
				if err := s.root.RemoveAll(pn); err != nil {
					return nil, 0, err
				}
			}
		}
		need = append(need, needItem{I: i, Off: off})
		bytes += e.Size - off
	}
	return need, bytes, nil
}

func sameFile(a, b string) error {
	return fatalf("%s and %s would be the same file on this Mac: its disk treats the two names as one (it does not tell upper and lower case apart). Rename one of them on the old Mac, then capture and send again", a, b)
}

// ignoresCase tells whether the disk under the staging folder treats names that
// differ only in upper and lower case as one, as macOS does unless told otherwise.
func (s *stage) ignoresCase() bool {
	const probe = "case-probe"
	_ = s.root.Remove(probe)
	if err := s.root.WriteFile(probe, nil, 0o600); err != nil {
		return false
	}
	defer s.root.Remove(probe)
	_, err := s.root.Lstat(strings.ToUpper(probe))
	return err == nil
}

// checkNames refuses, before anything is sent, a list holding two names that only
// differ in case when this disk cannot keep them apart: a case-sensitive old Mac can
// have both payload/Foo and payload/foo, and here one would replace the other.
func (s *stage) checkNames(entries []entry) error {
	if !s.ignoresCase() {
		return nil
	}
	seen := make(map[string]string, len(entries))
	for _, e := range entries {
		k := strings.ToLower(e.Path)
		if other, dup := seen[k]; dup {
			return sameFile(other, e.Path)
		}
		seen[k] = e.Path
	}
	return nil
}

// checkDistinct makes sure no two listed names lead to the same file in tree/, for
// any reason this disk may treat names as equal, before the folder is put in place.
func (s *stage) checkDistinct(entries []entry) error {
	seen := make(map[[2]uint64]int, len(entries))
	for i, e := range entries {
		fi, err := s.root.Lstat(treePath(e.Path))
		if err != nil {
			continue
		}
		id, ok := fileID(fi)
		if !ok {
			return nil
		}
		if j, dup := seen[id]; dup {
			return sameFile(entries[j].Path, e.Path)
		}
		seen[id] = i
	}
	return nil
}

func (s *stage) hashPart(pn string, n int64) (hash.Hash, error) {
	f, err := s.root.Open(pn)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return hashPrefix(f, n)
}

// ----------------------------------------------------------------------------
// Files needed early (migrate receive --install).
//
// The old Mac sends files in the order the new Mac asks for them, so the new Mac can
// ask for SHA256SUMS and the --first files before the rest without the old Mac
// knowing. Each --first file is copied to the --early folder once it is proven to
// be the old Mac's: it arrived matching its listed SHA-256, SHA256SUMS arrived
// matching the fingerprint, and SHA256SUMS lists the file with that same SHA-256.
// That is the check verify makes once everything is here, done for one file.

func (s *stage) isFirst(p string) bool {
	for _, f := range s.first {
		if f == p {
			return true
		}
	}
	return false
}

// order puts SHA256SUMS first, then the --first files in the order given, then the
// rest as listed.
func (s *stage) order(entries []entry, need []needItem) []needItem {
	if s.early == "" {
		return need
	}
	rank := map[string]int{sumsName: 0}
	for i, p := range s.first {
		if _, ok := rank[p]; !ok {
			rank[p] = i + 1
		}
	}
	sort.SliceStable(need, func(a, b int) bool {
		ra, oka := rank[entries[need[a].I].Path]
		rb, okb := rank[entries[need[b].I].Path]
		if oka != okb {
			return oka
		}
		return oka && ra < rb
	})
	return need
}

// publishEarly copies the --first files that are proven, and not copied yet, to the
// early folder. It returns the paths it copied.
func (s *stage) publishEarly(entries []entry) ([]string, error) {
	if s.early == "" || s.verified[sumsName] == "" || s.verified[sumsName] != s.fp {
		return nil, nil
	}
	want := map[string]string{}
	for _, e := range entries {
		if e.Type == "f" && s.isFirst(e.Path) && !s.published[e.Path] && s.verified[e.Path] == e.SHA256 {
			want[e.Path] = e.SHA256
		}
	}
	if len(want) == 0 {
		return nil, nil
	}
	listed, err := s.sumsLines(want)
	if err != nil {
		return nil, err
	}
	var done []string
	for _, p := range s.first {
		sum, ok := want[p]
		if !ok || listed[p] != sum {
			continue
		}
		if err := s.copyEarly(p, sum); err != nil {
			return done, err
		}
		s.published[p] = true
		done = append(done, p)
	}
	return done, nil
}

// sumsLines reads the SHA-256 that SHA256SUMS lists for each path in want. A path
// listed twice with different sums gets "", so it is never used early.
func (s *stage) sumsLines(want map[string]string) (map[string]string, error) {
	f, err := s.root.Open(treePath(sumsName))
	if err != nil {
		return nil, err
	}
	defer f.Close()
	got := map[string]string{}
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 64<<10), 1<<20)
	for sc.Scan() {
		line := sc.Text()
		if len(line) < 67 || line[64:66] != "  " || !isHex64(line[:64]) {
			continue
		}
		p := line[66:]
		if _, ok := want[p]; !ok {
			continue
		}
		if prev, dup := got[p]; dup && prev != line[:64] {
			got[p] = ""
			continue
		}
		got[p] = line[:64]
	}
	return got, sc.Err()
}

// copyEarly copies tree/P to the early folder, checking its SHA-256 again on the way,
// and renames it into place only when it is whole.
func (s *stage) copyEarly(p, sum string) error {
	src, err := s.root.Open(treePath(p))
	if err != nil {
		return err
	}
	defer src.Close()
	if err := os.MkdirAll(s.early, 0o700); err != nil {
		return err
	}
	dst, err := os.OpenRoot(s.early)
	if err != nil {
		return err
	}
	defer dst.Close()
	if err := dst.MkdirAll(path.Dir(p), 0o700); err != nil {
		return err
	}
	tmp := path.Join(path.Dir(p), ".early-"+path.Base(p))
	out, err := dst.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	h := sha256.New()
	_, err = io.Copy(io.MultiWriter(out, h), src)
	if cerr := out.Close(); err == nil {
		err = cerr
	}
	if err == nil && hex.EncodeToString(h.Sum(nil)) != sum {
		err = fmt.Errorf("it changed while it was copied")
	}
	if err != nil {
		_ = dst.Remove(tmp)
		return err
	}
	return dst.Rename(tmp, p)
}

// handOver publishes what it can, and says so. A failure only costs the head start:
// the shell then uses the file from the data folder once everything is checked.
func (s *stage) handOver(entries []entry, u *ui) {
	done, err := s.publishEarly(entries)
	for _, p := range done {
		u.say("%s is here and checked, so it can be used while the rest arrives.", p)
	}
	if err != nil {
		u.say("WARN: could not hand over the files needed early (%v); they are used once everything has arrived.", err)
		s.early = ""
	}
}

// receiveFile writes one file's data into its part, checks its SHA-256 and moves it
// into tree/. On a dropped connection the part stays, to be continued.
func (s *stage) receiveFile(ch *channel, e entry, off int64, prog *progress) error {
	pn := partName(e.Path)
	f, err := s.root.OpenFile(pn, os.O_RDWR|os.O_CREATE, 0o600)
	if err != nil {
		return fatalf("could not write %s: %v", e.Path, err)
	}
	closed := false
	defer func() {
		if !closed {
			f.Close()
		}
	}()
	h := sha256.New()
	if off > 0 {
		if h = s.prefix[e.Path]; h == nil {
			return fatalf("could not continue %s; run receive again", e.Path)
		}
		delete(s.prefix, e.Path)
	}
	if err := f.Truncate(off); err != nil {
		return fatalf("could not write %s: %v", e.Path, err)
	}
	if _, err := f.Seek(off, io.SeekStart); err != nil {
		return fatalf("could not write %s: %v", e.Path, err)
	}
	left := e.Size - off
	for {
		t, body, err := ch.recv()
		if err != nil {
			return err
		}
		switch t {
		case msgData:
			if int64(len(body)) > left {
				return fatalf("more data arrived for %s than its size; nothing of it was kept", e.Path)
			}
			if _, err := f.Write(body); err != nil {
				return fatalf("could not write %s: %v", e.Path, err)
			}
			h.Write(body)
			left -= int64(len(body))
			prog.add(len(body))
		case msgFileEnd:
			if left != 0 {
				return fatalf("%s arrived incomplete", e.Path)
			}
			closed = true
			if err := f.Close(); err != nil {
				return fatalf("could not write %s: %v", e.Path, err)
			}
			if hex.EncodeToString(h.Sum(nil)) != e.SHA256 {
				_ = s.root.Remove(pn)
				return fatalf("%s arrived different from the old Mac's copy, so it was not kept; run it again", e.Path)
			}
			tp := treePath(e.Path)
			if err := s.root.MkdirAll(path.Dir(tp), 0o700); err != nil {
				return fatalf("could not place %s: %v", e.Path, err)
			}
			// Nothing is at tp unless another listed name leads there too.
			if _, err := s.root.Lstat(tp); err == nil {
				return fatalf("%s would replace another file that arrived, because this Mac's disk treats the two names as one (it does not tell upper and lower case apart). Rename one of them on the old Mac, then capture and send again", e.Path)
			}
			if err := s.root.Rename(pn, tp); err != nil {
				return fatalf("could not place %s: %v", e.Path, err)
			}
			s.verified[e.Path] = e.SHA256
			return nil
		default:
			return fatalf("the old Mac sent something unexpected while sending %s", e.Path)
		}
	}
}

// finish adds folders and links, checks every file is there, gives files and then
// folders (deepest first) their listed permissions and times, and moves tree/ into
// place. Files kept from an earlier run get the metadata listed now, since a new
// capture can change it without changing a file's bytes.
func (s *stage) finish(entries []entry, fp string) error {
	var dirs, files []entry
	for _, e := range entries {
		tp := treePath(e.Path)
		switch e.Type {
		case "d":
			if err := s.root.MkdirAll(tp, 0o700); err != nil {
				return fatalf("could not create %s: %v", e.Path, err)
			}
			dirs = append(dirs, e)
		case "f":
			files = append(files, e)
		case "l":
			if fi, err := s.root.Lstat(tp); err == nil {
				if fi.Mode()&fs.ModeSymlink != 0 {
					if t, err := s.root.Readlink(tp); err == nil && t == e.Target {
						continue
					}
				}
				if err := s.root.RemoveAll(tp); err != nil {
					return fatalf("could not replace %s: %v", e.Path, err)
				}
			}
			if err := s.root.Symlink(e.Target, tp); err != nil {
				return fatalf("could not create the link %s: %v", e.Path, err)
			}
		}
	}
	if err := s.checkDistinct(entries); err != nil {
		return err
	}
	for _, e := range files {
		fi, err := s.root.Lstat(treePath(e.Path))
		if err != nil || !fi.Mode().IsRegular() || fi.Size() != e.Size || s.verified[e.Path] != e.SHA256 {
			return fatalf("%s is missing after the transfer; run it again", e.Path)
		}
	}
	if sum, _, err := s.hashFile(treePath(sumsName)); err != nil || sum != fp {
		return fatalf("%s does not match the fingerprint the old Mac sent; nothing was kept", sumsName)
	}
	for _, f := range files {
		tp := treePath(f.Path)
		if err := s.root.Chmod(tp, fs.FileMode(f.Mode)); err != nil {
			return fatalf("could not set the permissions of %s: %v", f.Path, err)
		}
		mt := time.Unix(0, f.MTime)
		_ = s.root.Chtimes(tp, mt, mt)
	}
	sort.SliceStable(dirs, func(i, j int) bool {
		return strings.Count(dirs[i].Path, "/") > strings.Count(dirs[j].Path, "/")
	})
	for _, d := range dirs {
		if err := s.root.Chmod(treePath(d.Path), fs.FileMode(d.Mode)); err != nil {
			return fatalf("could not set the permissions of %s: %v", d.Path, err)
		}
	}
	if err := s.root.Chmod("tree", 0o700); err != nil {
		return fatalf("could not set the permissions of the data folder: %v", err)
	}
	_ = s.root.Close()
	if err := os.Rename(filepath.Join(s.dir, "tree"), s.target); err != nil {
		return fatalf("could not move the data folder into place: %v", err)
	}
	_ = os.RemoveAll(s.dir)
	return nil
}

// ----------------------------------------------------------------------------
// One connection's worth of transfer. Both sides start over from the list after a
// reconnect; the receiver's staging folder makes that cheap.

func runSend(ch *channel, ob *outbox, u *ui, sentAll *bool) (*resultMsg, error) {
	ch.idle = idleTimeout
	var batch []entry
	size := 0
	flush := func() error {
		if len(batch) == 0 {
			return nil
		}
		err := ch.sendJSON(msgList, listMsg{Entries: batch})
		batch, size = nil, 0
		return err
	}
	for _, e := range ob.entries {
		batch = append(batch, e)
		size += len(e.Path) + len(e.Target) + 160
		if size > 512<<10 {
			if err := flush(); err != nil {
				return nil, err
			}
		}
	}
	if err := flush(); err != nil {
		return nil, err
	}
	if err := ch.sendJSON(msgListEnd, listEnd{Fingerprint: ob.fingerprint, Entries: len(ob.entries)}); err != nil {
		return nil, err
	}

	var need []needItem
	seen := map[int]bool{}
	// The new Mac may first have to check files it already has.
	ch.idle = 30 * time.Minute
	for done := false; !done; {
		t, body, err := ch.recv()
		if err != nil {
			return nil, err
		}
		switch t {
		case msgNeed:
			var nm needMsg
			if json.Unmarshal(body, &nm) != nil {
				return nil, fatalf("the new Mac sent a message that could not be read")
			}
			for _, n := range nm.Need {
				if n.I < 0 || n.I >= len(ob.entries) || seen[n.I] || ob.entries[n.I].Type != "f" || n.Off < 0 || n.Off > ob.entries[n.I].Size {
					return nil, fatalf("the new Mac asked for something that was not offered")
				}
				seen[n.I] = true
				need = append(need, n)
			}
		case msgNeedEnd:
			done = true
		default:
			return nil, fatalf("the new Mac sent something unexpected")
		}
	}
	ch.idle = idleTimeout

	// From here the new Mac only answers once, at the end. Read that answer in the
	// background, so that if it stops early (say its disk is full) this side hears
	// why at once instead of seeing a broken connection.
	next := make(chan received, 1)
	go func() {
		t, body, err := ch.recvBy(time.Time{})
		if err != nil && isFatal(err) {
			ch.conn.Close()
		}
		next <- received{t, body, err}
	}()

	var total int64
	for _, n := range need {
		total += ob.entries[n.I].Size - n.Off
	}
	if len(need) == 0 {
		u.say("The new Mac already has every file.")
	} else {
		u.say("Sending %d file(s), %s.", len(need), humanBytes(total))
	}
	prog := newProgress(u, "Sent", total)
	for _, n := range need {
		if err := sendFile(ch, ob, n, prog); err != nil {
			return nil, preferPeer(err, next)
		}
	}
	if err := ch.send(msgDone, nil); err != nil {
		return nil, preferPeer(err, next)
	}
	*sentAll = true
	if len(need) > 0 {
		prog.finish()
	}
	u.say("Waiting for the new Mac to check everything...")
	select {
	case r := <-next:
		if r.err != nil {
			return nil, r.err
		}
		var res resultMsg
		if r.t != msgResult || json.Unmarshal(r.body, &res) != nil {
			return nil, fatalf("the new Mac sent something unexpected")
		}
		return &res, nil
	case <-time.After(idleTimeout):
		ch.conn.Close()
		return nil, errors.New("the new Mac did not answer")
	}
}

type received struct {
	t    byte
	body []byte
	err  error
}

// preferPeer explains a failed write with the other side's reason, when it sent one.
func preferPeer(err error, next <-chan received) error {
	if isFatal(err) {
		return err
	}
	select {
	case r := <-next:
		if r.err != nil && isFatal(r.err) {
			return r.err
		}
	case <-time.After(time.Second):
	}
	return err
}

func sendFile(ch *channel, ob *outbox, n needItem, prog *progress) error {
	e := ob.entries[n.I]
	f, err := ob.root.Open(e.Path)
	if err != nil {
		return fatalf("could not read %s: %v", e.Path, err)
	}
	defer f.Close()
	if info, err := f.Stat(); err != nil || !info.Mode().IsRegular() || info.Size() != e.Size {
		return fatalf("%s changed after it was listed; run send again", e.Path)
	}
	if _, err := f.Seek(n.Off, io.SeekStart); err != nil {
		return fatalf("could not read %s: %v", e.Path, err)
	}
	if err := ch.sendJSON(msgFile, fileMsg{I: n.I, Off: n.Off}); err != nil {
		return err
	}
	buf := make([]byte, chunkSize)
	for left := e.Size - n.Off; left > 0; {
		want := int64(len(buf))
		if left < want {
			want = left
		}
		got, err := io.ReadFull(f, buf[:want])
		if err != nil {
			return fatalf("%s changed while it was being sent; run send again", e.Path)
		}
		if err := ch.send(msgData, buf[:got]); err != nil {
			return err
		}
		left -= int64(got)
		prog.add(got)
	}
	return ch.send(msgFileEnd, nil)
}

func runReceive(ch *channel, s *stage, u *ui) (*resultMsg, error) {
	ch.idle = idleTimeout
	var entries []entry
	var end listEnd
	for done := false; !done; {
		t, body, err := ch.recv()
		if err != nil {
			return nil, err
		}
		switch t {
		case msgList:
			var m listMsg
			if json.Unmarshal(body, &m) != nil {
				return nil, fatalf("the old Mac sent a message that could not be read")
			}
			if len(entries)+len(m.Entries) > maxEntries {
				return nil, fatalf("the old Mac listed too many files")
			}
			entries = append(entries, m.Entries...)
		case msgListEnd:
			if json.Unmarshal(body, &end) != nil {
				return nil, fatalf("the old Mac sent a message that could not be read")
			}
			done = true
		default:
			return nil, fatalf("the old Mac sent something unexpected")
		}
	}
	if end.Entries != len(entries) {
		return nil, fatalf("the list from the old Mac is incomplete")
	}
	if err := validateEntries(entries); err != nil {
		return nil, err
	}
	if !isHex64(end.Fingerprint) {
		return nil, fatalf("the old Mac sent a malformed fingerprint")
	}
	if err := s.checkNames(entries); err != nil {
		return nil, err
	}
	files := 0
	var total int64
	for _, e := range entries {
		if e.Type == "f" {
			files++
			total += e.Size
		}
		if e.Path == sumsName && e.SHA256 != end.Fingerprint {
			return nil, fatalf("the old Mac's %s does not match its fingerprint", sumsName)
		}
	}

	need, bytes, err := s.prepare(entries, end.Fingerprint)
	if err != nil {
		return nil, fatalf("could not prepare %s: %v", s.dir, err)
	}
	need = s.order(entries, need)
	// After a stop, the files needed early may already be here.
	s.handOver(entries, u)
	if free, ok := freeBytes(s.dir); ok && bytes+freeMargin > free {
		return nil, refusef("this Mac needs %s free for the data folder but has %s; free some space and run it again", humanBytes(bytes+freeMargin), humanBytes(free))
	}
	for i := 0; i < len(need); i += 20000 {
		j := min(i+20000, len(need))
		if err := ch.sendJSON(msgNeed, needMsg{Need: need[i:j]}); err != nil {
			return nil, err
		}
	}
	if err := ch.send(msgNeedEnd, nil); err != nil {
		return nil, err
	}
	if len(need) == 0 {
		u.say("Every file is already here.")
	} else if bytes < total {
		u.say("Continuing: %s of %s still to come, in %d of %d file(s).", humanBytes(bytes), humanBytes(total), len(need), files)
	} else {
		u.say("Receiving %d file(s), %s.", files, humanBytes(bytes))
	}

	pending := make(map[int]int64, len(need))
	for _, n := range need {
		pending[n.I] = n.Off
	}
	prog := newProgress(u, "Received", bytes)
	for {
		t, body, err := ch.recv()
		if err != nil {
			return nil, err
		}
		switch t {
		case msgFile:
			var fm fileMsg
			if json.Unmarshal(body, &fm) != nil {
				return nil, fatalf("the old Mac sent a message that could not be read")
			}
			off, ok := pending[fm.I]
			if !ok || off != fm.Off {
				return nil, fatalf("the old Mac sent a file that was not asked for")
			}
			if err := s.receiveFile(ch, entries[fm.I], off, prog); err != nil {
				return nil, err
			}
			delete(pending, fm.I)
			if p := entries[fm.I].Path; s.early != "" && (p == sumsName || s.isFirst(p)) {
				s.handOver(entries, u)
			}
		case msgDone:
			if len(pending) != 0 {
				return nil, fatalf("the old Mac stopped before sending everything")
			}
			if len(need) > 0 {
				prog.finish()
			}
			if err := s.finish(entries, end.Fingerprint); err != nil {
				return nil, err
			}
			res := &resultMsg{Files: files, Bytes: total}
			_ = ch.sendJSON(msgResult, res)
			return res, nil
		default:
			return nil, fatalf("the old Mac sent something unexpected")
		}
	}
}
