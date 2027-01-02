// mm-link moves a migration-machine data folder from the old Mac to the new one over
// the local network: found with Bonjour, paired with two six-digit codes, encrypted,
// checked file by file, and resumed after a dropped connection. It is run by
// `migrate send` and `migrate receive`. See docs/TRANSFER.md.
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode"
)

var version = "dev"

const protocolVersion = 1

var osInterrupt os.Signal = os.Interrupt

const usage = `mm-link moves a migration-machine data folder to another Mac on the same network.
"migrate receive" and "migrate send" run it for you.

Usage:
  mm-link receive --dir DIR [--name NAME] [--port N] [--bind IP] [--no-bonjour]
                  [--wait 30m] [--reconnect 5m] [--port-file FILE] [--fingerprint-out FILE]
                  [--early DIR --first PATH...]
  mm-link send    --dir DIR [--to HOST:PORT] [--fingerprint HEX] [--name NAME]
                  [--wait 2m] [--reconnect 5m]
  mm-link scan    [--home DIR] [--out FILE] [--json] [--all] [--top N]
                  [--choices FILE] [--apps DIR:DIR] [--caskroom DIR:DIR]
  mm-link detach  -- COMMAND [ARG...]
  mm-link version

receive --first PATH (repeatable) asks for that file of the data folder (like
manifest/Brewfile) before the rest, and --early DIR gets a copy of it as soon as
it is proven to match the fingerprint, while the rest is still arriving.

scan lists everything in the home folder (DIR, default your own) and what a
migration would do with each item, and the apps in /Applications and
~/Applications. It reads names and sizes only and changes nothing. --out saves
the map as JSON; --json prints it instead of the report. "migrate scan" runs it.

detach runs COMMAND away from this terminal, in a session of its own: it cannot
read what you type or ask for a password, and Ctrl-C there does not reach it.
INT, TERM and HUP sent to mm-link are passed on to it. It exits with COMMAND's
exit code ("migrate receive --install" runs brew bundle this way).

Exit codes: 0 done, 1 failed, 2 refused (nothing was done), 3 sent but not
confirmed by the new Mac (for scan: something is waiting for you to decide, or
could not be read), 130 stopped with Ctrl-C.
`

const (
	helloTimeout  = 10 * time.Second
	sentWindow    = 30 * time.Second
	maxReconnects = 50
)

var (
	cleanupMu sync.Mutex
	cleanups  []func()
)

func atExit(f func()) {
	cleanupMu.Lock()
	cleanups = append(cleanups, f)
	cleanupMu.Unlock()
}

func runCleanups() {
	cleanupMu.Lock()
	defer cleanupMu.Unlock()
	for i := len(cleanups) - 1; i >= 0; i-- {
		cleanups[i]()
	}
	cleanups = nil
}

func main() {
	if len(os.Args) > 1 && os.Args[1] == "detach" {
		os.Exit(detach(os.Args[2:], os.Stderr))
	}
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, os.Interrupt, syscall.SIGTERM)
	go func() {
		<-sig
		runCleanups()
		fmt.Fprintln(os.Stderr, "\nStopped. Whatever already arrived on the new Mac is kept: run migrate receive and migrate send again to continue.")
		os.Exit(130)
	}()
	code := run(os.Args[1:], os.Stdin, os.Stdout, os.Stderr)
	runCleanups()
	os.Exit(code)
}

func run(args []string, in io.Reader, out, errw io.Writer) int {
	if len(args) == 0 {
		fmt.Fprint(errw, usage)
		return 2
	}
	var err error
	switch args[0] {
	case "version", "--version":
		fmt.Fprintf(out, "mm-link %s protocol %d\n", version, protocolVersion)
		return 0
	case "help", "-h", "--help":
		fmt.Fprint(out, usage)
		return 0
	case "send":
		err = cmdSend(args[1:], in, out, errw)
	case "receive":
		err = cmdReceive(args[1:], in, out, errw)
	case "scan":
		return cmdScan(args[1:], out, errw)
	case "check-uploads":
		return cmdUploads(out, errw)
	case "stage-selected":
		return cmdSelected(args[1:], out, errw)
	case "list-selected":
		err = listSelected(args[1:], out)
	case "check-home":
		return checkHome(args[1:], out, errw)
	case "brew-apps":
		err = cmdBrewApps(args[1:], out, errw)
	default:
		fmt.Fprintf(errw, "ERROR: unknown command %q\n\n%s", args[0], usage)
		return 2
	}
	if err != nil {
		fmt.Fprintf(errw, "ERROR: %s\n", err)
		return exitCode(err)
	}
	return 0
}

