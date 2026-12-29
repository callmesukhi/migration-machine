package main

import (
	"bufio"
	"crypto/ecdh"
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"net"
	"strings"
)

// Pairing (see docs/TRANSFER.md for the reasoning):
//
//	sender -> receiver   hello{mode: pair, commit: SHA-256(label, A)}
//	receiver -> sender   reply{pub: B}
//	sender -> receiver   reveal{pub: A}          receiver checks it matches the commit
//
// Both sides then derive, from X25519(A, B) and a hash of everything exchanged, one
// AES-256 key per direction and two 6-digit codes. The receiver shows one code and the
// sender the other, and each user types the code from the OTHER screen. Because the
// sender committed to A before it saw B, a device in the middle cannot choose its keys
// so that both screens show codes it can predict: it gets one try in a million.
//
// A dropped connection is resumed without new codes: both sides keep a resume key
// from the pairing, run a fresh X25519 exchange, and prove they hold that key with an
// HMAC over the new exchange before any data moves.

const (
	magic    = "mm-link"
	modePair = "pair"
	modeBack = "resume"
)

type helloMsg struct {
	Magic   string `json:"magic"`
	V       int    `json:"v"`
	Mode    string `json:"mode"`
	Commit  []byte `json:"commit,omitempty"`
	Session []byte `json:"session,omitempty"`
	Pub     []byte `json:"pub,omitempty"`
	Nonce   []byte `json:"nonce,omitempty"`
}

type replyMsg struct {
	OK     bool   `json:"ok"`
	Reason string `json:"reason,omitempty"`
	Pub    []byte `json:"pub,omitempty"`
	Nonce  []byte `json:"nonce,omitempty"`
	MAC    []byte `json:"mac,omitempty"`
}

type revealMsg struct {
	Pub []byte `json:"pub,omitempty"`
	MAC []byte `json:"mac,omitempty"`
}

type role int

const (
	roleSender role = iota
	roleReceiver
)

// keys is what one pairing gives one side.
type keys struct {
	send, recv []byte
	shown      string // the code this Mac displays
	typed      string // the code the user must type here (the other Mac displays it)
	session    []byte // names the pairing when reconnecting
	resume     []byte // proves the pairing when reconnecting
}

func newKeyPair() (*ecdh.PrivateKey, []byte, error) {
	priv, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return nil, nil, err
	}
	return priv, priv.PublicKey().Bytes(), nil
}

func sharedSecret(priv *ecdh.PrivateKey, peer []byte) ([]byte, error) {
	if len(peer) != 32 {
		return nil, fatalf("the other side sent a malformed key")
	}
	pub, err := ecdh.X25519().NewPublicKey(peer)
	if err != nil {
		return nil, fatalf("the other side sent a malformed key")
	}
	s, err := priv.ECDH(pub)
	if err != nil {
		return nil, fatalf("the other side sent an unusable key")
	}
	return s, nil
}

func commitTo(pub []byte) []byte {
	return transcript("mm-link v1 commit", pub)
}

// transcript hashes a label and length-prefixed parts, so two different exchanges
// can never hash the same.
func transcript(label string, parts ...[]byte) []byte {
	h := sha256.New()
	h.Write([]byte(label))
	for _, p := range parts {
		var l [4]byte
		binary.BigEndian.PutUint32(l[:], uint32(len(p)))
		h.Write(l[:])
		h.Write(p)
	}
	return h.Sum(nil)
}

func expand(secret, salt []byte, info string, n int) []byte {
	b, err := hkdf.Key(sha256.New, secret, salt, "mm-link v1 "+info, n)
	if err != nil {
		panic(err) // only for a length HKDF cannot produce
	}
	return b
}

func codeFrom(b []byte) string {
	v := binary.BigEndian.Uint64(b) % 1000000
	return fmt.Sprintf("%03d %03d", v/1000, v%1000)
}

func deriveKeys(secret, th []byte, r role) *keys {
	s2r := expand(secret, th, "sender to receiver", 32)
	r2s := expand(secret, th, "receiver to sender", 32)
	codeR := codeFrom(expand(secret, th, "code shown by the receiver", 8))
	codeS := codeFrom(expand(secret, th, "code shown by the sender", 8))
	k := &keys{
		session: expand(secret, th, "session", 16),
		resume:  expand(secret, th, "resume", 32),
	}
	if r == roleSender {
		k.send, k.recv, k.shown, k.typed = s2r, r2s, codeS, codeR
	} else {
		k.send, k.recv, k.shown, k.typed = r2s, s2r, codeR, codeS
	}
	return k
}

func randomBytes(n int) []byte {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return b
}

func macOf(key []byte, label string, th []byte) []byte {
	m := hmac.New(sha256.New, key)
	m.Write([]byte(label))
	m.Write(th)
	return m.Sum(nil)
}

// pairSender runs the sender's side of a first pairing on a fresh connection.
func pairSender(conn net.Conn, r *bufio.Reader) (*keys, error) {
	priv, pub, err := newKeyPair()
	if err != nil {
		return nil, err
	}
	commit := commitTo(pub)
	if err := writeJSONFrame(conn, helloMsg{Magic: magic, V: protocolVersion, Mode: modePair, Commit: commit}); err != nil {
		return nil, err
	}
	var rep replyMsg
	if err := readJSONFrame(conn, r, &rep); err != nil {
		return nil, err
	}
	if !rep.OK {
		return nil, fatalf("the new Mac said no: %s", rep.Reason)
	}
	if err := writeJSONFrame(conn, revealMsg{Pub: pub}); err != nil {
		return nil, err
	}
	secret, err := sharedSecret(priv, rep.Pub)
	if err != nil {
		return nil, err
	}
	return deriveKeys(secret, transcript("mm-link v1 pair", commit, rep.Pub, pub), roleSender), nil
}

