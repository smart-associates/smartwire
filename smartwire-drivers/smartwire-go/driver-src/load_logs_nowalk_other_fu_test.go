//go:build !linux

package smartwire

import "testing"

// forceNoSecureWalk: Windows has no descriptor walk at all, and macOS
// uses os.Root; the test runs on the platform as it is.
func forceNoSecureWalk(t *testing.T) {}
