package main

import (
	"bufio"
	"bytes"
	"crypto/rand"
	"encoding/json"
	"net"
	"strings"
	"testing"
)

func tcpPair(t *testing.T) (net.Conn, net.Conn) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	got := make(chan net.Conn, 1)
	go func() {
		c, _ := ln.Accept()
		got <- c
	}()
	a, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	b := <-got
	t.Cleanup(func() { a.Close(); b.Close() })
	return a, b
}

type side struct {
	conn net.Conn
	r    *bufio.Reader
	k    *keys
	err  error
}

// pairOver runs a first pairing over a fresh connection pair.
func pairOver(t *testing.T) (snd, rcv side) {
	t.Helper()
	a, b := tcpPair(t)
	done := make(chan side, 1)
	go func() {
		r := bufio.NewReader(b)
		var h helloMsg
		if err := readJSONFrame(b, r, &h); err != nil {
			done <- side{err: err}
			return
		}
		k, err := pairReceiver(b, r, h)
		done <- side{conn: b, r: r, k: k, err: err}
	}()
	ra := bufio.NewReader(a)
	k, err := pairSender(a, ra)
	snd = side{conn: a, r: ra, k: k, err: err}
	rcv = <-done
	return snd, rcv
}

func TestPairingAgrees(t *testing.T) {
	s, r := pairOver(t)
	if s.err != nil || r.err != nil {
		t.Fatalf("pairing failed: %v / %v", s.err, r.err)
	}
	if !bytes.Equal(s.k.send, r.k.recv) || !bytes.Equal(s.k.recv, r.k.send) {
		t.Fatal("the two sides derived different keys")
	}
	if bytes.Equal(s.k.send, s.k.recv) {
		t.Fatal("both directions use the same key")
	}
	if s.k.shown != r.k.typed || r.k.shown != s.k.typed {
		t.Fatalf("codes do not line up: sender shows %s types %s; receiver shows %s types %s", s.k.shown, s.k.typed, r.k.shown, r.k.typed)
	}
	if !bytes.Equal(s.k.session, r.k.session) || !bytes.Equal(s.k.resume, r.k.resume) {
		t.Fatal("session or resume keys differ")
	}
	if len(normalizeCode(s.k.shown)) != 6 {
		t.Fatalf("code %q is not six digits", s.k.shown)
	}
}

// A device in the middle pairs separately with each Mac. The codes it causes each
// screen to show then belong to different pairings, so they do not match.
func TestMiddlemanCodesDoNotMatch(t *testing.T) {
	a, m1 := tcpPair(t)
	m2, b := tcpPair(t)
	type res struct {
		k   *keys
		err error
	}
	sender, middleAsReceiver, middleAsSender, receiver := make(chan res, 1), make(chan res, 1), make(chan res, 1), make(chan res, 1)
	go func() { k, err := pairSender(a, bufio.NewReader(a)); sender <- res{k, err} }()
	go func() {
		r := bufio.NewReader(m1)
		var h helloMsg
		_ = readJSONFrame(m1, r, &h)
		k, err := pairReceiver(m1, r, h)
		middleAsReceiver <- res{k, err}
	}()
	go func() { k, err := pairSender(m2, bufio.NewReader(m2)); middleAsSender <- res{k, err} }()
	go func() {
		r := bufio.NewReader(b)
		var h helloMsg
		_ = readJSONFrame(b, r, &h)
		k, err := pairReceiver(b, r, h)
		receiver <- res{k, err}
	}()
	s, r := <-sender, <-receiver
	<-middleAsReceiver
	<-middleAsSender
	if s.err != nil || r.err != nil {
		t.Fatalf("pairings failed: %v / %v", s.err, r.err)
	}
	// The user types what the new Mac shows into the old Mac, and the other way round.
	if s.k.typed == r.k.shown && r.k.typed == s.k.shown {
		t.Fatal("a middleman produced matching codes on both screens")
	}
}

func TestBrokenCommitmentIsRefused(t *testing.T) {
	a, b := tcpPair(t)
	done := make(chan error, 1)
	go func() {
		r := bufio.NewReader(b)
		var h helloMsg
		_ = readJSONFrame(b, r, &h)
		_, err := pairReceiver(b, r, h)
		done <- err
	}()
	_, pub1, _ := newKeyPair()
	_, pub2, _ := newKeyPair()
	ra := bufio.NewReader(a)
	_ = writeJSONFrame(a, helloMsg{Magic: magic, V: protocolVersion, Mode: modePair, Commit: commitTo(pub1)})
	var rep replyMsg
	_ = readJSONFrame(a, ra, &rep)
	_ = writeJSONFrame(a, revealMsg{Pub: pub2})
	if err := <-done; err == nil || !isFatal(err) {
		t.Fatalf("a key that differs from the commitment was accepted: %v", err)
	}
}

