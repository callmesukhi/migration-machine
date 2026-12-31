package main

import (
	"encoding/json"
	"os/exec"
	"testing"
)

func TestFoundationUploadCounts(t *testing.T) {
	// Use the real JavaScript bridge and NSNumber conversion, not a live account.
	const fixture = `
function run() {
    const rows = [
        {NSMetadataUbiquitousItemIsUploadedKey: true},
        {NSMetadataUbiquitousItemIsUploadedKey: false},
        {NSMetadataUbiquitousItemIsUploadingKey: true},
        {NSMetadataUbiquitousItemUploadingErrorKey: "failed", NSMetadataUbiquitousItemIsUploadingKey: true},
        {}
    ]
    return countUploads({resultCount: rows.length, resultAtIndex: i => ({
        valueForAttribute: key => $(rows[i]).objectForKey(key)
    })})
}`
	b, err := exec.Command("/usr/bin/osascript", "-l", "JavaScript", "-e", uploadCounter+fixture).CombinedOutput()
	var got Uploads
	if err != nil || json.Unmarshal(b, &got) != nil || got != (Uploads{Checked: 4, Pending: 2, Failed: 1, Unknown: 1}) {
		t.Fatalf("native upload counts: %s (%v)", b, err)
	}
}
