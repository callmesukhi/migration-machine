package main

import (
	"bufio"
	"crypto/aes"
	"crypto/cipher"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"time"
)

// Every message is a frame: a 4-byte big-endian length, then that many bytes.
// Before pairing, frames hold plain JSON (the key exchange). After it, each frame is
// one record sealed with AES-256-GCM: a type byte, then the body.
const (
	handshakeLimit = 4 << 10
	bodyLimit      = 1 << 20
	recordLimit    = 1 + bodyLimit + 16
	chunkSize      = 256 << 10
)

// Record types.
const (
	msgHello   = 'h' // helloInfo: the Mac's name and version
	msgCodeOK  = 'c' // the user typed the other Mac's code correctly
	msgAbort   = 'x' // abortMsg: the other side stopped
	msgList    = 'm' // listMsg: a batch of folder entries
	msgListEnd = 'M' // listEnd: the fingerprint and how many entries were sent
	msgNeed    = 'n' // needMsg: a batch of files the receiver still needs
	msgNeedEnd = 'N'
	msgFile    = 'f' // fileMsg: the next file's data follows, from an offset
	msgData    = 'd' // raw file bytes
	msgFileEnd = 'e'
	msgDone    = 'q' // every needed file was sent
	msgResult  = 'k' // resultMsg: the receiver checked and kept everything
)

var (
	handshakeTimeout = 30 * time.Second
	idleTimeout      = 2 * time.Minute
)

// fatalError is a problem that reconnecting cannot fix: a refusal, a mismatch, an
// unexpected message. Any other error from the connection is a dropped network.
type fatalError struct {
	msg  string
	code int
}

func (e *fatalError) Error() string { return e.msg }

func fatalf(format string, a ...any) error {
	return &fatalError{msg: fmt.Sprintf(format, a...), code: 1}
}

// refusef is a fatal error that means "nothing was done": exit code 2.
func refusef(format string, a ...any) error {
	return &fatalError{msg: fmt.Sprintf(format, a...), code: 2}
}

func isFatal(err error) bool {
	var f *fatalError
	return errors.As(err, &f)
}

func exitCode(err error) int {
	var f *fatalError
	if errors.As(err, &f) {
		return f.code
	}
	return 1
}

var errIntegrity = errors.New("a message from the other Mac failed its integrity check, so it was dropped")

func writeFrame(w io.Writer, b []byte) error {
	var hdr [4]byte
	binary.BigEndian.PutUint32(hdr[:], uint32(len(b)))
	if _, err := w.Write(hdr[:]); err != nil {
		return err
	}
	_, err := w.Write(b)
	return err
}

func readFrame(r io.Reader, limit int) ([]byte, error) {
	var hdr [4]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return nil, err
	}
	n := binary.BigEndian.Uint32(hdr[:])
	if int64(n) > int64(limit) {
		return nil, fatalf("the other side sent a message that is too large (%d bytes); it is not migration-machine, or a different version", n)
	}
	b := make([]byte, n)
	if _, err := io.ReadFull(r, b); err != nil {
		return nil, err
	}
	return b, nil
}

func writeJSONFrame(conn net.Conn, v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	_ = conn.SetWriteDeadline(time.Now().Add(handshakeTimeout))
	return writeFrame(conn, b)
}

func readJSONFrame(conn net.Conn, r *bufio.Reader, v any) error {
	_ = conn.SetReadDeadline(time.Now().Add(handshakeTimeout))
	b, err := readFrame(r, handshakeLimit)
	if err != nil {
		return err
	}
	if err := json.Unmarshal(b, v); err != nil {
		return fatalf("the other side is not migration-machine, or a different version")
	}
	return nil
}

// channel is the encrypted connection after pairing. Each direction has its own key
// and a message counter as the nonce, so a record cannot be replayed, reordered,
// dropped or changed without the next read failing.
type channel struct {
	conn    net.Conn
	r       *bufio.Reader
	w       *bufio.Writer
	seal    cipher.AEAD
	open    cipher.AEAD
	sendSeq uint64
	recvSeq uint64
	// idle limits how long a read or write may wait once the transfer runs; zero
	// while the users are typing codes.
	idle time.Duration
}