func parseFlags(fs *flag.FlagSet, args []string) error {
	fs.SetOutput(io.Discard)
	if err := fs.Parse(args); err != nil {
		return refusef("%v (see mm-link help)", err)
	}
	if fs.NArg() > 0 {
		return refusef("unexpected argument %q (see mm-link help)", fs.Arg(0))
	}
	return nil
}

func defaultName() string {
	h, _ := os.Hostname()
	h = strings.TrimSuffix(h, ".local")
	if h == "" {
		return "Mac"
	}
	return h
}

// cleanName makes a name from the other Mac or the network safe to print.
func cleanName(s string) string {
	var b strings.Builder
	for _, r := range s {
		if unicode.IsPrint(r) {
			b.WriteRune(r)
		}
		if b.Len() >= 63 {
			break
		}
	}
	if b.Len() == 0 {
		return "(no name)"
	}
	return b.String()
}

func humanDur(d time.Duration) string {
	plural := func(n int, unit string) string {
		if n == 1 {
			return "1 " + unit
		}
		return strconv.Itoa(n) + " " + unit + "s"
	}
	switch {
	case d >= time.Minute && d%time.Minute == 0:
		return plural(int(d/time.Minute), "minute")
	case d >= time.Second && d%time.Second == 0:
		return plural(int(d/time.Second), "second")
	}
	return d.String()
}

// keepAwake stops the Mac from sleeping while this process runs.
func keepAwake() {
	const c = "/usr/bin/caffeinate"
	if _, err := os.Stat(c); err != nil {
		return
	}
	cmd := exec.Command(c, "-i", "-w", strconv.Itoa(os.Getpid()))
	if cmd.Start() == nil {
		go func() { _ = cmd.Wait() }()
	}
}

func exchangeInfo(ch *channel, name string) (helloInfo, error) {
	if err := ch.sendJSON(msgHello, helloInfo{Name: name, Version: version}); err != nil {
		return helloInfo{}, err
	}
	var peer helloInfo
	err := ch.expect(msgHello, &peer)
	return peer, err
}

// ----------------------------------------------------------------------------
// receive

type recvOpts struct {
	dir, name, bind, portFile, fpOut string
	port                             int
	noBonjour                        bool
	wait, reconnect                  time.Duration
	early                            string
	first                            []string
}

func cmdReceive(args []string, in io.Reader, out, errw io.Writer) error {
	o := recvOpts{}
	fs := flag.NewFlagSet("receive", flag.ContinueOnError)
	fs.StringVar(&o.dir, "dir", "", "data folder to create")
	fs.StringVar(&o.name, "name", defaultName(), "name the old Mac sees")
	fs.StringVar(&o.bind, "bind", "", "listen only on this address")
	fs.IntVar(&o.port, "port", 0, "port to listen on (0 picks one)")
	fs.BoolVar(&o.noBonjour, "no-bonjour", false, "do not advertise on the network")
	fs.DurationVar(&o.wait, "wait", 30*time.Minute, "how long to wait for the old Mac")
	fs.DurationVar(&o.reconnect, "reconnect", 5*time.Minute, "how long to wait for a lost connection to come back")
	fs.StringVar(&o.portFile, "port-file", "", "write the port here once listening")
	fs.StringVar(&o.fpOut, "fingerprint-out", "", "write the received fingerprint here")
	fs.StringVar(&o.early, "early", "", "copy the --first files here as soon as they are proven")
	fs.Func("first", "ask for this file before the rest (repeatable)", func(p string) error {
		o.first = append(o.first, p)
		return nil
	})
	if err := parseFlags(fs, args); err != nil {
		return err
	}
	if o.dir == "" {
		return refusef("receive needs --dir")
	}
	if (o.early == "") != (len(o.first) == 0) {
		return refusef("--early and --first go together")
	}
	for _, p := range o.first {
		if checkPath(p) != nil || p == sumsName || !isTop(strings.SplitN(p, "/", 2)[0]) || !strings.Contains(p, "/") {
			return refusef("--first needs a file inside the data folder, like manifest/Brewfile (not %q)", p)
		}
	}
	if o.early != "" {
		abs, err := filepath.Abs(o.early)
		if err != nil {
			return refusef("bad --early folder: %v", err)
		}
		o.early = abs
	}
	if o.port < 0 || o.port > 65535 {
		return refusef("--port must be between 0 and 65535")
	}
	keepAwake()
	return doReceive(o, newUI(in, out), errw)
}

