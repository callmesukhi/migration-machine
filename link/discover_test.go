package main

import (
	"context"
	"fmt"
	"net"
	"os"
	"strconv"
	"strings"
	"testing"
	"time"
)

// Lines captured from /usr/bin/dns-sd on macOS.
func TestParseBrowse(t *testing.T) {
	ev, ok := parseBrowse("18:39:12.443  Add        3   1 local.               _migrate-machine._tcp. Ada's MacBook Pro")
	if !ok || !ev.add || ev.name != "Ada's MacBook Pro" {
		t.Fatalf("got %+v %v", ev, ok)
	}
	ev, ok = parseBrowse("18:39:15.001  Rmv        0   1 local.               _migrate-machine._tcp. Ada's MacBook Pro  ")
	if !ok || ev.add || ev.name != "Ada's MacBook Pro" {
		t.Fatalf("got %+v %v", ev, ok)
	}
	// dns-sd prints the hour with %2d, so before 10:00 a line starts with a space.
	ev, ok = parseBrowse(" 3:41:02.118  Add        2   4 local.               _migrate-machine._tcp. Ada's MacBook Pro")
	if !ok || !ev.add || ev.name != "Ada's MacBook Pro" {
		t.Fatalf("a morning line: got %+v %v", ev, ok)
	}
	for _, line := range []string{
		"Browsing for _migrate-machine._tcp.local.",
		"DATE: ---Mon 28 Dec 2026---",
		"Timestamp     A/R    Flags  if Domain               Service Type         Instance Name",
		"18:39:12.443  Add        3   1 local.               _companion-link._tcp. PHP4R2LCPJ",
	} {
		if _, ok := parseBrowse(line); ok {
			t.Errorf("%q should be ignored", line)
		}
	}
}

func TestParseResolve(t *testing.T) {
	h, p, ok := parseResolve("18:39:28.530  Ada\\032Mac._migrate-machine._tcp.local. can be reached at Adas-Mac.local.:51234 (interface 1) Flags: 1")
	if !ok || h != "Adas-Mac.local." || p != 51234 {
		t.Fatalf("got %q %d %v", h, p, ok)
	}
	if h, p, ok := parseResolve(" 9:05:44.010  Ada\\032Mac._migrate-machine._tcp.local. can be reached at Adas-Mac.local.:51234 (interface 1)"); !ok || h != "Adas-Mac.local." || p != 51234 {
		t.Fatalf("a morning line: got %q %d %v", h, p, ok)
	}
	if _, _, ok := parseResolve(" v=1"); ok {
		t.Fatal("a TXT line was parsed as an address")
	}
}

func TestParseAddr(t *testing.T) {
	cases := map[string]string{
		"18:39:31.610  Add  40000002      14  PHP4R2LCPJ.local.                      10.0.0.138                                   4500": "10.0.0.138",
		"18:39:31.611  Add  40000002      14  PHP4R2LCPJ.local.                      FE80:0000:0000:0000:00E1:411C:C060:2723%en0  4500": "fe80::e1:411c:c060:2723%en0",
		"18:39:31.612  Add  40000002      14  PHP4R2LCPJ.local.                      2001:0DB8:0000:0000:0000:0000:0000:0001%<0>  4500": "2001:db8::1",
		" 7:02:11.400  Add  40000002      14  PHP4R2LCPJ.local.                      10.0.0.139                                   4500": "10.0.0.139",
	}
	for line, want := range cases {
		if got, ok := parseAddr(line); !ok || got != want {
			t.Errorf("%q: got %q %v, want %q", line, got, ok, want)
		}
	}
	for _, line := range []string{
		"18:39:31.612  Add  40000002      14  PHP4R2LCPJ.local.                      FE80:0000:0000:0000:0000:0000:0000:0001%<0>  4500",
		"18:39:31.612  Rmv  40000002      14  PHP4R2LCPJ.local.                      10.0.0.138  4500",
		"Timestamp     A/R  Flags         IF  Hostname                               Address                                      TTL",
	} {
		if got, ok := parseAddr(line); ok {
			t.Errorf("%q should be skipped, got %q", line, got)
		}
	}
}

func TestOrderAddrs(t *testing.T) {
	got := orderAddrs([]string{"::1", "fe80::1%en0", "127.0.0.1", "10.0.0.5", "10.0.0.5", "2001:db8::1"})
	want := "10.0.0.5 fe80::1%en0 2001:db8::1 ::1 127.0.0.1"
	if strings.Join(got, " ") != want {
		t.Fatalf("got %v, want %s", got, want)
	}
}

func TestCleanName(t *testing.T) {
	if got := cleanName("Ada\x1b[31m Mac"); got != "Ada[31m Mac" {
		t.Fatalf("got %q", got)
	}
	if got := cleanName(strings.Repeat("x", 200)); len(got) > 64 {
		t.Fatalf("name not shortened: %d", len(got))
	}
}

// TestBonjour advertises a short-lived test service on the local network, so it
// only runs when asked: MM_LINK_TEST_BONJOUR=1 go test -run Bonjour
func TestBonjour(t *testing.T) {
	if os.Getenv("MM_LINK_TEST_BONJOUR") != "1" {
		t.Skip("set MM_LINK_TEST_BONJOUR=1 to advertise a test service on this network")
	}
	if _, err := os.Stat(dnsSD); err != nil {
		t.Skip("no dns-sd here")
	}
	name := fmt.Sprintf("mm-link test %d", time.Now().UnixNano()%1000000)
	ln, err := listen("127.0.0.1", 0)
	must(t, err)
	defer ln.Close()
	port := ln.Addr().(*net.TCPAddr).Port
	stop, err := advertise(name, port)
	must(t, err)
	defer stop()
	ctx := context.Background()
	names, err := browse(ctx, 15*time.Second, 2*time.Second)
	must(t, err)
	if !contains(names, name) {
		t.Fatalf("%q was not found; saw %v", name, names)
	}
	addrs, err := resolve(ctx, name)
	must(t, err)
	suffix := ":" + strconv.Itoa(port)
	for _, a := range addrs {
		if !strings.HasSuffix(a, suffix) {
			t.Fatalf("address %q does not use port %d", a, port)
		}
	}
	if len(addrs) < 2 {
		t.Fatalf("no addresses were looked up: %v", addrs)
	}
}
