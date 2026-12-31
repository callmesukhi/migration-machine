package main

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
)

// Only counts travel out of the metadata query. No file paths belong in capture logs.
type Uploads struct {
	Checked int  `json:"checked"`
	Pending int  `json:"pending"`
	Failed  int  `json:"failed"`
	Unknown int  `json:"unknown"`
	ICloud  bool `json:"icloud"`
	Other   bool `json:"other_providers"`
}

func checkUploads(home string, icloud, other bool, query func(string) (Uploads, error)) *Uploads {
	if !icloud && !other {
		return nil
	}
	var u Uploads
	if icloud && query != nil {
		if result, err := query(home); err == nil {
			u = result
		}
	}
	u.ICloud, u.Other = icloud, other
	return &u
}

func (u *Uploads) needsReview() bool {
	return u != nil && (u.Other || u.Checked == 0 || u.Pending+u.Failed+u.Unknown > 0)
}

func (u *Uploads) print(w io.Writer) {
	if u == nil {
		return
	}
	if u.ICloud {
		if u.Checked == 0 {
			info(w, "iCloud upload status unavailable. Check iCloud Drive in Finder.")
		} else {
			info(w, "iCloud metadata: %d checked, %d waiting or uploading, %d failed, %d unknown.", u.Checked, u.Pending, u.Failed, u.Unknown)
			info(w, "Only items visible to macOS were checked. Confirm sync in Finder.")
		}
	}
	if u.Other {
		info(w, "Other cloud uploads cannot be verified here. Check each sync app for pending files or errors.")
	}
	if u.needsReview() {
		info(w, "Do not erase the old Mac until uploads finish and you confirm the files on the new Mac.")
	}
}

func (s *scanner) providerReview() bool {
	if len(s.dropboxFolders()) != 0 {
		return true
	}
	// List the container only. Links and inaccessible locations need review.
	for _, rel := range []string{"Library", "Library/CloudStorage"} {
		fi, err := os.Lstat(s.abs(rel))
		if err != nil {
			return !os.IsNotExist(err)
		}
		if !fi.IsDir() {
			return true
		}
	}
	entries, err := readDir(s.abs("Library/CloudStorage"))
	return err != nil || len(entries) > 0
}

// Capture needs only the cloud roots, not a second walk of the whole home folder.
func cmdUploads(out, errw io.Writer) int {
	home, err := os.UserHomeDir()
	if err != nil {
		fmt.Fprintln(errw, err)
		return 1
	}
	real, err := filepath.EvalSymlinks(home)
	if err != nil {
		fmt.Fprintln(errw, err)
		return 1
	}
	s := &scanner{o: scanOptions{home: home}, realHome: real}
	desktop, documents := s.icloudFolders()
	_, err = os.Lstat(s.abs("Library/Mobile Documents"))
	icloud := desktop || documents || !os.IsNotExist(err)
	u := checkUploads(real, icloud, s.providerReview(), defaultUploads)
	u.print(out)
	if u.needsReview() {
		return 3
	}
	return 0
}
