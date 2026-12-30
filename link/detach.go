//go:build unix

package main

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"syscall"
)

// detach runs a command in a session of its own (setsid), so it has no terminal:
// sudo finds none to ask for a password on and fails instead, and Ctrl-C in the
// terminal does not reach it. INT, TERM and HUP sent to mm-link are passed on to
// the command's whole process group. It returns the command's exit code, or 128
// plus the signal that stopped it.
func detach(args []string, errw io.Writer) int {
	if len(args) > 0 && args[0] == "--" {
		args = args[1:]
	}
	if len(args) == 0 {
		fmt.Fprint(errw, usage)
		return 2
	}
	sig := make(chan os.Signal, 4)
	signal.Notify(sig, syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP)
	defer signal.Stop(sig)
	cmd := exec.Command(args[0], args[1:]...)
	cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		fmt.Fprintf(errw, "ERROR: cannot run %s: %v\n", args[0], err)
		return 127
	}
	stop := make(chan struct{})
	go func() {
		for {
			select {
			case s := <-sig:
				_ = syscall.Kill(-cmd.Process.Pid, s.(syscall.Signal))
			case <-stop:
				return
			}
		}
	}()
	err := cmd.Wait()
	close(stop)
	if err == nil {
		return 0
	}
	var ee *exec.ExitError
	if errors.As(err, &ee) {
		if ws, ok := ee.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
			return 128 + int(ws.Signal())
		}
		return ee.ExitCode()
	}
	fmt.Fprintf(errw, "ERROR: %v\n", err)
	return 1
}