// checkTarget refuses a data folder that is already there, before anything else.
func checkTarget(dir string) (string, error) {
	abs, err := filepath.Abs(dir)
	if err != nil {
		return "", refusef("bad data folder path: %v", err)
	}
	if fi, err := os.Lstat(abs); err == nil {
		if !fi.IsDir() || !dirEmpty(abs) {
			return "", refusef("%s already exists. Move it away, or choose another folder with --data", abs)
		}
	}
	return abs, nil
}

func listen(bind string, port int) (*net.TCPListener, error) {
	lc := net.ListenConfig{KeepAlive: 15 * time.Second}
	l, err := lc.Listen(context.Background(), "tcp", net.JoinHostPort(bind, strconv.Itoa(port)))
	if err != nil {
		return nil, err
	}
	return l.(*net.TCPListener), nil
}

func doReceive(o recvOpts, u *ui, errw io.Writer) error {
	target, err := checkTarget(o.dir)
	if err != nil {
		return err
	}
	ln, err := listen(o.bind, o.port)
	if err != nil {
		return refusef("cannot listen for the old Mac: %v", err)
	}
	defer ln.Close()
	port := ln.Addr().(*net.TCPAddr).Port
	if o.portFile != "" {
		if err := os.WriteFile(o.portFile, []byte(strconv.Itoa(port)+"\n"), 0o600); err != nil {
			return refusef("cannot write %s: %v", o.portFile, err)
		}
	}
	stopAd := func() {}
	if !o.noBonjour {
		if stop, err := advertise(o.name, port); err != nil {
			fmt.Fprintf(errw, "WARN: cannot advertise this Mac on the network (%v); type the address below on the old Mac instead\n", err)
		} else {
			stopAd = stop
			atExit(stop)
		}
	}
	defer stopAd()

	host := o.bind
	if host == "" {
		host = lanIPv4()
	}
	addr := ""
	if host != "" {
		addr = net.JoinHostPort(host, strconv.Itoa(port))
	}
	u.say("This Mac (%s) is ready to receive into %s.", cleanName(o.name), target)
	if o.noBonjour {
		if addr == "" {
			addr = "THIS-MAC-ADDRESS:" + strconv.Itoa(port)
		}
		u.say("On the old Mac, run:  migrate send --to %s", addr)
	} else {
		u.say("On the old Mac, run:  migrate send")
		if addr != "" {
			u.say("If it cannot find this Mac, run there:  migrate send --to %s", addr)
		}
	}
	u.say("Waiting for the old Mac (up to %s)...", humanDur(o.wait))

	var paired *keys
	var st *stage
	deadline := time.Now().Add(o.wait)
	reconnects := 0
	for {
		_ = ln.SetDeadline(deadline)
		conn, err := ln.AcceptTCP()
		if err != nil {
			var ne net.Error
			if errors.As(err, &ne) && ne.Timeout() {
				if paired == nil {
					return fatalf("no old Mac connected within %s; run migrate receive again when it is ready", humanDur(o.wait))
				}
				return fatalf("the old Mac did not come back within %s. Run migrate receive and migrate send again: what already arrived is kept in %s", humanDur(o.reconnect), incomingDir(target))
			}
			return fatalf("stopped listening: %v", err)
		}
		ch, fresh, err := acceptHello(conn, paired)
		if err != nil {
			conn.Close()
			u.say("Ignored a connection from %s: %v", conn.RemoteAddr(), err)
			continue
		}
		if fresh != nil {
			if err := confirmCodes(ch, fresh, u, "new", "old"); err != nil {
				conn.Close()
				return err
			}
			ch.idle = idleTimeout
			peer, err := exchangeInfo(ch, o.name)
			if err != nil {
				conn.Close()
				return fatalf("the connection to the old Mac was lost right after pairing; run it again on both Macs")
			}
			u.say("Paired with %s.", cleanName(peer.Name))
			paired = fresh
			// Nothing else may pair with this run, so stop advertising it.
			stopAd()
			if st, err = openStage(target); err != nil {
				ch.abort(err.Error())
				conn.Close()
				return err
			}
			st.first, st.early = o.first, o.early
		} else {
			u.say("The old Mac reconnected.")
		}
		res, err := runReceive(ch, st, u)
		if err == nil {
			// Let the old Mac read the result before the connection closes.
			_ = conn.CloseWrite()
			_ = conn.SetReadDeadline(time.Now().Add(3 * time.Second))
			_, _ = io.Copy(io.Discard, conn)
			conn.Close()
			if o.fpOut != "" {
				if err := os.WriteFile(o.fpOut, []byte(st.fp+"\n"), 0o600); err != nil {
					return fatalf("cannot write %s: %v", o.fpOut, err)
				}
			}
			u.say("Done: received %d file(s), %s, into %s.", res.Files, humanBytes(res.Bytes), target)
			u.say("Fingerprint: %s", st.fp)
			return nil
		}
		if isFatal(err) {
			ch.abort(err.Error())
			ch.linger()
			conn.Close()
			return err
		}
		conn.Close()
		reconnects++
		if reconnects > maxReconnects {
			return fatalf("the connection kept dropping (%v). Run migrate receive and migrate send again: what already arrived is kept in %s", err, incomingDir(target))
		}
		u.say("The connection to the old Mac was lost (%v).", err)
		u.say("Waiting up to %s for it to come back. What arrived so far is kept.", humanDur(o.reconnect))
		deadline = time.Now().Add(o.reconnect)
	}
}

