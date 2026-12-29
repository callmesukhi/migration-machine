//go:build darwin || linux

package main

import (
	"io/fs"
	"syscall"
)

// fileID names the file behind a path (device and inode), so that two paths leading
// to one file can be noticed.
func fileID(fi fs.FileInfo) ([2]uint64, bool) {
	st, ok := fi.Sys().(*syscall.Stat_t)
	if !ok {
		return [2]uint64{}, false
	}
	return [2]uint64{uint64(st.Dev), st.Ino}, true
}
