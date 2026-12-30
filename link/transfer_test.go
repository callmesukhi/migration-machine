package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"hash"
	"io"
	"io/fs"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

func randomData(n int) []byte {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return b
}

// makeData builds a small data folder like `migrate capture` would.
func makeData(t *testing.T) string {
	t.Helper()
	dir := filepath.Join(t.TempDir(), "migration-data")
	files := map[string][]byte{
		"payload/a.txt":                   []byte("first file\n"),
		"payload/big.bin":                 randomData(1536 << 10),
		"payload/empty":                   nil,
		"payload/home/.zshrc":             []byte("export EDITOR=vim\n"),
		"payload/home/.config/git/config": []byte("[user]\n\tname = Ada\n"),
		"payload/ro/inside":               []byte("in a read-only folder\n"),
		"payload/.DS_Store":               []byte("finder litter, not sent"),
		"manifest/brew.txt":               []byte("jq\nripgrep\n"),
		"secrets/secrets.dmg":             randomData(300 << 10),
		"SHA256SUMS":                      []byte("not checked by mm-link, only hashed\n"),
	}
	for p, b := range files {
		full := filepath.Join(dir, p)
		if err := os.MkdirAll(filepath.Dir(full), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, b, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	must(t, os.Chmod(filepath.Join(dir, "payload/home/.zshrc"), 0o644))
	must(t, os.Chmod(filepath.Join(dir, "payload/a.txt"), 0o755))
	must(t, os.MkdirAll(filepath.Join(dir, "payload/empty-dir"), 0o750))
	must(t, os.Symlink(".config/vim/vimrc", filepath.Join(dir, "payload/home/.vimrc")))
	must(t, os.Symlink("/etc/hosts", filepath.Join(dir, "payload/home/abs-link")))
	old := time.Date(2021, 3, 4, 5, 6, 7, 891011000, time.UTC)
	must(t, os.Chtimes(filepath.Join(dir, "payload/home/.zshrc"), old, old))
	must(t, os.Chmod(filepath.Join(dir, "payload/ro"), 0o500))
	t.Cleanup(func() { unlock(dir) })
	return dir
}

func unlock(dir string) {
	_ = filepath.WalkDir(dir, func(p string, d fs.DirEntry, err error) error {
		if err == nil && d.IsDir() {
			_ = os.Chmod(p, 0o700)
		}
		return nil
	})
}

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

// snapshot describes every entry under dir that a transfer must reproduce.
func snapshot(t *testing.T, dir string) map[string]string {
	t.Helper()
	out := map[string]string{}
	err := filepath.WalkDir(dir, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(dir, p)
		if rel == "." || d.Name() == ".DS_Store" {
			return nil
		}
		info, err := os.Lstat(p)
		if err != nil {
			return err
		}
		switch {
		case info.Mode()&fs.ModeSymlink != 0:
			target, _ := os.Readlink(p)
			out[rel] = "link " + target
		case info.IsDir():
			out[rel] = fmt.Sprintf("dir %o", info.Mode().Perm())
		default:
			b, _ := os.ReadFile(p)
			sum := sha256.Sum256(b)
			out[rel] = fmt.Sprintf("file %o %d %s %d", info.Mode().Perm(), len(b), hex.EncodeToString(sum[:8]), info.ModTime().UnixNano())
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return out
}

func sameTree(t *testing.T, src, dst string) {
	t.Helper()
	a, b := snapshot(t, src), snapshot(t, dst)
	for k, v := range a {
		if b[k] != v {
			t.Errorf("%s: sent %q, received %q", k, v, b[k])
		}
	}
	for k, v := range b {
		if _, ok := a[k]; !ok {
			t.Errorf("%s arrived but was not sent (%q)", k, v)
		}
	}
}

// watch collects one side's output and reports the code it shows.
type watch struct {
	mu   sync.Mutex
	buf  bytes.Buffer
	code chan string
	sent bool
}

var codeLine = regexp.MustCompile(`type this code:\s+(\d{3} \d{3})`)

func newWatch() *watch { return &watch{code: make(chan string, 1)} }

func (w *watch) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.buf.Write(p)
	if !w.sent {
		if m := codeLine.FindStringSubmatch(w.buf.String()); m != nil {
			w.sent = true
			w.code <- m[1]
		}
	}
	return len(p), nil
}

func (w *watch) String() string {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.buf.String()
}

type outcome struct {
	recvErr, sendErr error
	recvOut, sendOut string
}

type plan struct {
	recv      func(*recvOpts)
	send      func(*sendOpts)
	typeCodes func(recvCode, sendCode string, toReceiver, toSender io.Writer)
}

// transfer runs receive and send against each other on this machine, typing the
// codes the way two people would.
func transfer(t *testing.T, src, dst string, pl plan) outcome {
	t.Helper()
	portFile := filepath.Join(t.TempDir(), "port")
	rin, rinW := io.Pipe()
	sin, sinW := io.Pipe()
	defer rinW.Close()
	defer sinW.Close()
	rw, sw := newWatch(), newWatch()
	ro := recvOpts{dir: dst, name: "New Mac", bind: "127.0.0.1", noBonjour: true, wait: 20 * time.Second, reconnect: 10 * time.Second, portFile: portFile}
	if pl.recv != nil {
		pl.recv(&ro)
	}
	var res outcome
	rdone, sdone := make(chan struct{}), make(chan struct{})
	go func() {
		res.recvErr = doReceive(ro, newUI(rin, rw), io.Discard)
		close(rdone)
	}()
	port := ""
	for i := 0; i < 500 && port == ""; i++ {
		if b, err := os.ReadFile(portFile); err == nil {
			port = strings.TrimSpace(string(b))
		} else {
			select {
			case <-rdone:
				res.recvOut = rw.String()
				return res
			case <-time.After(10 * time.Millisecond):
			}
		}
	}
	if port == "" {
		t.Fatal("the receiver never listened")
	}
	so := sendOpts{dir: src, to: "127.0.0.1:" + port, name: "Old Mac", wait: 5 * time.Second, reconnect: 10 * time.Second}
	if pl.send != nil {
		pl.send(&so)
	}
	go func() {
		res.sendErr = doSend(so, newUI(sin, sw))
		close(sdone)
	}()
	go func() {
		var rc, sc string
		for rc == "" || sc == "" {
			select {
			case rc = <-rw.code:
			case sc = <-sw.code:
			case <-rdone:
				return
			case <-sdone:
				return
			}
		}
		if pl.typeCodes != nil {
			pl.typeCodes(rc, sc, rinW, sinW)
			return
		}
		fmt.Fprintln(rinW, sc)
		fmt.Fprintln(sinW, rc)
	}()
	for _, d := range []chan struct{}{rdone, sdone} {
		select {
		case <-d:
		case <-time.After(90 * time.Second):
			t.Fatalf("transfer hung.\nreceiver:\n%s\nsender:\n%s", rw.String(), sw.String())
		}
	}
	res.recvOut, res.sendOut = rw.String(), sw.String()
	return res
}

func (r outcome) dump() string {
	return fmt.Sprintf("receiver (%v):\n%s\nsender (%v):\n%s", r.recvErr, r.recvOut, r.sendErr, r.sendOut)
}

func TestTransferEndToEnd(t *testing.T) {
	src := makeData(t)
	dst := filepath.Join(t.TempDir(), "new-home", "migration-data")
	fpOut := filepath.Join(t.TempDir(), "fp")
	ob, err := scanFolder(src)
	must(t, err)
	ob.root.Close()

	r := transfer(t, src, dst, plan{
		recv: func(o *recvOpts) { o.fpOut = fpOut },
		send: func(o *sendOpts) { o.fingerprint = ob.fingerprint[:12] },
	})
	if r.recvErr != nil || r.sendErr != nil {
		t.Fatal(r.dump())
	}
	t.Cleanup(func() { unlock(dst) })
	sameTree(t, src, dst)
	if fi, err := os.Stat(dst); err != nil || fi.Mode().Perm() != 0o700 {
		t.Errorf("the data folder should be private (0700): %v %v", fi.Mode().Perm(), err)
	}
	if _, err := os.Lstat(incomingDir(dst)); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("the staging folder was left behind: %v", err)
	}
	if b, _ := os.ReadFile(fpOut); strings.TrimSpace(string(b)) != ob.fingerprint {
		t.Errorf("fingerprint written as %q, want %q", b, ob.fingerprint)
	}
	for _, want := range []string{"Paired with Old Mac", "Done: received 9 file(s)"} {
		if !strings.Contains(r.recvOut, want) {
			t.Errorf("receiver output lacks %q:\n%s", want, r.recvOut)
		}
	}
	if !strings.Contains(r.sendOut, "Done: the new Mac has all 9 file(s)") {
		t.Errorf("sender output lacks the result:\n%s", r.sendOut)
	}
}

func TestWrongCodeSendsNothing(t *testing.T) {
	src := makeData(t)
	dst := filepath.Join(t.TempDir(), "migration-data")
	r := transfer(t, src, dst, plan{
		typeCodes: func(rc, sc string, toReceiver, toSender io.Writer) {
			wrong := fmt.Sprintf("%03d %s", (atoi(rc[:3])+1)%1000, rc[4:])
			for i := 0; i < maxCodeTries; i++ {
				fmt.Fprintln(toSender, wrong)
			}
		},
	})
	if r.sendErr == nil || r.recvErr == nil {
		t.Fatalf("a wrong code did not stop both sides.\n%s", r.dump())
	}
	if !strings.Contains(r.recvErr.Error(), "did not match") {
		t.Errorf("the new Mac was not told why: %v", r.recvErr)
	}
	for _, p := range []string{dst, incomingDir(dst)} {
		if _, err := os.Lstat(p); !errors.Is(err, fs.ErrNotExist) {
			t.Errorf("%s was created although pairing failed", p)
		}
	}
	if strings.Count(r.sendOut, "That is not the code") != maxCodeTries-1 {
		t.Errorf("expected %d retries:\n%s", maxCodeTries-1, r.sendOut)
	}
}

func atoi(s string) int {
	n := 0
	for _, c := range s {
		n = n*10 + int(c-'0')
	}
	return n
}

func TestExistingTargetIsRefused(t *testing.T) {
	dst := filepath.Join(t.TempDir(), "migration-data")
	must(t, os.MkdirAll(dst, 0o700))
	must(t, os.WriteFile(filepath.Join(dst, "keep"), []byte("x"), 0o600))
	err := doReceive(recvOpts{dir: dst, noBonjour: true, bind: "127.0.0.1", wait: time.Second}, newUI(strings.NewReader(""), io.Discard), io.Discard)
	if err == nil || exitCode(err) != 2 || !strings.Contains(err.Error(), "already exists") {
		t.Fatalf("an existing data folder was not refused: %v", err)
	}

	// An empty folder is fine to fill.
	empty := filepath.Join(t.TempDir(), "empty")
	must(t, os.Mkdir(empty, 0o700))
	if _, err := checkTarget(empty); err != nil {
		t.Fatalf("an empty folder was refused: %v", err)
	}
}

func TestScanRefusesIncompleteFolders(t *testing.T) {
	cases := map[string]func(dir string){
		"capture did not finish": func(dir string) {
			must(t, os.WriteFile(filepath.Join(dir, ".capture-in-progress"), nil, 0o600))
		},
		"no SHA256SUMS": func(dir string) {
			must(t, os.Remove(filepath.Join(dir, "SHA256SUMS")))
		},
		"no manifest folder": func(dir string) {
			must(t, os.RemoveAll(filepath.Join(dir, "manifest")))
		},
		"a named pipe": func(dir string) {
			must(t, syscall.Mkfifo(filepath.Join(dir, "payload/pipe"), 0o600))
		},
	}
	for name, breakIt := range cases {
		t.Run(name, func(t *testing.T) {
			dir := makeData(t)
			breakIt(dir)
			if _, err := scanFolder(dir); err == nil || exitCode(err) != 2 {
				t.Fatalf("not refused: %v", err)
			}
		})
	}
	dir := makeData(t)
	must(t, os.RemoveAll(filepath.Join(dir, "secrets")))
	if _, err := scanFolder(dir); err != nil {
		t.Fatalf("a data folder without secrets/ was refused: %v", err)
	}
}

func TestScanMatchesIntegrityRules(t *testing.T) {
	dir := makeData(t)
	must(t, os.WriteFile(filepath.Join(dir, "secrets/secrets.dmg.new"), []byte("half"), 0o600))
	ob, err := scanFolder(dir)
	must(t, err)
	defer ob.root.Close()
	sums, _ := os.ReadFile(filepath.Join(dir, "SHA256SUMS"))
	h := sha256.Sum256(sums)
	if ob.fingerprint != hex.EncodeToString(h[:]) {
		t.Fatal("the fingerprint is not the SHA-256 of SHA256SUMS")
	}
	for _, e := range ob.entries {
		if strings.HasSuffix(e.Path, ".DS_Store") || e.Path == "secrets/secrets.dmg.new" {
			t.Errorf("%s should not be sent", e.Path)
		}
	}
	if err := validateEntries(ob.entries); err != nil {
		t.Fatalf("a real data folder does not validate: %v", err)
	}
}

func TestValidateRejectsUnsafeLists(t *testing.T) {
	h := strings.Repeat("a", 64)
	base := func() []entry {
		return []entry{
			{Path: "payload", Type: "d", Mode: 0o700},
			{Path: "manifest", Type: "d", Mode: 0o700},
			{Path: sumsName, Type: "f", Mode: 0o600, SHA256: h},
		}
	}
	if err := validateEntries(base()); err != nil {
		t.Fatalf("a minimal list was refused: %v", err)
	}
	bad := map[string][]entry{
		"parent dir":       {{Path: "payload/../x", Type: "f", SHA256: h}},
		"absolute":         {{Path: "/etc/passwd", Type: "f", SHA256: h}},
		"dot":              {{Path: "payload/./x", Type: "f", SHA256: h}},
		"double slash":     {{Path: "payload//x", Type: "f", SHA256: h}},
		"newline":          {{Path: "payload/a\nb", Type: "f", SHA256: h}},
		"unknown top":      {{Path: "evil", Type: "f", SHA256: h}},
		"top file":         {{Path: "payload2", Type: "d"}},
		"no parent":        {{Path: "payload/a/b", Type: "f", SHA256: h}},
		"inside a link":    {{Path: "payload/l", Type: "l", Target: "/tmp"}, {Path: "payload/l/x", Type: "f", SHA256: h}},
		"inside a file":    {{Path: "payload/f", Type: "f", SHA256: h}, {Path: "payload/f/x", Type: "f", SHA256: h}},
		"duplicate":        {{Path: "payload/f", Type: "f", SHA256: h}, {Path: "payload/f", Type: "d"}},
		"setuid":           {{Path: "payload/f", Type: "f", Mode: 0o4755, SHA256: h}},
		"bad hash":         {{Path: "payload/f", Type: "f", SHA256: "xyz"}},
		"upper hash":       {{Path: "payload/f", Type: "f", SHA256: strings.Repeat("A", 64)}},
		"negative size":    {{Path: "payload/f", Type: "f", Size: -1, SHA256: h}},
		"empty link":       {{Path: "payload/l", Type: "l"}},
		"unknown type":     {{Path: "payload/s", Type: "s"}},
		"file with target": {{Path: "payload/f", Type: "f", SHA256: h, Target: "x"}},
	}
	for name, extra := range bad {
		if err := validateEntries(append(base(), extra...)); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	if err := validateEntries(base()[:2]); err == nil {
		t.Error("a list without SHA256SUMS was accepted")
	}
}

// flaky breaks a connection after n bytes have been written to it.
type flaky struct {
	net.Conn
	left atomic.Int64
}

func (f *flaky) Write(p []byte) (int, error) {
	if f.left.Add(-int64(len(p))) < 0 {
		f.Conn.Close()
		return 0, errors.New("simulated network drop")
	}
	return f.Conn.Write(p)
}

func breakFirstConnection(t *testing.T, after int64, thenFail bool) {
	t.Helper()
	calls := 0
	saved, savedPause := dialer, reconnectPause
	reconnectPause = 50 * time.Millisecond
	dialer = func(ctx context.Context, addrs []string) (net.Conn, error) {
		calls++
		if calls > 1 && thenFail {
			return nil, errors.New("simulated: the new Mac is unreachable")
		}
		c, err := dialFirst(ctx, addrs)
		if err != nil || calls > 1 {
			return c, err
		}
		f := &flaky{Conn: c}
		f.left.Store(after)
		return f, nil
	}
	t.Cleanup(func() { dialer, reconnectPause = saved, savedPause })
}

func TestReconnectsAfterADrop(t *testing.T) {
	src := makeData(t)
	dst := filepath.Join(t.TempDir(), "migration-data")
	breakFirstConnection(t, 700<<10, false)
	r := transfer(t, src, dst, plan{})
	if r.recvErr != nil || r.sendErr != nil {
		t.Fatal(r.dump())
	}
	t.Cleanup(func() { unlock(dst) })
	sameTree(t, src, dst)
	if !strings.Contains(r.sendOut, "Reconnected.") || !strings.Contains(r.recvOut, "The old Mac reconnected.") {
		t.Fatalf("no reconnect happened:\n%s", r.dump())
	}
	if !strings.Contains(r.recvOut, "Continuing:") {
		t.Errorf("the second connection resent everything:\n%s", r.recvOut)
	}
}

func TestNextRunContinuesWhereTheLastStopped(t *testing.T) {
	src := makeData(t)
	dst := filepath.Join(t.TempDir(), "migration-data")
	breakFirstConnection(t, 700<<10, true)
	r := transfer(t, src, dst, plan{
		recv: func(o *recvOpts) { o.reconnect = 300 * time.Millisecond },
		send: func(o *sendOpts) { o.reconnect = 300 * time.Millisecond },
	})
	if r.recvErr == nil || r.sendErr == nil {
		t.Fatalf("the broken run did not fail:\n%s", r.dump())
	}
	if _, err := os.Lstat(dst); !errors.Is(err, fs.ErrNotExist) {
		t.Fatal("a half-received data folder was put in place")
	}
	t.Cleanup(func() { unlock(incomingDir(dst)) })

	// Spoil a file that already arrived: it must be noticed and sent again.
	spoilt := filepath.Join(incomingDir(dst), "tree", "payload", "a.txt")
	b, err := os.ReadFile(spoilt)
	if err != nil {
		t.Fatalf("the first run kept nothing: %v\n%s", err, r.dump())
	}
	b[0] ^= 0xff
	must(t, os.WriteFile(spoilt, b, 0o600))

	dialer = dialFirst
	r = transfer(t, src, dst, plan{})
	if r.recvErr != nil || r.sendErr != nil {
		t.Fatal(r.dump())
	}
	t.Cleanup(func() { unlock(dst) })
	sameTree(t, src, dst)
	if !strings.Contains(r.recvOut, "Continuing:") {
		t.Errorf("the second run started over:\n%s", r.recvOut)
	}
}

// A file that already arrived is kept on the next run, but with the permissions and
// time the old Mac lists now: a new capture can change those without its bytes.
func TestNextRunAppliesTheCurrentMetadata(t *testing.T) {
	src := makeData(t)
	dst := filepath.Join(t.TempDir(), "migration-data")
	breakFirstConnection(t, 700<<10, true)
	r := transfer(t, src, dst, plan{
		recv: func(o *recvOpts) { o.reconnect = 300 * time.Millisecond },
		send: func(o *sendOpts) { o.reconnect = 300 * time.Millisecond },
	})
	if r.recvErr == nil || r.sendErr == nil {
		t.Fatalf("the broken run did not fail:\n%s", r.dump())
	}
	t.Cleanup(func() { unlock(incomingDir(dst)) })
	if _, err := os.Lstat(filepath.Join(incomingDir(dst), "tree", "payload", "a.txt")); err != nil {
		t.Fatalf("the first run kept nothing: %v\n%s", err, r.dump())
	}

	a := filepath.Join(src, "payload", "a.txt")
	must(t, os.Chmod(a, 0o600))
	later := time.Date(2026, 12, 1, 2, 3, 4, 500000000, time.UTC)
	must(t, os.Chtimes(a, later, later))

	dialer = dialFirst
	r = transfer(t, src, dst, plan{})
	if r.recvErr != nil || r.sendErr != nil {
		t.Fatal(r.dump())
	}
	t.Cleanup(func() { unlock(dst) })
	sameTree(t, src, dst)
}

// A sender whose bytes do not match what it listed is caught, and nothing is kept.
func TestReceiverRejectsDataThatDoesNotMatch(t *testing.T) {
	ca, cb := channels(t)
	dst := filepath.Join(t.TempDir(), "migration-data")
	st, err := openStage(dst)
	must(t, err)
	t.Cleanup(func() { unlock(incomingDir(dst)) })
	listed := []byte("what was listed\n")
	sent := []byte("something else!\n")
	sum := sha256.Sum256(listed)
	sums := sha256.Sum256([]byte("sums"))
	fp := hex.EncodeToString(sums[:])
	entries := []entry{
		{Path: "payload", Type: "d", Mode: 0o700},
		{Path: "payload/f", Type: "f", Mode: 0o600, Size: int64(len(listed)), SHA256: hex.EncodeToString(sum[:])},
		{Path: "manifest", Type: "d", Mode: 0o700},
		{Path: sumsName, Type: "f", Mode: 0o600, Size: 4, SHA256: fp},
	}
	go func() {
		_ = ca.sendJSON(msgList, listMsg{Entries: entries})
		_ = ca.sendJSON(msgListEnd, listEnd{Fingerprint: fp, Entries: len(entries)})
		_ = ca.expect(msgNeed, nil)
		_ = ca.expect(msgNeedEnd, nil)
		_ = ca.sendJSON(msgFile, fileMsg{I: 1})
		_ = ca.send(msgData, sent)
		_ = ca.send(msgFileEnd, nil)
	}()
	_, err = runReceive(cb, st, newUI(strings.NewReader(""), io.Discard))
	if err == nil || !strings.Contains(err.Error(), "arrived different") {
		t.Fatalf("mismatching data was accepted: %v", err)
	}
	if _, err := os.Lstat(filepath.Join(incomingDir(dst), partName("payload/f"))); !errors.Is(err, fs.ErrNotExist) {
		t.Error("the bad part was kept")
	}
	if _, err := os.Lstat(dst); !errors.Is(err, fs.ErrNotExist) {
		t.Error("the data folder was created")
	}
}

// fakeSender plays the old Mac against runReceive: it lists entries, sends whatever
// is asked for (with the same timeouts as runSend) and waits for the result.
func fakeSender(ca *channel, entries []entry, data map[string][]byte, fp string) <-chan error {
	return fakeSenderHook(ca, entries, data, fp, nil)
}

// fakeSenderHook is fakeSender, calling before (when set) ahead of each file it sends.
func fakeSenderHook(ca *channel, entries []entry, data map[string][]byte, fp string, before func(n needItem) error) <-chan error {
	done := make(chan error, 1)
	go func() {
		err := func() error {
			ca.idle = idleTimeout
			if err := ca.sendJSON(msgList, listMsg{Entries: entries}); err != nil {
				return err
			}
			if err := ca.sendJSON(msgListEnd, listEnd{Fingerprint: fp, Entries: len(entries)}); err != nil {
				return err
			}
			ca.idle = 30 * time.Minute
			var need []needItem
			for {
				t, body, err := ca.recv()
				if err != nil {
					return err
				}
				if t == msgNeedEnd {
					break
				}
				var nm needMsg
				if t != msgNeed || json.Unmarshal(body, &nm) != nil {
					return fmt.Errorf("unexpected %q", t)
				}
				need = append(need, nm.Need...)
			}
			ca.idle = idleTimeout
			for _, n := range need {
				if before != nil {
					if err := before(n); err != nil {
						return err
					}
				}
				if err := ca.sendJSON(msgFile, fileMsg{I: n.I, Off: n.Off}); err != nil {
					return err
				}
				if err := ca.send(msgData, data[entries[n.I].Path][n.Off:]); err != nil {
					return err
				}
				if err := ca.send(msgFileEnd, nil); err != nil {
					return err
				}
			}
			if err := ca.send(msgDone, nil); err != nil {
				return err
			}
			return ca.expect(msgResult, nil)
		}()
		if err != nil {
			// Let the receiver hear at once that this side gave up.
			ca.conn.Close()
		}
		done <- err
	}()
	return done
}

// smallFolder lists a minimal data folder holding files, and the fingerprint of it.
func smallFolder(files map[string][]byte) ([]entry, map[string][]byte, string) {
	sums := []byte("sums\n")
	fpSum := sha256.Sum256(sums)
	fp := hex.EncodeToString(fpSum[:])
	data := map[string][]byte{sumsName: sums}
	entries := []entry{{Path: "payload", Type: "d", Mode: 0o700}, {Path: "manifest", Type: "d", Mode: 0o700}}
	names := make([]string, 0, len(files))
	for p := range files {
		names = append(names, p)
	}
	sort.Strings(names)
	for _, p := range names {
		sum := sha256.Sum256(files[p])
		entries = append(entries, entry{Path: p, Type: "f", Mode: 0o600, Size: int64(len(files[p])), SHA256: hex.EncodeToString(sum[:])})
		data[p] = files[p]
	}
	entries = append(entries, entry{Path: sumsName, Type: "f", Mode: 0o600, Size: int64(len(sums)), SHA256: fp})
	return entries, data, fp
}

// Continuing a file first rereads the part that already arrived. That must happen
// while the old Mac waits for the list of what is needed (it allows a long wait
// there), not once it is sending, where it gives up after idleTimeout.
func TestContinuingAFileDoesNotStallTheSender(t *testing.T) {
	savedIdle, savedHash := idleTimeout, hashPrefix
	idleTimeout = 300 * time.Millisecond
	hashPrefix = func(r io.Reader, n int64) (hash.Hash, error) {
		time.Sleep(time.Second) // a big file on a slow disk
		return savedHash(r, n)
	}
	t.Cleanup(func() { idleTimeout, hashPrefix = savedIdle, savedHash })

	body := []byte("the half that arrived|and the half that did not\n")
	entries, data, fp := smallFolder(map[string][]byte{"payload/f": body})
	dst := filepath.Join(t.TempDir(), "migration-data")
	st, err := openStage(dst)
	must(t, err)
	t.Cleanup(func() { unlock(incomingDir(dst)) })
	st.fp = fp
	must(t, st.writeState())
	must(t, os.WriteFile(filepath.Join(incomingDir(dst), partName("payload/f")), body[:21], 0o600))

	ca, cb := channels(t)
	sent := fakeSender(ca, entries, data, fp)
	if _, err := runReceive(cb, st, newUI(strings.NewReader(""), io.Discard)); err != nil {
		t.Fatal(err)
	}
	if err := <-sent; err != nil {
		t.Fatalf("the old Mac gave up while the new Mac reread what it had: %v", err)
	}
	t.Cleanup(func() { unlock(dst) })
	if got, err := os.ReadFile(filepath.Join(dst, "payload/f")); err != nil || !bytes.Equal(got, body) {
		t.Fatalf("the continued file is wrong: %q %v", got, err)
	}
}

// caseBlind reports whether dir's disk treats "a" and "A" as one name (macOS default).
func caseBlind(t *testing.T, dir string) bool {
	t.Helper()
	must(t, os.WriteFile(filepath.Join(dir, "probe"), nil, 0o600))
	_, err := os.Lstat(filepath.Join(dir, "PROBE"))
	must(t, os.Remove(filepath.Join(dir, "probe")))
	return err == nil
}

// A case-sensitive old Mac can hold payload/Foo and payload/foo; a new Mac that does
// not tell case apart would keep only one. That is refused before anything is sent.
func TestReceiverRefusesNamesThisDiskTreatsAsOne(t *testing.T) {
	tmp := t.TempDir()
	if !caseBlind(t, tmp) {
		t.Skip("this disk tells upper and lower case apart")
	}
	entries, data, fp := smallFolder(map[string][]byte{"payload/Foo": []byte("upper\n"), "payload/foo": []byte("lower\n")})
	dst := filepath.Join(tmp, "migration-data")
	st, err := openStage(dst)
	must(t, err)
	t.Cleanup(func() { unlock(incomingDir(dst)) })
	ca, cb := channels(t)
	fakeSender(ca, entries, data, fp)
	_, err = runReceive(cb, st, newUI(strings.NewReader(""), io.Discard))
	if err == nil || !isFatal(err) || !strings.Contains(err.Error(), "payload/Foo and payload/foo would be the same file") {
		t.Fatalf("names that collide here were not refused: %v", err)
	}
	if _, err := os.Lstat(dst); !errors.Is(err, fs.ErrNotExist) {
		t.Error("the data folder was put in place")
	}
	if ents, _ := os.ReadDir(filepath.Join(incomingDir(dst), "parts")); len(ents) != 0 {
		t.Error("something was received before the names were checked")
	}
}

// Whatever the reason two listed names end up as one file here, the folder is not
// put in place with one of them missing.
func TestFinishRefusesTwoNamesForOneFile(t *testing.T) {
	tmp := t.TempDir()
	if !caseBlind(t, tmp) {
		t.Skip("this disk tells upper and lower case apart")
	}
	entries, data, fp := smallFolder(map[string][]byte{"payload/Foo": []byte("upper\n"), "payload/foo": []byte("lower\n")})
	dst := filepath.Join(tmp, "migration-data")
	st, err := openStage(dst)
	must(t, err)
	t.Cleanup(func() { unlock(incomingDir(dst)) })
	tree := filepath.Join(incomingDir(dst), "tree")
	must(t, os.MkdirAll(filepath.Join(tree, "payload"), 0o700))
	must(t, os.WriteFile(filepath.Join(tree, "payload/foo"), data["payload/foo"], 0o600))
	must(t, os.WriteFile(filepath.Join(tree, sumsName), data[sumsName], 0o600))
	for _, e := range entries {
		if e.Type == "f" {
			st.verified[e.Path] = e.SHA256
		}
	}
	err = st.finish(entries, fp)
	if err == nil || !strings.Contains(err.Error(), "would be the same file") {
		t.Fatalf("two names for one file were accepted: %v", err)
	}
	if _, err := os.Lstat(dst); !errors.Is(err, fs.ErrNotExist) {
		t.Error("the data folder was put in place")
	}
}

// A file never replaces another that already arrived under a name this disk treats
// as the same.
func TestReceiveFileDoesNotReplaceAnotherName(t *testing.T) {
	tmp := t.TempDir()
	if !caseBlind(t, tmp) {
		t.Skip("this disk tells upper and lower case apart")
	}
	entries, data, _ := smallFolder(map[string][]byte{"payload/Foo": []byte("upper\n"), "payload/foo": []byte("lower\n")})
	dst := filepath.Join(tmp, "migration-data")
	st, err := openStage(dst)
	must(t, err)
	t.Cleanup(func() { unlock(incomingDir(dst)) })
	first := filepath.Join(incomingDir(dst), "tree", "payload", "Foo")
	must(t, os.MkdirAll(filepath.Dir(first), 0o700))
	must(t, os.WriteFile(first, data["payload/Foo"], 0o600))
	var foo entry
	for _, e := range entries {
		if e.Path == "payload/foo" {
			foo = e
		}
	}
	ca, cb := channels(t)
	go func() {
		_ = ca.send(msgData, data["payload/foo"])
		_ = ca.send(msgFileEnd, nil)
	}()
	u := newUI(strings.NewReader(""), io.Discard)
	err = st.receiveFile(cb, foo, 0, newProgress(u, "Received", 0))
	if err == nil || !strings.Contains(err.Error(), "would replace another file") {
		t.Fatalf("a file replaced another name: %v", err)
	}
	if b, _ := os.ReadFile(first); !bytes.Equal(b, data["payload/Foo"]) {
		t.Errorf("the file that arrived first was replaced: %q", b)
	}
}

func TestSenderNoticesAChangedFile(t *testing.T) {
	dir := makeData(t)
	ob, err := scanFolder(dir)
	must(t, err)
	defer ob.root.Close()
	must(t, os.WriteFile(filepath.Join(dir, "payload/a.txt"), []byte("changed after listing, longer\n"), 0o600))
	ca, _ := channels(t)
	idx := -1
	for i, e := range ob.entries {
		if e.Path == "payload/a.txt" {
			idx = i
		}
	}
	u := newUI(strings.NewReader(""), io.Discard)
	err = sendFile(ca, ob, needItem{I: idx}, newProgress(u, "Sent", 0))
	if err == nil || !isFatal(err) || !strings.Contains(err.Error(), "changed") {
		t.Fatalf("a changed file was sent: %v", err)
	}
}

func TestHumanBytes(t *testing.T) {
	for n, want := range map[int64]string{0: "0 bytes", 999: "999 bytes", 1500: "1.5 KB", 2_500_000: "2.5 MB", 3_000_000_000: "3.0 GB"} {
		if got := humanBytes(n); got != want {
			t.Errorf("humanBytes(%d) = %q, want %q", n, got, want)
		}
	}
}

// earlyFolder lists a data folder with a Brewfile and a SHA256SUMS like capture
// writes, listing brewSum for the Brewfile ("" lists its real SHA-256).
func earlyFolder(brewSum string) ([]entry, map[string][]byte, string) {
	files := map[string][]byte{
		"manifest/Brewfile": []byte("brew \"jq\"\n"),
		"payload/a":         []byte("first\n"),
		"payload/b":         []byte("second\n"),
	}
	hexOf := func(b []byte) string { h := sha256.Sum256(b); return hex.EncodeToString(h[:]) }
	if brewSum == "" {
		brewSum = hexOf(files["manifest/Brewfile"])
	}
	sums := []byte(brewSum + "  manifest/Brewfile\n" + hexOf(files["payload/a"]) + "  payload/a\n" + hexOf(files["payload/b"]) + "  payload/b\n")
	fp := hexOf(sums)
	data := map[string][]byte{sumsName: sums}
	entries := []entry{{Path: "manifest", Type: "d", Mode: 0o700}, {Path: "payload", Type: "d", Mode: 0o700}}
	for _, p := range []string{"manifest/Brewfile", "payload/a", "payload/b"} {
		entries = append(entries, entry{Path: p, Type: "f", Mode: 0o600, Size: int64(len(files[p])), SHA256: hexOf(files[p])})
		data[p] = files[p]
	}
	entries = append(entries, entry{Path: sumsName, Type: "f", Mode: 0o600, Size: int64(len(sums)), SHA256: fp})
	return entries, data, fp
}

func earlyStage(t *testing.T) (*stage, string, string) {
	t.Helper()
	dst := filepath.Join(t.TempDir(), "migration-data")
	st, err := openStage(dst)
	must(t, err)
	t.Cleanup(func() { unlock(incomingDir(dst)); unlock(dst) })
	st.first = []string{"manifest/Brewfile"}
	st.early = filepath.Join(t.TempDir(), "early")
	return st, dst, filepath.Join(st.early, "manifest", "Brewfile")
}

// With --first, SHA256SUMS and the Brewfile are asked for before the rest, and the
// Brewfile is handed over before anything else is sent.
func TestEarlyFilesComeFirstAndAreHandedOverBeforeTheRest(t *testing.T) {
	entries, data, fp := earlyFolder("")
	st, dst, early := earlyStage(t)
	var order []string
	before := func(n needItem) error {
		p := entries[n.I].Path
		if len(order) == 2 {
			// The new Mac handles each file before it reads the next one.
			for i := 0; ; i++ {
				if _, err := os.Stat(early); err == nil {
					break
				}
				if i > 200 {
					return fmt.Errorf("the Brewfile was not handed over before %s was sent", p)
				}
				time.Sleep(10 * time.Millisecond)
			}
		}
		order = append(order, p)
		return nil
	}
	ca, cb := channels(t)
	var out bytes.Buffer
	sent := fakeSenderHook(ca, entries, data, fp, before)
	if _, err := runReceive(cb, st, newUI(strings.NewReader(""), &out)); err != nil {
		t.Fatal(err)
	}
	if err := <-sent; err != nil {
		t.Fatal(err)
	}
	if want := []string{sumsName, "manifest/Brewfile", "payload/a", "payload/b"}; strings.Join(order, " ") != strings.Join(want, " ") {
		t.Errorf("asked for %v, want %v", order, want)
	}
	got, err := os.ReadFile(early)
	if err != nil || !bytes.Equal(got, data["manifest/Brewfile"]) {
		t.Fatalf("the early Brewfile is %q (%v)", got, err)
	}
	if fi, _ := os.Stat(early); fi.Mode().Perm() != 0o600 {
		t.Errorf("the early copy should be private (0600), is %o", fi.Mode().Perm())
	}
	if !strings.Contains(out.String(), "manifest/Brewfile is here and checked") {
		t.Errorf("the hand-over is not reported:\n%s", out.String())
	}
	if b, err := os.ReadFile(filepath.Join(dst, "payload", "b")); err != nil || string(b) != "second\n" {
		t.Errorf("the rest did not arrive: %q %v", b, err)
	}
}

// A Brewfile that SHA256SUMS does not list with its SHA-256 is not the one the
// fingerprint covers, so it is not handed over (verify would refuse it too).
func TestEarlyFileNeedsSHA256SUMSToAgree(t *testing.T) {
	entries, data, fp := earlyFolder(strings.Repeat("0", 64))
	st, _, early := earlyStage(t)
	ca, cb := channels(t)
	var out bytes.Buffer
	sent := fakeSender(ca, entries, data, fp)
	if _, err := runReceive(cb, st, newUI(strings.NewReader(""), &out)); err != nil {
		t.Fatal(err)
	}
	if err := <-sent; err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(early); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("a Brewfile SHA256SUMS does not vouch for was handed over: %v", err)
	}
	if strings.Contains(out.String(), "is here and checked") {
		t.Errorf("a hand-over was reported:\n%s", out.String())
	}
}

// When an earlier run already brought SHA256SUMS and the Brewfile, they are handed
// over at once, before any other file is sent.
func TestEarlyFileFromAnEarlierRunIsHandedOverAtOnce(t *testing.T) {
	entries, data, fp := earlyFolder("")
	st, dst, early := earlyStage(t)
	st.fp = fp
	must(t, st.writeState())
	for _, p := range []string{sumsName, "manifest/Brewfile"} {
		full := filepath.Join(incomingDir(dst), "tree", filepath.FromSlash(p))
		must(t, os.MkdirAll(filepath.Dir(full), 0o700))
		must(t, os.WriteFile(full, data[p], 0o600))
	}
	ca, cb := channels(t)
	before := func(n needItem) error {
		if _, err := os.Stat(early); err != nil {
			return fmt.Errorf("%s was sent before the Brewfile was handed over", entries[n.I].Path)
		}
		return nil
	}
	sent := fakeSenderHook(ca, entries, data, fp, before)
	if _, err := runReceive(cb, st, newUI(strings.NewReader(""), io.Discard)); err != nil {
		t.Fatal(err)
	}
	if err := <-sent; err != nil {
		t.Fatal(err)
	}
}
