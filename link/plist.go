package main

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"strconv"
	"strings"
	"time"
	"unicode/utf16"
)

// A small reader for property lists (Info.plist, preference files), binary or XML.
// It reads files written by other apps, so every count and offset is checked
// against the file before it is used, and nesting and size are bounded.
// Values: map[string]any, []any, string, int64, float64, bool, []byte, time.Time.

const (
	plistMaxFile  = 8 << 20
	plistMaxDepth = 128
	plistMaxNodes = 1 << 20
)

var errPlist = errors.New("not a valid property list")

func plistErr(format string, a ...any) error {
	return fmt.Errorf("%w: %s", errPlist, fmt.Sprintf(format, a...))
}

// readPlistFile reads and decodes a property list of at most plistMaxFile bytes.
func readPlistFile(path string) (any, error) {
	// Only a regular file: opening a FIFO planted in an app bundle would hang.
	if fi, err := os.Stat(path); err != nil {
		return nil, err
	} else if !fi.Mode().IsRegular() {
		return nil, plistErr("not a regular file")
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	b, err := io.ReadAll(io.LimitReader(f, plistMaxFile+1))
	if err != nil {
		return nil, err
	}
	if len(b) > plistMaxFile {
		return nil, plistErr("larger than %d bytes", plistMaxFile)
	}
	return parsePlist(b)
}

func parsePlist(b []byte) (any, error) {
	if bytes.HasPrefix(b, []byte("bplist00")) {
		return parseBinaryPlist(b)
	}
	return parseXMLPlist(b)
}

// plistString returns a string value from a dictionary, or "".
func plistString(v any, key string) string {
	m, _ := v.(map[string]any)
	s, _ := m[key].(string)
	return s
}

// plistBool reads a yes/no value that may be stored as a boolean or a number.
func plistBool(v any, key string) (val, ok bool) {
	m, _ := v.(map[string]any)
	switch x := m[key].(type) {
	case bool:
		return x, true
	case int64:
		return x != 0, true
	case float64:
		return x != 0, true
	}
	return false, false
}

// ---------------------------------------------------------------------------
// Binary: "bplist00", objects, an offset table, and a 32-byte trailer.

type bplist struct {
	b        []byte
	offsets  []uint64
	refSize  int
	nodes    int
	visiting map[uint64]bool
	// Text and data are decoded once and shared: a file may refer to one big
	// string many times, and decoding it again each time could use far more
	// memory than the file's size.
	leaves map[uint64]any
}

func parseBinaryPlist(b []byte) (any, error) {
	if len(b) < 8+32 {
		return nil, plistErr("too short")
	}
	t := b[len(b)-32:]
	offSize, refSize := int(t[6]), int(t[7])
	num := binary.BigEndian.Uint64(t[8:16])
	top := binary.BigEndian.Uint64(t[16:24])
	tableAt := binary.BigEndian.Uint64(t[24:32])
	end := uint64(len(b) - 32)
	if offSize < 1 || offSize > 8 || refSize < 1 || refSize > 8 {
		return nil, plistErr("bad trailer")
	}
	if num == 0 || num > end || top >= num || tableAt < 8 || tableAt > end ||
		num > (end-tableAt)/uint64(offSize) {
		return nil, plistErr("bad trailer")
	}
	p := &bplist{b: b, refSize: refSize, visiting: map[uint64]bool{}, leaves: map[uint64]any{}}
	p.offsets = make([]uint64, num)
	for i := range p.offsets {
		at := tableAt + uint64(i*offSize)
		o := readUintBE(b[at : at+uint64(offSize)])
		if o < 8 || o >= tableAt {
			return nil, plistErr("object %d is outside the file", i)
		}
		p.offsets[i] = o
	}
	return p.object(top, 0)
}

func readUintBE(b []byte) uint64 {
	var v uint64
	for _, c := range b {
		v = v<<8 | uint64(c)
	}
	return v
}

// take returns n bytes at off, or an error when they are not all in the file.
func (p *bplist) take(off, n uint64) ([]byte, error) {
	if off > uint64(len(p.b)) || n > uint64(len(p.b))-off {
		return nil, plistErr("runs past the end of the file")
	}
	return p.b[off : off+n], nil
}

// count reads the length that follows a marker: the low nibble, or an integer
// object after it when the nibble is 0xF. It returns where the contents start.
func (p *bplist) count(off uint64, nib byte) (uint64, uint64, error) {
	if nib != 0x0F {
		return uint64(nib), off + 1, nil
	}
	m, err := p.take(off+1, 1)
	if err != nil {
		return 0, 0, err
	}
	if m[0]>>4 != 0x1 || m[0]&0x0F > 3 {
		return 0, 0, plistErr("bad length")
	}
	size := uint64(1) << (m[0] & 0x0F)
	v, err := p.take(off+2, size)
	if err != nil {
		return 0, 0, err
	}
	return readUintBE(v), off + 2 + size, nil
}

func (p *bplist) ref(off uint64, i uint64) (uint64, error) {
	r, err := p.take(off+i*uint64(p.refSize), uint64(p.refSize))
	if err != nil {
		return 0, err
	}
	v := readUintBE(r)
	if v >= uint64(len(p.offsets)) {
		return 0, plistErr("reference to a missing object")
	}
	return v, nil
}

func (p *bplist) object(idx uint64, depth int) (any, error) {
	if depth > plistMaxDepth {
		return nil, plistErr("nested too deeply")
	}
	if p.nodes++; p.nodes > plistMaxNodes {
		return nil, plistErr("too many values")
	}
	if p.visiting[idx] {
		return nil, plistErr("an object contains itself")
	}
	if v, ok := p.leaves[idx]; ok {
		return v, nil
	}
	off := p.offsets[idx]
	m, err := p.take(off, 1)
	if err != nil {
		return nil, err
	}
	kind, nib := m[0]>>4, m[0]&0x0F
	switch kind {
	case 0x0:
		switch nib {
		case 0x8:
			return false, nil
		case 0x9:
			return true, nil
		}
		return nil, plistErr("unsupported value %#x", m[0])
	case 0x1:
		if nib > 4 {
			return nil, plistErr("bad integer")
		}
		v, err := p.take(off+1, 1<<nib)
		if err != nil {
			return nil, err
		}
		if nib == 4 {
			v = v[8:] // 128-bit: keep the low 64 bits
		}
		return int64(readUintBE(v)), nil
	case 0x2:
		switch nib {
		case 2:
			v, err := p.take(off+1, 4)
			if err != nil {
				return nil, err
			}
			return float64(math.Float32frombits(binary.BigEndian.Uint32(v))), nil
		case 3:
			v, err := p.take(off+1, 8)
			if err != nil {
				return nil, err
			}
			return math.Float64frombits(binary.BigEndian.Uint64(v)), nil
		}
		return nil, plistErr("bad real number")
	case 0x3:
		if nib != 3 {
			return nil, plistErr("bad date")
		}
		v, err := p.take(off+1, 8)
		if err != nil {
			return nil, err
		}
		return plistDate(math.Float64frombits(binary.BigEndian.Uint64(v))), nil
	case 0x4, 0x5, 0x6:
		n, at, err := p.count(off, nib)
		if err != nil {
			return nil, err
		}
		size := n
		if kind == 0x6 {
			if n > uint64(len(p.b))/2 {
				return nil, plistErr("runs past the end of the file")
			}
			size = n * 2
		}
		v, err := p.take(at, size)
		if err != nil {
			return nil, err
		}
		var leaf any
		switch kind {
		case 0x4:
			leaf = bytes.Clone(v)
		case 0x5:
			leaf = string(v)
		default:
			u := make([]uint16, n)
			for i := range u {
				u[i] = binary.BigEndian.Uint16(v[2*i:])
			}
			leaf = string(utf16.Decode(u))
		}
		p.leaves[idx] = leaf
		return leaf, nil
	case 0x8:
		v, err := p.take(off+1, uint64(nib)+1)
		if err != nil {
			return nil, err
		}
		return int64(readUintBE(v)), nil
	case 0xA, 0xC, 0xD:
		n, at, err := p.count(off, nib)
		if err != nil {
			return nil, err
		}
		if n > uint64(len(p.b)) {
			return nil, plistErr("runs past the end of the file")
		}
		refs := n
		if kind == 0xD {
			refs = 2 * n
		}
		if _, err := p.take(at, refs*uint64(p.refSize)); err != nil {
			return nil, err
		}
		capHint := int(min(n, 1024))
		p.visiting[idx] = true
		defer delete(p.visiting, idx)
		if kind != 0xD {
			out := make([]any, 0, capHint)
			for i := uint64(0); i < n; i++ {
				r, err := p.ref(at, i)
				if err != nil {
					return nil, err
				}
				v, err := p.object(r, depth+1)
				if err != nil {
					return nil, err
				}
				out = append(out, v)
			}
			return out, nil
		}
		out := make(map[string]any, capHint)
		for i := uint64(0); i < n; i++ {
			kr, err := p.ref(at, i)
			if err != nil {
				return nil, err
			}
			vr, err := p.ref(at, n+i)
			if err != nil {
				return nil, err
			}
			k, err := p.object(kr, depth+1)
			if err != nil {
				return nil, err
			}
			ks, ok := k.(string)
			if !ok {
				return nil, plistErr("a dictionary key is not text")
			}
			v, err := p.object(vr, depth+1)
			if err != nil {
				return nil, err
			}
			out[ks] = v
		}
		return out, nil
	}
	return nil, plistErr("unsupported value %#x", m[0])
}

var plistEpoch = time.Date(2001, 1, 1, 0, 0, 0, 0, time.UTC)

func plistDate(sec float64) time.Time {
	if math.IsNaN(sec) || math.IsInf(sec, 0) || math.Abs(sec) > 1e15 {
		return plistEpoch
	}
	return plistEpoch.Add(time.Duration(sec * float64(time.Second)))
}

// ---------------------------------------------------------------------------
// XML: <plist><dict><key>..</key><string>..</string>...</dict></plist>

func parseXMLPlist(b []byte) (any, error) {
	d := xml.NewDecoder(bytes.NewReader(b))
	d.Strict = true
	nodes := 0
	for {
		tok, err := d.Token()
		if err != nil {
			return nil, plistErr("no <plist> element")
		}
		if se, ok := tok.(xml.StartElement); ok {
			if se.Name.Local != "plist" {
				return nil, plistErr("no <plist> element")
			}
			break
		}
	}
	v, end, err := xmlValue(d, 0, &nodes)
	if err != nil {
		return nil, err
	}
	if end {
		return nil, plistErr("empty <plist>")
	}
	if _, ok := v.(xmlKey); ok {
		return nil, plistErr("<key> outside a <dict>")
	}
	return v, nil
}

// xmlValue reads the next value; end is true when its parent's closing tag came first.
func xmlValue(d *xml.Decoder, depth int, nodes *int) (v any, end bool, err error) {
	if depth > plistMaxDepth {
		return nil, false, plistErr("nested too deeply")
	}
	for {
		tok, err := d.Token()
		if err != nil {
			return nil, false, plistErr("%v", err)
		}
		switch t := tok.(type) {
		case xml.EndElement:
			return nil, true, nil
		case xml.StartElement:
			if *nodes++; *nodes > plistMaxNodes {
				return nil, false, plistErr("too many values")
			}
			v, err := xmlElement(d, t.Name.Local, depth, nodes)
			return v, false, err
		}
	}
}

func xmlElement(d *xml.Decoder, name string, depth int, nodes *int) (any, error) {
	switch name {
	case "dict":
		out := map[string]any{}
		for {
			k, end, err := xmlValue(d, depth+1, nodes)
			if err != nil {
				return nil, err
			}
			if end {
				return out, nil
			}
			key, ok := k.(xmlKey)
			if !ok {
				return nil, plistErr("a dictionary value has no <key>")
			}
			v, end, err := xmlValue(d, depth+1, nodes)
			if err != nil {
				return nil, err
			}
			if _, isKey := v.(xmlKey); end || isKey {
				return nil, plistErr("<key>%s</key> has no value", string(key))
			}
			out[string(key)] = v
		}
	case "array":
		out := []any{}
		for {
			v, end, err := xmlValue(d, depth+1, nodes)
			if err != nil {
				return nil, err
			}
			if end {
				return out, nil
			}
			if _, ok := v.(xmlKey); ok {
				return nil, plistErr("<key> inside an <array>")
			}
			out = append(out, v)
		}
	case "true", "false":
		if err := d.Skip(); err != nil {
			return nil, plistErr("%v", err)
		}
		return name == "true", nil
	}
	var text string
	if err := d.DecodeElement(&text, &xml.StartElement{Name: xml.Name{Local: name}}); err != nil {
		return nil, plistErr("%v", err)
	}
	switch name {
	case "key":
		return xmlKey(text), nil
	case "string":
		return text, nil
	case "integer":
		s := strings.TrimSpace(text)
		if i, err := strconv.ParseInt(s, 0, 64); err == nil {
			return i, nil
		}
		if u, err := strconv.ParseUint(s, 0, 64); err == nil {
			return int64(u), nil
		}
		return nil, plistErr("bad <integer>")
	case "real":
		f, err := strconv.ParseFloat(strings.TrimSpace(text), 64)
		if err != nil {
			return nil, plistErr("bad <real>")
		}
		return f, nil
	case "date":
		t, err := time.Parse(time.RFC3339, strings.TrimSpace(text))
		if err != nil {
			return nil, plistErr("bad <date>")
		}
		return t, nil
	case "data":
		clean := strings.Map(func(r rune) rune {
			if r == ' ' || r == '\t' || r == '\n' || r == '\r' {
				return -1
			}
			return r
		}, text)
		v, err := base64.StdEncoding.DecodeString(clean)
		if err != nil {
			return nil, plistErr("bad <data>")
		}
		return v, nil
	}
	return nil, plistErr("unknown element <%s>", name)
}

type xmlKey string
