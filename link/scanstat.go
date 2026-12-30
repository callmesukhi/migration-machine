//go:build darwin || linux

package main

import (
	"io/fs"
	"syscall"
)

type fileStat struct {
	dev, ino, nlink uint64
	blocks, size    int64
	ok              bool
}

// statOf reads what the map needs from an lstat result: blocks is the space on disk.
func statOf(fi fs.FileInfo) fileStat {
	st, ok := fi.Sys().(*syscall.Stat_t)
	if !ok {
		return fileStat{blocks: fi.Size(), size: fi.Size()}
	}
	return fileStat{dev: uint64(st.Dev), ino: st.Ino, nlink: uint64(st.Nlink),
		blocks: st.Blocks * 512, size: st.Size, ok: true}
}
