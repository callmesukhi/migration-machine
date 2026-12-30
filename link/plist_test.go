package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"testing"
	"time"
)

func wantSample(t *testing.T, v any) {
	t.Helper()
	want := map[string]any{
		"CFBundleIdentifier":         "com.example.Sample",
		"CFBundleShortVersionString": "2.4.1",
		"Name":                       "Café ☕ & tea",
		"Count":                      int64(42),
		"Negative":                   int64(-7),
		"Big":                        int64(1 << 40),
		"Ratio":                      1.5,
		"On":                         true,
		"Off":                        false,
		"When":                       time.Date(2024, 5, 20, 6, 28, 57, 0, time.UTC),
		"Blob":                       []byte("hello plist"),
		"List":                       []any{"one", int64(2), map[string]any{"Deep": "yes"}, []any{}},
		"Empty":                      map[string]any{},
	}
	m, ok := v.(map[string]any)
	if !ok {
		t.Fatalf("top value is %T, want a dictionary", v)
	}
	for k, w := range want {
		got := m[k]
		if tm, ok := got.(time.Time); ok {
			got = tm.UTC()
		}
		if !reflect.DeepEqual(got, w) {
			t.Errorf("%s = %#v, want %#v", k, got, w)
		}
	}
	if len(m) != len(want) {
		t.Errorf("%d keys, want %d", len(m), len(want))
	}
}

// The binary fixture was made from the XML one by macOS's plutil, so both readers
// are checked against Apple's own encoder.
func TestPlistXMLAndBinaryAgree(t *testing.T) {
	for _, name := range []string{"sample.xml", "sample.bin"} {
		t.Run(name, func(t *testing.T) {
			v, err := readPlistFile(filepath.Join("testdata", "plist", name))
			if err != nil {
				t.Fatal(err)
			}
			wantSample(t, v)
			if plistString(v, "CFBundleIdentifier") != "com.example.Sample" {
				t.Error("plistString did not find the bundle id")
			}
			if on, ok := plistBool(v, "On"); !on || !ok {
				t.Error("plistBool(On) is not true")
			}
			if on, ok := plistBool(v, "Count"); !on || !ok {
				t.Error("a number is not read as yes")
			}
			if _, ok := plistBool(v, "Missing"); ok {
				t.Error("a missing key reads as present")
			}
		})
	}
}

// Every truncation and every single-byte change of a valid file must give an error
// or a value, never a panic or a hang.
func TestPlistDamagedFilesAreRefused(t *testing.T) {
	for _, name := range []string{"sample.xml", "sample.bin"} {
		b, err := os.ReadFile(filepath.Join("testdata", "plist", name))
		if err != nil {
			t.Fatal(err)
		}
		for n := 0; n < len(b); n++ {
			if _, err := parsePlist(b[:n]); err == nil && name == "sample.bin" {
				t.Errorf("%s cut to %d bytes was accepted", name, n)
			}
		}
		for i := range b {
			for _, x := range []byte{0x00, 0xFF, b[i] ^ 0x80, b[i] + 1} {
				c := bytes.Clone(b)
				c[i] = x
				_, _ = parsePlist(c)
			}
		}
	}
}

// bplistOf builds a binary plist from raw objects: refs are one byte, offsets one byte.
func bplistOf(top int, objects ...[]byte) []byte {
	var b bytes.Buffer
	b.WriteString("bplist00")
	var offs []byte
	for _, o := range objects {
		offs = append(offs, byte(b.Len()))
		b.Write(o)
	}
	table := b.Len()
	b.Write(offs)
	t := make([]byte, 32)
	t[6], t[7] = 1, 1
	binary.BigEndian.PutUint64(t[8:], uint64(len(objects)))
	binary.BigEndian.PutUint64(t[16:], uint64(top))
	binary.BigEndian.PutUint64(t[24:], uint64(table))
	b.Write(t)
	return b.Bytes()
}