// pairReceiver answers a pair hello that was already read.
func pairReceiver(conn net.Conn, r *bufio.Reader, h helloMsg) (*keys, error) {
	if len(h.Commit) != sha256.Size {
		return nil, fatalf("the other side sent a malformed pairing request")
	}
	priv, pub, err := newKeyPair()
	if err != nil {
		return nil, err
	}
	if err := writeJSONFrame(conn, replyMsg{OK: true, Pub: pub}); err != nil {
		return nil, err
	}
	var rv revealMsg
	if err := readJSONFrame(conn, r, &rv); err != nil {
		return nil, err
	}
	if !hmac.Equal(commitTo(rv.Pub), h.Commit) {
		return nil, fatalf("the other side's key did not match the one it promised; it may not be your old Mac")
	}
	secret, err := sharedSecret(priv, rv.Pub)
	if err != nil {
		return nil, err
	}
	return deriveKeys(secret, transcript("mm-link v1 pair", h.Commit, pub, rv.Pub), roleReceiver), nil
}

func resumeTranscript(session, a, b, na, nb []byte) []byte {
	return transcript("mm-link v1 resume", session, a, b, na, nb)
}

// resumed derives fresh keys for a reconnection; the codes and the pairing's own
// session and resume keys stay as they were.
func resumed(paired *keys, secret, th []byte, r role) *keys {
	k := deriveKeys(append(append([]byte{}, secret...), paired.resume...), th, r)
	k.shown, k.typed, k.session, k.resume = paired.shown, paired.typed, paired.session, paired.resume
	return k
}

// resumeSender reconnects a pairing from the sender's side.
func resumeSender(conn net.Conn, r *bufio.Reader, paired *keys) (*keys, error) {
	priv, pub, err := newKeyPair()
	if err != nil {
		return nil, err
	}
	na := randomBytes(16)
	if err := writeJSONFrame(conn, helloMsg{Magic: magic, V: protocolVersion, Mode: modeBack, Session: paired.session, Pub: pub, Nonce: na}); err != nil {
		return nil, err
	}
	var rep replyMsg
	if err := readJSONFrame(conn, r, &rep); err != nil {
		return nil, err
	}
	if !rep.OK {
		return nil, fatalf("the new Mac no longer knows this transfer (%s); run send again: what already arrived is kept", rep.Reason)
	}
	if len(rep.Nonce) != 16 {
		return nil, fatalf("the new Mac sent a malformed reconnect answer")
	}
	th := resumeTranscript(paired.session, pub, rep.Pub, na, rep.Nonce)
	if !hmac.Equal(rep.MAC, macOf(paired.resume, "receiver", th)) {
		return nil, fatalf("the device that answered is not the new Mac this one paired with")
	}
	if err := writeJSONFrame(conn, revealMsg{MAC: macOf(paired.resume, "sender", th)}); err != nil {
		return nil, err
	}
	secret, err := sharedSecret(priv, rep.Pub)
	if err != nil {
		return nil, err
	}
	return resumed(paired, secret, th, roleSender), nil
}

// resumeReceiver answers a resume hello that was already read.
func resumeReceiver(conn net.Conn, r *bufio.Reader, h helloMsg, paired *keys) (*keys, error) {
	if !hmac.Equal(h.Session, paired.session) {
		_ = writeJSONFrame(conn, replyMsg{OK: false, Reason: "unknown transfer"})
		return nil, fatalf("a reconnect for a transfer this Mac does not know was refused")
	}
	if len(h.Nonce) != 16 {
		return nil, fatalf("a malformed reconnect request was refused")
	}
	priv, pub, err := newKeyPair()
	if err != nil {
		return nil, err
	}
	nb := randomBytes(16)
	th := resumeTranscript(paired.session, h.Pub, pub, h.Nonce, nb)
	if err := writeJSONFrame(conn, replyMsg{OK: true, Pub: pub, Nonce: nb, MAC: macOf(paired.resume, "receiver", th)}); err != nil {
		return nil, err
	}
	var rv revealMsg
	if err := readJSONFrame(conn, r, &rv); err != nil {
		return nil, err
	}
	if !hmac.Equal(rv.MAC, macOf(paired.resume, "sender", th)) {
		return nil, fatalf("a reconnect that could not prove it is the paired Mac was refused")
	}
	secret, err := sharedSecret(priv, h.Pub)
	if err != nil {
		return nil, err
	}
	return resumed(paired, secret, th, roleReceiver), nil
}

// normalizeCode keeps the digits of what the user typed.
func normalizeCode(s string) string {
	var b strings.Builder
	for _, r := range s {
		if r >= '0' && r <= '9' {
			b.WriteRune(r)
		}
	}
	return b.String()
}

func codesMatch(typed, want string) bool {
	t, w := normalizeCode(typed), normalizeCode(want)
	return len(t) == 6 && hmac.Equal([]byte(t), []byte(w))
}