// acceptHello reads a new connection's first message. It returns the channel, and
// the keys when this was a first pairing (nil for a reconnect).
func acceptHello(conn net.Conn, paired *keys) (*channel, *keys, error) {
	r := bufio.NewReader(conn)
	_ = conn.SetReadDeadline(time.Now().Add(helloTimeout))
	var h helloMsg
	b, err := readFrame(r, handshakeLimit)
	if err != nil || json.Unmarshal(b, &h) != nil || h.Magic != magic {
		return nil, nil, errors.New("it is not migration-machine")
	}
	refuse := func(reason string) {
		_ = writeJSONFrame(conn, replyMsg{OK: false, Reason: reason})
	}
	if h.V != protocolVersion {
		refuse(fmt.Sprintf("the new Mac uses link protocol %d and the old Mac %d; install the same migration-machine version on both", protocolVersion, h.V))
		return nil, nil, fmt.Errorf("the other Mac uses link protocol %d and this one %d; install the same migration-machine version on both", h.V, protocolVersion)
	}
	var k *keys
	fresh := false
	switch h.Mode {
	case modePair:
		if paired != nil {
			refuse("the new Mac is already paired with another Mac")
			return nil, nil, errors.New("this Mac is already paired, so a second Mac was turned away")
		}
		k, err = pairReceiver(conn, r, h)
		fresh = true
	case modeBack:
		if paired == nil {
			refuse("unknown transfer")
			return nil, nil, errors.New("it tried to continue a transfer this run does not know")
		}
		k, err = resumeReceiver(conn, r, h, paired)
	default:
		return nil, nil, errors.New("it is not migration-machine")
	}
	if err != nil {
		return nil, nil, err
	}
	_ = conn.SetDeadline(time.Time{})
	ch, err := newChannel(conn, r, k)
	if err != nil {
		return nil, nil, err
	}
	if fresh {
		return ch, k, nil
	}
	return ch, nil, nil
}

