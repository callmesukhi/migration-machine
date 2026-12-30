package main

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

// The test binary stands in for mm-link when MM_LINK_TEST_MAIN is set, so detach
// can be tested as a process of its own (it handles signals).
func TestMain(m *testing.M) {
	if os.Getenv("MM_LINK_TEST_MAIN") == "1" {
		main()
		return
	}
	os.Exit(m.Run())
}

func mmLink(args ...string) *exec.Cmd {
	cmd := exec.Command(os.Args[0], args...)
	cmd.Env = append(os.Environ(), "MM_LINK_TEST_MAIN=1")
	return cmd
}

func exitOf(t *testing.T, err error) int {
	t.Helper()
	if err == nil {
		return 0
	}
	var ee *exec.ExitError
	if !errors.As(err, &ee) {
		t.Fatal(err)
	}
	return ee.ExitCode()
}

func TestDetachRunsTheCommandOnItsOwn(t *testing.T) {
	if code := exitOf(t, mmLink("detach", "--", "/bin/sh", "-c", "exit 7").Run()); code != 7 {
		t.Errorf("exit code %d, want the command's 7", code)
	}
	// Its own session makes it the leader of its own process group.
	own := `test "$(ps -o pgid= -p $$ | tr -d ' ')" = "$$"`
	if code := exitOf(t, mmLink("detach", "--", "/bin/sh", "-c", own).Run()); code != 0 {
		t.Error("the command is not in a process group of its own")
	}
	cmd := mmLink("detach", "--", "/bin/sh", "-c", "if read x; then exit 1; fi")
	cmd.Stdin = strings.NewReader("typed\n")
	if code := exitOf(t, cmd.Run()); code != 0 {
		t.Error("the command could read what was typed")
	}
	if f, err := os.Open("/dev/tty"); err == nil {
		f.Close()
		if code := exitOf(t, mmLink("detach", "--", "/bin/sh", "-c", ": </dev/tty").Run()); code == 0 {
			t.Error("the command could open the terminal")
		}
	}
	if code := exitOf(t, mmLink("detach", "--").Run()); code != 2 {
		t.Errorf("detach without a command: exit %d, want 2", code)
	}
}

func TestDetachPassesOnTERM(t *testing.T) {
	dir := t.TempDir()
	ready, stopped := filepath.Join(dir, "ready"), filepath.Join(dir, "stopped")
	script := `trap 'echo yes > "$2"; exit 9' TERM; : > "$1"; while :; do sleep 0.05; done`
	cmd := mmLink("detach", "--", "/bin/sh", "-c", script, "sh", ready, stopped)
	must(t, cmd.Start())
	for i := 0; ; i++ {
		if _, err := os.Stat(ready); err == nil {
			break
		}
		if i > 500 {
			_ = cmd.Process.Kill()
			t.Fatal("the command never started")
		}
		time.Sleep(10 * time.Millisecond)
	}
	must(t, cmd.Process.Signal(syscall.SIGTERM))
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case err := <-done:
		if code := exitOf(t, err); code != 9 {
			t.Errorf("exit code %d, want the command's 9", code)
		}
	case <-time.After(10 * time.Second):
		_ = cmd.Process.Kill()
		t.Fatal("TERM did not stop the command")
	}
	if b, _ := os.ReadFile(stopped); strings.TrimSpace(string(b)) != "yes" {
		t.Error("the command did not get the TERM")
	}
}