func resumeOver(t *testing.T, sk, rk *keys) (*keys, *keys, error, error) {
	t.Helper()
	a, b := tcpPair(t)
	done := make(chan side, 1)
	go func() {
		r := bufio.NewReader(b)
		var h helloMsg
		if err := readJSONFrame(b, r, &h); err != nil {
			done <- side{err: err}
			return
		}
		k, err := resumeReceiver(b, r, h, rk)
		done <- side{k: k, err: err}
	}()
	k, err := resumeSender(a, bufio.NewReader(a), sk)
	if err != nil {
		a.Close()
	}
	r := <-done
	return k, r.k, err, r.err
}

func TestResume(t *testing.T) {
	s, r := pairOver(t)
	ks, kr, es, er := resumeOver(t, s.k, r.k)
	if es != nil || er != nil {
		t.Fatalf("resume failed: %v / %v", es, er)
	}
	if !bytes.Equal(ks.send, kr.recv) || !bytes.Equal(ks.recv, kr.send) {
		t.Fatal("resumed keys differ")
	}
	if bytes.Equal(ks.send, s.k.send) {
		t.Fatal("a resumed connection reused the first connection's key")
	}

	// Knowing the session id is not enough: the resume key must be known too.
	thief := *s.k
	thief.resume = make([]byte, 32)
	_, _, es, er = resumeOver(t, &thief, r.k)
	if es == nil || er == nil {
		t.Fatalf("a resume without the resume key was accepted: %v / %v", es, er)
	}

	other := *s.k
	other.session = make([]byte, 16)
	_, _, es, _ = resumeOver(t, &other, r.k)
	if es == nil || !isFatal(es) || !strings.Contains(es.Error(), "no longer knows") {
		t.Fatalf("an unknown session was not refused clearly: %v", es)
	}
}

func channels(t *testing.T) (*channel, *channel) {
	t.Helper()
	a, b := tcpPair(t)
	k1, k2 := make([]byte, 32), make([]byte, 32)
	_, _ = rand.Read(k1)
	_, _ = rand.Read(k2)
	ca, err := newChannel(a, bufio.NewReader(a), &keys{send: k1, recv: k2})
	if err != nil {
		t.Fatal(err)
	}
	cb, err := newChannel(b, bufio.NewReader(b), &keys{send: k2, recv: k1})
	if err != nil {
		t.Fatal(err)
	}
	return ca, cb
}

func TestChannelRejectsTamperingAndReplay(t *testing.T) {
	ca, cb := channels(t)
	if err := ca.sendJSON(msgHello, helloInfo{Name: "x"}); err != nil {
		t.Fatal(err)
	}
	var h helloInfo
	if err := cb.expect(msgHello, &h); err != nil || h.Name != "x" {
		t.Fatalf("a good record was not read: %v", err)
	}

	// A record changed on the wire.
	sealed := ca.seal.Seal(nil, nonceFor(ca.sendSeq), []byte{msgData, 1, 2, 3}, nil)
	sealed[len(sealed)-1] ^= 1
	_ = writeFrame(ca.conn, sealed)
	if _, _, err := cb.recv(); err != errIntegrity {
		t.Fatalf("a changed record was accepted: %v", err)
	}

	// A record played twice.
	ca2, cb2 := channels(t)
	rec := ca2.seal.Seal(nil, nonceFor(0), []byte{msgData, 9}, nil)
	_ = writeFrame(ca2.conn, rec)
	_ = writeFrame(ca2.conn, rec)
	if _, _, err := cb2.recv(); err != nil {
		t.Fatal(err)
	}
	if _, _, err := cb2.recv(); err != errIntegrity {
		t.Fatalf("a replayed record was accepted: %v", err)
	}
}

func TestAbortCarriesReason(t *testing.T) {
	ca, cb := channels(t)
	ca.abort("disk full")
	_, _, err := cb.recv()
	if err == nil || !isFatal(err) || !strings.Contains(err.Error(), "disk full") {
		t.Fatalf("abort reason lost: %v", err)
	}
}

func TestOversizedFrameIsRefused(t *testing.T) {
	var b bytes.Buffer
	b.Write([]byte{0x7f, 0, 0, 0})
	if _, err := readFrame(&b, handshakeLimit); err == nil || !isFatal(err) {
		t.Fatalf("a 2 GB frame header was accepted: %v", err)
	}
}

func TestCodesMatch(t *testing.T) {
	for _, typed := range []string{"482913", "482 913", " 482-913 ", "48 29 13"} {
		if !codesMatch(typed, "482 913") {
			t.Errorf("%q should match", typed)
		}
	}
	for _, typed := range []string{"", "48291", "4829130", "482 914", "abc"} {
		if codesMatch(typed, "482 913") {
			t.Errorf("%q should not match", typed)
		}
	}
}

func TestHelloJSONIsSmall(t *testing.T) {
	_, pub, _ := newKeyPair()
	b, _ := json.Marshal(helloMsg{Magic: magic, V: 1, Mode: modeBack, Session: make([]byte, 16), Pub: pub, Nonce: make([]byte, 16)})
	if len(b) > handshakeLimit {
		t.Fatalf("hello is %d bytes", len(b))
	}
}