// ----------------------------------------------------------------------------
// send

type sendOpts struct {
	dir, to, fingerprint, name string
	wait, reconnect            time.Duration
}

func cmdSend(args []string, in io.Reader, out, _ io.Writer) error {
	o := sendOpts{}
	fs := flag.NewFlagSet("send", flag.ContinueOnError)
	fs.StringVar(&o.dir, "dir", "", "data folder to send")
	fs.StringVar(&o.to, "to", "", "the new Mac's HOST:PORT (skips Bonjour)")
	fs.StringVar(&o.fingerprint, "fingerprint", "", "refuse unless the folder has this fingerprint")
	fs.StringVar(&o.name, "name", defaultName(), "name the new Mac sees")
	fs.DurationVar(&o.wait, "wait", 2*time.Minute, "how long to look for the new Mac")
	fs.DurationVar(&o.reconnect, "reconnect", 5*time.Minute, "how long to keep trying after a lost connection")
	if err := parseFlags(fs, args); err != nil {
		return err
	}
	if o.dir == "" {
		return refusef("send needs --dir")
	}
	if o.to != "" {
		if _, p, err := net.SplitHostPort(o.to); err != nil || p == "" {
			return refusef("--to needs HOST:PORT, like 192.168.1.20:51234 (the new Mac shows it)")
		}
	}
	keepAwake()
	return doSend(o, newUI(in, out))
}

// dialer is replaced in tests to simulate a network that drops.
var dialer = dialFirst

// peerAddr remembers how to reach the new Mac, so a reconnect can find it again.
type peerAddr struct {
	name  string // Bonjour name, or "" for --to
	addrs []string
}

func (p *peerAddr) refresh(ctx context.Context) []string {
	if p.name != "" {
		if a, err := resolve(ctx, p.name); err == nil && len(a) > 0 {
			p.addrs = a
		}
	}
	return p.addrs
}

func locate(ctx context.Context, o sendOpts, u *ui) (*peerAddr, error) {
	if o.to != "" {
		return &peerAddr{addrs: []string{o.to}}, nil
	}
	if _, err := os.Stat(dnsSD); err != nil {
		return nil, refusef("this system has no Bonjour tool (%s); use --to with the address the new Mac shows", dnsSD)
	}
	u.say("Looking for the new Mac on this network...")
	names, err := browse(ctx, o.wait, 2*time.Second)
	if err != nil {
		return nil, fatalf("could not look for the new Mac: %v", err)
	}
	if len(names) == 0 {
		return nil, fatalf("no new Mac running migrate receive was found within %s. Check both Macs are on the same Wi-Fi or joined by a cable, or run: migrate send --to ADDRESS (the new Mac shows it)", humanDur(o.wait))
	}
	name := names[0]
	if len(names) > 1 {
		u.say("Found %d Macs waiting to receive:", len(names))
		for i, n := range names {
			u.say("  %d. %s", i+1, cleanName(n))
		}
		i, ok := u.choose(len(names))
		if !ok {
			return nil, refusef("no Mac was chosen, so nothing was sent")
		}
		name = names[i-1]
	}
	u.say("Found %s.", cleanName(name))
	p := &peerAddr{name: name}
	if len(p.refresh(ctx)) == 0 {
		return nil, fatalf("found %s but could not look up its address; run: migrate send --to ADDRESS (the new Mac shows it)", cleanName(name))
	}
	return p, nil
}

