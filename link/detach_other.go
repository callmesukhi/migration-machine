//go:build !unix

package main

import (
	"fmt"
	"io"
)

func detach(_ []string, errw io.Writer) int {
	fmt.Fprintln(errw, "ERROR: detach needs macOS or another Unix")
	return 1
}
