package main

import (
	"bufio"
	"crypto/sha256"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// A receipt says that restore ran. Check the final bytes as well: the user
// may have edited, removed or undone an addition since that receipt was made.
func checkHome(args []string, out, errw io.Writer) int {
	if len(args) != 2 {
		fmt.Fprintln(errw, "expected a home report and file count")
		return 2
	}
	want, err := strconv.Atoi(args[1])
	if err != nil || want < 0 {
		fmt.Fprintln(errw, "invalid home file count")
		return 1
	}
	f, err := openRegular(args[0])
	if err != nil {
		fmt.Fprintln(errw, err)
		return 1
	}
	defer f.Close()
	home, err := os.UserHomeDir()
	if err != nil {
		fmt.Fprintln(errw, err)
		return 1
	}
	s := &scanner{o: scanOptions{home: home}, realHome: home}
	s.dropbox = s.dropboxFolders()
	desk, docs := s.icloudFolders()
	var verified, kept, changed, unresolved, review, skipped, rows, rebuild int
	sc := bufio.NewScanner(f)
	destination := false
	seen := map[string]bool{}
	for sc.Scan() {
		line := sc.Text()
		if !destination {
			switch {
			case line == "--- Destination files ---":
				destination = true
			case strings.HasPrefix(line, "UNRESOLVED "):
				unresolved++
			case strings.HasPrefix(line, "REVIEW "):
				review++
			case strings.HasPrefix(line, "REBUILD "):
				rebuild++
			case strings.HasPrefix(strings.TrimSpace(line), "SKIP "), strings.HasPrefix(line, "Skipping "):
				skipped++
			}
			continue
		}
		fields := strings.SplitN(line, "\t", 3)
		if len(fields) != 3 || seen[fields[2]] {
			fmt.Fprintln(errw, "invalid or duplicate home report entry")
			return 1
		}
		seen[fields[2]] = true
		rows++
		rel := fields[2]
		switch fields[0] {
		case "KEPT":
			kept++
		case "UNRESOLVED":
			unresolved++
		case "VERIFIED", "IDENTICAL":
			root, _, _ := strings.Cut(rel, "/")
			if !fs.ValidPath(rel) || !selectableUnder(rel, false, localFolder(root) || codeRoot(root)) ||
				s.inDropbox(rel) || (desk && strings.EqualFold(root, "Desktop")) || (docs && strings.EqualFold(root, "Documents")) ||
				!matchesHomeFile(home, rel, fields[1]) {
				changed++
				if changed <= 8 {
					fmt.Fprintf(out, "Check %q: changed, missing or no longer readable locally.\n", rel)
				}
			} else {
				verified++
			}
		default:
			fmt.Fprintln(errw, "invalid home report entry")
			return 1
		}
	}
	if sc.Err() != nil || !destination || rows != want {
		fmt.Fprintln(errw, "incomplete home report; rerun restore --only secrets")
		return 1
	}
	fmt.Fprintf(out, "Home: %d verified, %d kept local, %d changed or missing, %d unresolved, %d skipped, %d to rebuild, %d to review.\n", verified, kept, changed, unresolved, skipped, rebuild, review)
	if changed+unresolved+review+kept != 0 {
		return 3
	}
	return 0
}

func matchesHomeFile(home, rel, digest string) bool {
	p := home
	for _, part := range strings.Split(rel, "/") {
		p = filepath.Join(p, part)
		fi, err := os.Lstat(p)
		if err != nil || fi.Mode()&os.ModeSymlink != 0 {
			return false
		}
	}
	f, err := openRegular(p)
	if err != nil {
		return false
	}
	defer f.Close()
	h := sha256.New()
	_, err = io.Copy(h, f)
	return err == nil && fmt.Sprintf("%x", h.Sum(nil)) == digest
}
