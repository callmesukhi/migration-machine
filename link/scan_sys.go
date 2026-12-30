//go:build darwin

package main

import (
	"context"
	"os/exec"
	"strings"
	"syscall"
	"time"
)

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
