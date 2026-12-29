package main

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"net"
	"os/exec"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Discovery uses Bonjour through macOS's own dns-sd tool, so the helper needs no
// extra libraries. The new Mac advertises a _migrate-machine._tcp service; the old
// Mac browses for it, resolves the one the user picks, and dials its addresses.
// Discovery only finds the other Mac. Trust comes from the codes, never from here.

const serviceType = "_migrate-machine._tcp"

var dnsSD = "/usr/bin/dns-sd"

// advertise registers the service until the returned stop function is called.
func advertise(name string, port int) (func(), error) {
	cmd := exec.Command(dnsSD, "-R", name, serviceType, "local.", strconv.Itoa(port), "v="+strconv.Itoa(protocolVersion))
	cmd.Stdout = io.Discard
	cmd.Stderr = io.Discard
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	done := make(chan struct{})
	go func() { _ = cmd.Wait(); close(done) }()
	var once sync.Once
	return func() {
		once.Do(func() {
			_ = cmd.Process.Signal(osInterrupt)
			select {
			case <-done:
			case <-time.After(2 * time.Second):
				_ = cmd.Process.Kill()
				<-done
			}
		})
	}, nil
}

// A browse line: "18:39:12.443  Add  3  1 local.  _migrate-machine._tcp.  Name with spaces".
// The hour is printed with %2d, so before 10:00 the line starts with a space.
var browseLine = regexp.MustCompile(`^\s*\S+\s+(Add|Rmv)\s+\d+\s+\d+\s+\S+\s+(\S+)\s+(.+?)\s*$`)

type browseEvent struct {
	add  bool
	name string
}

func parseBrowse(line string) (browseEvent, bool) {
	m := browseLine.FindStringSubmatch(line)
	if m == nil || strings.TrimSuffix(m[2], ".") != serviceType {
		return browseEvent{}, false
	}
	return browseEvent{add: m[1] == "Add", name: m[3]}, true
}

// A resolve line: "...  Name._migrate-machine._tcp.local. can be reached at host.local.:5000 (interface 1)"
var resolveLine = regexp.MustCompile(`can be reached at (\S+):(\d+)`)

func parseResolve(line string) (string, int, bool) {
	m := resolveLine.FindStringSubmatch(line)
	if m == nil {
		return "", 0, false
	}
	port, err := strconv.Atoi(m[2])
	if err != nil || port <= 0 || port > 65535 {
		return "", 0, false
	}
	return m[1], port, true
}

// An address line: "18:39:31.610  Add  40000002  14  host.local.  10.0.0.138  4500"
func parseAddr(line string) (string, bool) {
	f := strings.Fields(line)
	if len(f) < 6 || f[1] != "Add" {
		return "", false
	}
	a := f[5]
	zone := ""
	if i := strings.IndexByte(a, '%'); i >= 0 {
		a, zone = a[:i], a[i+1:]
	}
	ip := net.ParseIP(a)
	if ip == nil {
		return "", false
	}
	if ip.To4() != nil {
		return ip.String(), true
	}
	if ip.IsLinkLocalUnicast() {
		if zone == "" || strings.ContainsAny(zone, "<>") {
			return "", false
		}
		return ip.String() + "%" + zone, true
	}
	return ip.String(), true
}

// orderAddrs puts IPv4 first, then IPv6, then loopback, without duplicates.
func orderAddrs(addrs []string) []string {
	rank := func(a string) int {
		ip := net.ParseIP(strings.SplitN(a, "%", 2)[0])
		switch {
		case ip == nil:
			return 3
		case ip.IsLoopback():
			return 2
		case ip.To4() != nil:
			return 0
		}
		return 1
	}
	seen := map[string]bool{}
	var out []string
	for _, a := range addrs {
		if !seen[a] {
			seen[a] = true
			out = append(out, a)
		}
	}
	sort.SliceStable(out, func(i, j int) bool { return rank(out[i]) < rank(out[j]) })
	return out
}

