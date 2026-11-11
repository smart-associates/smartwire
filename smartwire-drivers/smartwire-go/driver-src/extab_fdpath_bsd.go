//go:build !linux && !darwin && !windows
// +build !linux,!darwin,!windows

package smartwire

import "os"

// No portable way to read an fd's path exists here (#98).
func fdRealPath(_ *os.File) (string, bool) { return "", false }