func doSend(o sendOpts, u *ui) error {
	ctx := context.Background()
	u.say("Checking the data folder %s...", o.dir)
	ob, err := scanFolder(o.dir)
	if err != nil {
		return err
	}
	defer ob.root.Close()
	if o.fingerprint != "" {
		want := strings.ToLower(o.fingerprint)
		if len(want) < 8 || !strings.HasPrefix(ob.fingerprint, want) {
			return refusef("the data folder changed after it was checked (fingerprint %s, expected %s); run migrate send again", ob.fingerprint[:16], want)
		}
	}
	u.say("Ready to send %d file(s), %s. Fingerprint: %s", ob.files, humanBytes(ob.bytes), ob.fingerprint)

	peer, err := locate(ctx, o, u)
	if err != nil {
		return err
	}
	conn, err := dialer(ctx, peer.addrs)
	if err != nil {
		return fatalf("could not connect to the new Mac (%v). Check it still shows \"Waiting for the old Mac\"", err)
	}
	r := bufio.NewReader(conn)
	k, err := pairSender(conn, r)
	if err != nil {
		conn.Close()
		if isFatal(err) {
			return err
		}
		return fatalf("the connection to the new Mac was lost while pairing (%v); run it again on both Macs", err)
	}
	_ = conn.SetDeadline(time.Time{})
	ch, err := newChannel(conn, r, k)
	if err != nil {
		conn.Close()
		return err
	}
	if err := confirmCodes(ch, k, u, "old", "new"); err != nil {
		conn.Close()
		return err
	}
	ch.idle = idleTimeout
	info, err := exchangeInfo(ch, o.name)
	if err != nil {
		conn.Close()
		return fatalf("the connection to the new Mac was lost right after pairing; run it again on both Macs")
	}
	u.say("Paired with %s.", cleanName(info.Name))

	sentAll := false
	for reconnects := 0; ; reconnects++ {
		res, err := runSend(ch, ob, u, &sentAll)
		if err == nil {
			ch.conn.Close()
			u.say("Done: the new Mac has all %d file(s), %s, and checked each one.", res.Files, humanBytes(res.Bytes))
			return nil
		}
		if isFatal(err) {
			ch.abort(err.Error())
			ch.conn.Close()
			return err
		}
		ch.conn.Close()
		if reconnects >= maxReconnects {
			return fatalf("the connection kept dropping (%v). Run migrate receive and migrate send again: what already arrived is kept", err)
		}
		window := o.reconnect
		if sentAll && window > sentWindow {
			window = sentWindow
		}
		u.say("The connection to the new Mac was lost (%v).", err)
		u.say("Trying to reconnect for up to %s...", humanDur(window))
		ch, err = reconnect(ctx, peer, k, window)
		if err != nil {
			if isFatal(err) {
				return err
			}
			if sentAll {
				return &fatalError{code: 3, msg: "everything was sent, but the new Mac did not confirm it. Look at the new Mac: if it says Done, the move worked"}
			}
			return fatalf("could not reach the new Mac again. Run migrate receive and migrate send again: what already arrived is kept")
		}
		sentAll = false
		u.say("Reconnected.")
	}
}

var errNoReconnect = errors.New("the new Mac did not answer")

func reconnect(ctx context.Context, peer *peerAddr, paired *keys, window time.Duration) (*channel, error) {
	deadline := time.Now().Add(window)
	for {
		addrs := peer.addrs
		if time.Since(deadline.Add(-window)) > 5*time.Second {
			addrs = peer.refresh(ctx)
		}
		if conn, err := dialer(ctx, addrs); err == nil {
			r := bufio.NewReader(conn)
			k, err := resumeSender(conn, r, paired)
			if err == nil {
				_ = conn.SetDeadline(time.Time{})
				ch, err := newChannel(conn, r, k)
				if err == nil {
					return ch, nil
				}
			}
			conn.Close()
			if isFatal(err) {
				return nil, err
			}
		}
		left := time.Until(deadline)
		if left <= 0 {
			return nil, errNoReconnect
		}
		time.Sleep(min(left, reconnectPause))
	}
}

var reconnectPause = 2 * time.Second
