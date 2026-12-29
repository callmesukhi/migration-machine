package main

import (
	"bufio"
	"fmt"
	"io"
	"strconv"
	"strings"
	"time"
)

// ui prints to the terminal and reads the lines the user types. Lines are read in
// the background so that a wait for the user can also notice the other Mac stopping.
type ui struct {
	out   io.Writer
	lines chan string
}

func newUI(in io.Reader, out io.Writer) *ui {
	u := &ui{out: out, lines: make(chan string)}
	go func() {
		sc := bufio.NewScanner(in)
		for sc.Scan() {
			u.lines <- sc.Text()
		}
		close(u.lines)
	}()
	return u
}

func (u *ui) say(format string, a ...any) {
	if format == "" {
		fmt.Fprintln(u.out)
		return
	}
	fmt.Fprintf(u.out, "  "+format+"\n", a...)
}

func (u *ui) prompt(format string, a ...any) {
	fmt.Fprintf(u.out, "  "+format, a...)
}

// choose asks for a number from 1 to n; ok is false when input ends.
func (u *ui) choose(n int) (int, bool) {
	for {
		u.prompt("Which one? Type a number from 1 to %d: ", n)
		line, open := <-u.lines
		if !open {
			return 0, false
		}
		if i, err := strconv.Atoi(strings.TrimSpace(line)); err == nil && i >= 1 && i <= n {
			return i, true
		}
	}
}

const maxCodeTries = 3

// confirmCodes shows this Mac's code and asks for the other Mac's, then waits until
// the other user has typed this Mac's code too. Nothing is sent or written before.
// this and other are "old" or "new".
func confirmCodes(ch *channel, k *keys, u *ui, this, other string) error {
	peer := make(chan error, 1)
	go func() { peer <- ch.expect(msgCodeOK, nil) }()

	u.say("")
	u.say("On the %s Mac, type this code:  %s", other, k.shown)
	u.prompt("Type the code the %s Mac shows: ", other)

	lines := u.lines
	localOK, peerOK, tries := false, false, 0
	for !localOK || !peerOK {
		select {
		case err := <-peer:
			if err != nil {
				fmt.Fprintln(u.out)
				if isFatal(err) {
					return err
				}
				return fatalf("the connection to the %s Mac was lost before pairing finished; run it again on both Macs", other)
			}
			peerOK = true
		case line, open := <-lines:
			if !open {
				ch.abort("no code was typed on the " + this + " Mac")
				return fatalf("no code was typed, so nothing was sent")
			}
			if codesMatch(line, k.typed) {
				localOK = true
				lines = nil
				if err := ch.send(msgCodeOK, nil); err != nil {
					return fatalf("the connection to the %s Mac was lost before pairing finished; run it again on both Macs", other)
				}
				if !peerOK {
					u.say("Code accepted. Now type this Mac's code (%s) on the %s Mac.", k.shown, other)
				}
				continue
			}
			tries++
			if tries >= maxCodeTries {
				ch.abort("the code typed on the " + this + " Mac did not match")
				return fatalf("the codes did not match, so nothing was sent. If you typed them right, another device may have answered: stop both Macs and run them again")
			}
			u.say("That is not the code the %s Mac shows. Check its screen and try again.", other)
			u.prompt("Type the code the %s Mac shows: ", other)
		}
	}
	u.say("Paired. The connection is encrypted.")
	return nil
}

// progress prints how far a transfer is, at most every 10% or 5 seconds.
type progress struct {
	u     *ui
	verb  string
	total int64
	done  int64
	next  int
	last  time.Time
}

func newProgress(u *ui, verb string, total int64) *progress {
	return &progress{u: u, verb: verb, total: total, next: 10, last: time.Now()}
}

func (p *progress) add(n int) {
	p.done += int64(n)
	if p.total < 1<<20 || p.done >= p.total {
		return
	}
	pct := int(p.done * 100 / p.total)
	if pct >= p.next || time.Since(p.last) > 5*time.Second {
		p.u.say("%s %d%% (%s of %s)", p.verb, pct, humanBytes(p.done), humanBytes(p.total))
		p.next = (pct/10 + 1) * 10
		p.last = time.Now()
	}
}

func (p *progress) finish() {
	if p.total > 0 {
		p.u.say("%s 100%% (%s)", p.verb, humanBytes(p.total))
	}
}

// humanBytes uses decimal units, like Finder.
func humanBytes(n int64) string {
	const unit = 1000
	if n < unit {
		return fmt.Sprintf("%d bytes", n)
	}
	f, i := float64(n), 0
	units := []string{"KB", "MB", "GB", "TB"}
	for f /= unit; f >= unit && i < len(units)-1; i++ {
		f /= unit
	}
	return fmt.Sprintf("%.1f %s", f, units[i])
}