// runLines starts a dns-sd query and feeds each output line to f until f returns
// true or ctx ends.
func runLines(ctx context.Context, f func(string) bool, args ...string) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	cmd := exec.CommandContext(ctx, dnsSD, args...)
	out, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	cmd.Stderr = io.Discard
	if err := cmd.Start(); err != nil {
		return err
	}
	sc := bufio.NewScanner(out)
	for sc.Scan() {
		if f(sc.Text()) {
			break
		}
	}
	cancel()
	_ = cmd.Wait()
	return nil
}

// browse returns the names advertised within wait, or as soon as one has been seen
// and nothing new has arrived for settle.
func browse(ctx context.Context, wait, settle time.Duration) ([]string, error) {
	ctx, cancel := context.WithTimeout(ctx, wait)
	defer cancel()
	var mu sync.Mutex
	count := map[string]int{}
	var order []string
	changed := make(chan struct{}, 1)
	go func() {
		_ = runLines(ctx, func(line string) bool {
			ev, ok := parseBrowse(line)
			if !ok {
				return false
			}
			mu.Lock()
			if ev.add {
				if count[ev.name] == 0 && !contains(order, ev.name) {
					order = append(order, ev.name)
				}
				count[ev.name]++
			} else if count[ev.name] > 0 {
				count[ev.name]--
			}
			mu.Unlock()
			select {
			case changed <- struct{}{}:
			default:
			}
			return false
		}, "-B", serviceType, "local.")
	}()
	found := func() []string {
		mu.Lock()
		defer mu.Unlock()
		var names []string
		for _, n := range order {
			if count[n] > 0 {
				names = append(names, n)
			}
		}
		return names
	}
	var quiet <-chan time.Time
	for {
		select {
		case <-ctx.Done():
			return found(), nil
		case <-changed:
			if len(found()) > 0 {
				quiet = time.After(settle)
			}
		case <-quiet:
			return found(), nil
		}
	}
}

func contains(list []string, s string) bool {
	for _, x := range list {
		if x == s {
			return true
		}
	}
	return false
}

// resolve turns an advertised name into addresses to dial, best first.
func resolve(ctx context.Context, name string) ([]string, error) {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	host, port := "", 0
	_ = runLines(ctx, func(line string) bool {
		h, p, ok := parseResolve(line)
		if ok {
			host, port = h, p
		}
		return ok
	}, "-L", name, serviceType, "local.")
	if host == "" {
		return nil, fmt.Errorf("could not look up %q", name)
	}
	var addrs []string
	actx, acancel := context.WithTimeout(ctx, 3*time.Second)
	defer acancel()
	_ = runLines(actx, func(line string) bool {
		if a, ok := parseAddr(line); ok {
			addrs = append(addrs, a)
		}
		return false
	}, "-G", "v4v6", host)
	var out []string
	for _, a := range orderAddrs(addrs) {
		out = append(out, net.JoinHostPort(a, strconv.Itoa(port)))
	}
	// The host name itself is a last resort: the system resolver handles .local too.
	out = append(out, net.JoinHostPort(strings.TrimSuffix(host, "."), strconv.Itoa(port)))
	return out, nil
}

// dialFirst tries each address in turn.
func dialFirst(ctx context.Context, addrs []string) (net.Conn, error) {
	var last error
	for _, a := range addrs {
		d := net.Dialer{Timeout: 3 * time.Second, KeepAlive: 15 * time.Second}
		c, err := d.DialContext(ctx, "tcp", a)
		if err == nil {
			return c, nil
		}
		last = err
	}
	if last == nil {
		last = fmt.Errorf("no address to try")
	}
	return nil, last
}

// lanIPv4 returns this Mac's first private IPv4 address, for the "or type this"
// hint shown when Bonjour cannot find the other Mac.
func lanIPv4() string {
	ifs, err := net.Interfaces()
	if err != nil {
		return ""
	}
	for _, i := range ifs {
		if i.Flags&net.FlagUp == 0 || i.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, _ := i.Addrs()
		for _, a := range addrs {
			if n, ok := a.(*net.IPNet); ok && n.IP.To4() != nil && n.IP.IsPrivate() {
				return n.IP.String()
			}
		}
	}
	return ""
}