// A small file that refers to one big string many times must not cost memory for
// each reference: the string is decoded once.
func TestPlistRepeatedReferencesAreShared(t *testing.T) {
	const refs, size = 400, 256 << 10
	var b bytes.Buffer
	b.WriteString("bplist00")
	offs := []uint32{uint32(b.Len())}
	b.Write([]byte{0xAF, 0x11, byte(refs >> 8), byte(refs & 0xFF)}) // an array of refs values
	b.Write(bytes.Repeat([]byte{0x01}, refs))                       // each one is object 1
	offs = append(offs, uint32(b.Len()))
	b.Write([]byte{0x5F, 0x12, 0, 0, 0, 0})
	binary.BigEndian.PutUint32(b.Bytes()[b.Len()-4:], size)
	b.Write(bytes.Repeat([]byte{'x'}, size))
	table := b.Len()
	for _, o := range offs {
		b.Write(binary.BigEndian.AppendUint32(nil, o))
	}
	tr := make([]byte, 32)
	tr[6], tr[7] = 4, 1
	binary.BigEndian.PutUint64(tr[8:], uint64(len(offs)))
	binary.BigEndian.PutUint64(tr[24:], uint64(table))
	b.Write(tr)

	var before, after runtime.MemStats
	runtime.ReadMemStats(&before)
	v, err := parsePlist(b.Bytes())
	runtime.ReadMemStats(&after)
	if err != nil {
		t.Fatal(err)
	}
	list, ok := v.([]any)
	if !ok || len(list) != refs || list[refs-1] != strings.Repeat("x", size) {
		t.Fatalf("decoded %T of %d", v, len(list))
	}
	if used := after.TotalAlloc - before.TotalAlloc; used > 8<<20 {
		t.Errorf("decoding a %d-byte file allocated %d bytes", b.Len(), used)
	}
}

func TestPlistHostileBinaries(t *testing.T) {
	cases := map[string][]byte{
		// An array that contains itself.
		"cycle": bplistOf(0, []byte{0xA1, 0x00}),
		// A dictionary claiming a huge number of entries.
		"huge count": bplistOf(0, []byte{0xDF, 0x13, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF}),
		// A reference to an object that does not exist.
		"bad ref": bplistOf(0, []byte{0xA1, 0x05}),
		// A key that is a number, not text.
		"number key": bplistOf(0, []byte{0xD1, 0x01, 0x01}, []byte{0x10, 0x07}),
		// A string longer than the file.
		"long string": bplistOf(0, []byte{0x5F, 0x10, 0xFF, 'a'}),
	}
	for name, b := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := parsePlist(b); !errors.Is(err, errPlist) {
				t.Fatalf("err = %v, want a refusal", err)
			}
		})
	}
	// Each level holds the next one twice: 2^40 values if expanded, so it must stop.
	var objs [][]byte
	for i := 0; i < 40; i++ {
		objs = append(objs, []byte{0xA2, byte(i + 1), byte(i + 1)})
	}
	objs = append(objs, []byte{0x09})
	if _, err := parsePlist(bplistOf(0, objs...)); !errors.Is(err, errPlist) {
		t.Fatalf("a value expanding to 2^40 copies: err = %v, want a refusal", err)
	}
	if v, err := parsePlist(bplistOf(0, []byte{0x09})); err != nil || v != true {
		t.Fatalf("a minimal valid file: %v, %v", v, err)
	}
}

func TestPlistHostileXML(t *testing.T) {
	deep := strings.Repeat("<array>", plistMaxDepth+5) + strings.Repeat("</array>", plistMaxDepth+5)
	cases := map[string]string{
		"not a plist":     `<html><body/></html>`,
		"too deep":        `<plist>` + deep + `</plist>`,
		"key alone":       `<plist><key>a</key></plist>`,
		"key then key":    `<plist><dict><key>a</key><key>b</key><string>x</string></dict></plist>`,
		"value no key":    `<plist><dict><string>x</string></dict></plist>`,
		"bad integer":     `<plist><integer>12x</integer></plist>`,
		"unknown element": `<plist><thing/></plist>`,
		"unclosed":        `<plist><dict><key>a</key><string>x</string>`,
	}
	for name, s := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := parsePlist([]byte(s)); !errors.Is(err, errPlist) {
				t.Fatalf("err = %v, want a refusal", err)
			}
		})
	}
}

func TestReadPlistFileOnlyReadsRegularFiles(t *testing.T) {
	dir := t.TempDir()
	if _, err := readPlistFile(dir); err == nil {
		t.Fatal("a folder was read as a property list")
	}
	big := filepath.Join(dir, "big.plist")
	if err := os.WriteFile(big, make([]byte, plistMaxFile+1), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := readPlistFile(big); !errors.Is(err, errPlist) {
		t.Fatalf("an oversized file: err = %v, want a refusal", err)
	}
}

func FuzzParsePlist(f *testing.F) {
	for _, name := range []string{"sample.xml", "sample.bin"} {
		b, err := os.ReadFile(filepath.Join("testdata", "plist", name))
		if err != nil {
			f.Fatal(err)
		}
		f.Add(b)
	}
	f.Fuzz(func(t *testing.T, b []byte) { _, _ = parsePlist(b) })
}
