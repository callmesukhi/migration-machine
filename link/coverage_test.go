package main

import (
	"bytes"
	"crypto/sha256"
	"fmt"
	"io"
	"path/filepath"
	"strings"
	"testing"
)

func TestHomeReport(t *testing.T) {
	home, state := t.TempDir(), t.TempDir()
	t.Setenv("HOME", home)
	writeAt(t, home, "Clients/report", []byte("final"))
	row := fmt.Sprintf("VERIFIED\t%x\tClients/report\n", sha256.Sum256([]byte("final")))
	const header = "SKIP \"Downloads\": saved choice\n--- Destination files ---\n"
	for _, tc := range []struct {
		body, count string
		code        int
		text        string
	}{
		{header + row, "1", 0, "1 verified"},
		{header + row + row, "2", 1, ""},
		{header, "1", 1, ""},
		{"", "0", 1, ""},
		{"UNRESOLVED \"Library/Mail\": protected\n" + header + row, "1", 3, "1 unresolved"},
		{header + "KEPT\t-\tClients/report\n", "1", 3, "1 kept local"},
		{header + strings.Replace(row, "Clients/report", "Clients/missing", 1), "1", 3, "1 changed or missing"},
	} {
		writeAt(t, state, "report", []byte(tc.body))
		var out bytes.Buffer
		if got := checkHome([]string{filepath.Join(state, "report"), tc.count}, &out, io.Discard); got != tc.code || !strings.Contains(out.String(), tc.text) {
			t.Errorf("%q: %d, %s", tc.body, got, out.String())
		}
	}
}
