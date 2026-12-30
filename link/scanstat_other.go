//go:build !darwin && !linux

package main

import "io/fs"

type fileStat struct {
	dev, ino, nlink uint64
	blocks, size    int64
	ok              bool
}

func statOf(fi fs.FileInfo) fileStat { return fileStat{blocks: fi.Size(), size: fi.Size()} }
