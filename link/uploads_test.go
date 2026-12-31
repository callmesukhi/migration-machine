package main

import (
	"encoding/json"
	"errors"
	"strings"
	"testing"
)

func TestScanUploadReview(t *testing.T) {
	home := t.TempDir()
	put(t, home, "Library/Mobile Documents/not-opened", 12)
	for _, tc := range []struct {
		name string
		data Uploads
		err  error
		exit int
		text string
	}{
		{"active", Uploads{Checked: 4, Pending: 2, Failed: 1}, nil, 3, "2 waiting or uploading, 1 failed"},
		{"partial", Uploads{Checked: 1, Unknown: 3}, nil, 3, "3 unknown"},
		{"empty", Uploads{}, nil, 3, "status unavailable"},
		{"timeout", Uploads{Checked: 1}, errors.New("timeout"), 3, "status unavailable"},
		{"visible items uploaded", Uploads{Checked: 4}, nil, 0, "Confirm sync in Finder"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			calls := 0
			m := scanHome(t, home, func(o *scanOptions) {
				o.uploads = func(string) (Uploads, error) { calls++; return tc.data, tc.err }
			})
			out, exit := report(m)
			if calls != 1 || exit != tc.exit || !strings.Contains(out, tc.text) || m.Totals.Files != 0 {
				t.Fatalf("query calls %d, exit %d: %s", calls, exit, out)
			}
			b, err := json.Marshal(m)
			if err != nil || strings.Contains(string(b), "not-opened") || !strings.Contains(string(b), `"uploads":`) {
				t.Fatalf("unexpected upload map: %s (%v)", b, err)
			}
		})
	}
}

func TestScanThirdPartyUploads(t *testing.T) {
	home := t.TempDir()
	scan := func() *Map {
		return scanHome(t, home, func(o *scanOptions) {
			o.cloudDomain = liveCloud("OneDrive")
			o.uploads = func(string) (Uploads, error) {
				t.Fatal("queried iCloud for a non-iCloud home")
				return Uploads{}, nil
			}
		})
	}
	if m := scan(); m.Uploads != nil {
		t.Fatal("unexpected cloud check")
	}
	put(t, home, "Library/CloudStorage/OneDrive/not-opened", 4)
	m := scan()
	if out, exit := report(m); exit != 3 || !strings.Contains(out, "Check each sync app") || strings.Contains(out, "Everything is decided") {
		t.Fatalf("exit %d: %s", exit, out)
	}
}
