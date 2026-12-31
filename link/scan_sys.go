//go:build darwin

package main

import (
	"context"
	"encoding/json"
	"os/exec"
	"strings"
	"syscall"
	"time"
)

const uploadCounter = `
ObjC.import("Foundation")
function countUploads(q) {
    const counts = {checked: 0, pending: 0, failed: 0, unknown: 0}
    const n = Number(q.resultCount)
    for (let i = 0; i < n; i++) {
        const item = q.resultAtIndex(i)
        const value = key => ObjC.unwrap(item.valueForAttribute(key))
        if (value($.NSMetadataUbiquitousItemUploadingErrorKey)) counts.failed++
        else if (value($.NSMetadataUbiquitousItemIsUploadingKey)) counts.pending++
        else {
            const uploaded = value($.NSMetadataUbiquitousItemIsUploadedKey)
            if (uploaded == null) { counts.unknown++; continue }
            if (!uploaded) counts.pending++
        }
        counts.checked++
    }
    return JSON.stringify(counts)
}`

// Foundation's ubiquitous scopes expose only the items accessible to this
// process. An empty result is not evidence that the account is up to date.
const uploadQuery = uploadCounter + `
function run(args) {
    if (ObjC.unwrap($.NSHomeDirectory()) !== args[0]) throw Error("not the current user home")
    const q = $.NSMetadataQuery.alloc.init
    q.searchScopes = $([$.NSMetadataQueryUbiquitousDocumentsScope,
        $.NSMetadataQueryUbiquitousDataScope, $.NSMetadataQueryAccessibleUbiquitousExternalDocumentsScope])
    q.predicate = $.NSPredicate.predicateWithFormat('kMDItemFSName LIKE "*"')
    if (!q.startQuery) throw Error("metadata query unavailable")
    try {
        while (q.isGathering)
            $.NSRunLoop.currentRunLoop.runUntilDate($.NSDate.dateWithTimeIntervalSinceNow(0.05))
        q.disableUpdates
        return countUploads(q)
    } finally { q.stopQuery }
}`

func defaultUploads(home string) (Uploads, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	b, err := exec.CommandContext(ctx, "/usr/bin/osascript", "-l", "JavaScript", "-e", uploadQuery, home).Output()
	if err != nil {
		return Uploads{}, err
	}
	var u Uploads
	err = json.Unmarshal(b, &u)
	return u, err
}

// output runs a macOS tool with a time limit and returns what it printed, or "".
func output(timeout time.Duration, name string, args ...string) string {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	b, err := exec.CommandContext(ctx, name, args...).Output()
	if err != nil {
		return ""
	}
	return string(b)
}

func defaultSysInfo(string) MacInfo {
	var m MacInfo
	m.Model, _ = syscall.Sysctl("hw.model")
	if v, err := readPlistFile("/System/Library/CoreServices/SystemVersion.plist"); err == nil {
		if n := plistString(v, "ProductVersion"); n != "" {
			m.OS = "macOS " + n
		}
		m.Build = plistString(v, "ProductBuildVersion")
	}
	m.Chip = "Intel"
	if v, err := syscall.Sysctl("hw.optional.arm64"); err == nil && len(v) > 0 && v[0] == 1 {
		m.Chip = "Apple silicon"
	}
	m.Managed, m.MDMServer = parseEnrollment(output(5*time.Second, "/usr/bin/profiles", "status", "-type", "enrollment"))
	return m
}

// defaultCloudDomain returns the File Provider domain a cloud app put on the root of
// its folder in ~/Library/CloudStorage, or "" when there is none (the app no longer
// syncs it). Reading this one attribute never starts a download.
func defaultCloudDomain(abs string) string {
	return strings.TrimSpace(output(3*time.Second, "/usr/bin/xattr", "-p", "com.apple.file-provider-domain-id", abs))
}

// defaultPkgOf returns the id of the installer package that put an app in place.
func defaultPkgOf(app string) string {
	for _, line := range strings.Split(output(15*time.Second, "/usr/sbin/pkgutil", "--file-info", app), "\n") {
		if v, ok := strings.CutPrefix(line, "pkgid: "); ok {
			return strings.TrimSpace(v)
		}
	}
	return ""
}
