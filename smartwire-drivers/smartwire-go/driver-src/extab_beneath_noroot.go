//go:build !go1.24 && !linux && !windows
// +build !go1.24,!linux,!windows

package smartwire

import "os"

// openBeneath on macOS and the BSDs with Go before 1.24 (#122): there is no
// descriptor walk, so a write below a subdirectory of the root is refused;
// a file directly in the root and every load stay allowed (fdRealPath and
// the containment checks still run on the opened file).
func openBeneath(root, path string, flag int, perm os.FileMode) (*os.File, error) {
	if isWriteFlag(flag) && belowSubdir(root, path) {
		return nil, errSubdirNoWalk
	}
	return openNoFollow(path, flag, perm)
}
