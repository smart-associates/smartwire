//go:build linux

package smartwire

import "testing"

// forceNoSecureWalk makes the external-table opens act as on a platform
// with no descriptor walk (Windows, or Linux with no /proc), for the test.
func forceNoSecureWalk(t *testing.T) {
	extTestNoProc = true
	t.Cleanup(func() { extTestNoProc = false })
}