func newChannel(conn net.Conn, r *bufio.Reader, k *keys) (*channel, error) {
	seal, err := newGCM(k.send)
	if err != nil {
		return nil, err
	}
	open, err := newGCM(k.recv)
	if err != nil {
		return nil, err
	}
	return &channel{conn: conn, r: r, w: bufio.NewWriterSize(conn, 64<<10), seal: seal, open: open}, nil
}

func newGCM(key []byte) (cipher.AEAD, error) {
	b, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	return cipher.NewGCM(b)
}

func nonceFor(seq uint64) []byte {
	n := make([]byte, 12)
	binary.BigEndian.PutUint64(n[4:], seq)
	return n
}

func (c *channel) deadline() time.Time {
	if c.idle > 0 {
		return time.Now().Add(c.idle)
	}
	return time.Time{}
}

func (c *channel) send(t byte, body []byte) error {
	return c.sendBy(t, body, c.deadline())
}

func (c *channel) sendBy(t byte, body []byte, deadline time.Time) error {
	if len(body) > bodyLimit {
		return fatalf("internal error: a message of %d bytes is too large", len(body))
	}
	plain := make([]byte, 1+len(body))
	plain[0] = t
	copy(plain[1:], body)
	sealed := c.seal.Seal(nil, nonceFor(c.sendSeq), plain, nil)
	c.sendSeq++
	_ = c.conn.SetWriteDeadline(deadline)
	if err := writeFrame(c.w, sealed); err != nil {
		return err
	}
	return c.w.Flush()
}

func (c *channel) sendJSON(t byte, v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return c.send(t, b)
}

// recv returns the next record. An abort from the other side comes back as a fatal
// error carrying its reason.
func (c *channel) recv() (byte, []byte, error) {
	return c.recvBy(c.deadline())
}

func (c *channel) recvBy(deadline time.Time) (byte, []byte, error) {
	_ = c.conn.SetReadDeadline(deadline)
	sealed, err := readFrame(c.r, recordLimit)
	if err != nil {
		return 0, nil, err
	}
	plain, err := c.open.Open(nil, nonceFor(c.recvSeq), sealed, nil)
	if err != nil {
		return 0, nil, errIntegrity
	}
	c.recvSeq++
	if len(plain) == 0 {
		return 0, nil, fatalf("the other Mac sent an empty message")
	}
	if plain[0] == msgAbort {
		var a abortMsg
		_ = json.Unmarshal(plain[1:], &a)
		if a.Reason == "" {
			a.Reason = "no reason given"
		}
		return 0, nil, fatalf("the other Mac stopped: %s", a.Reason)
	}
	return plain[0], plain[1:], nil
}

// expect reads one record of type t and decodes its JSON body into v (unless nil).
func (c *channel) expect(t byte, v any) error {
	got, body, err := c.recv()
	if err != nil {
		return err
	}
	if got != t {
		return fatalf("the other Mac sent something unexpected (%q where %q was expected)", got, t)
	}
	if v != nil {
		if err := json.Unmarshal(body, v); err != nil {
			return fatalf("the other Mac sent a message that could not be read")
		}
	}
	return nil
}

// abort tells the other side why this side is stopping. Best effort: the
// connection may already be gone.
func (c *channel) abort(reason string) {
	b, err := json.Marshal(abortMsg{Reason: reason})
	if err == nil {
		_ = c.sendBy(msgAbort, b, time.Now().Add(5*time.Second))
	}
}

// linger closes this side for writing and waits briefly for the other side to hang
// up, so that the abort just sent is read before the connection is torn down.
// Only for a connection nothing else is reading.
func (c *channel) linger() {
	if tc, ok := c.conn.(interface{ CloseWrite() error }); ok {
		_ = tc.CloseWrite()
	}
	_ = c.conn.SetReadDeadline(time.Now().Add(2 * time.Second))
	_, _ = io.Copy(io.Discard, c.conn)
}

type abortMsg struct {
	Reason string `json:"reason"`
}

type helloInfo struct {
	Name    string `json:"name"`
	Version string `json:"version"`
}
