//go:build !darwin

package main

// Off macOS there is no File Provider, MDM or installer database to ask.

func defaultSysInfo(string) MacInfo          { return MacInfo{} }
func defaultCloudDomain(string) string       { return "" }
func defaultPkgOf(string) string             { return "" }
func defaultUploads(string) (Uploads, error) { return Uploads{}, nil }
