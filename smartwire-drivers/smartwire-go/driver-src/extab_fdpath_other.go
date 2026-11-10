//go:build !linux && !darwin && !windows
// +build !linux,!darwin,!windows

package smartwire

import "os"

// openBeneath on other Unix systems opens with O_NOFOLLOW on the final
// component only. No portable way to read an fd's path exists here (#98).
func openBeneath(_ string, path string, flag int, perm os.FileMode) (*os.File, error) {
	return openNoFollow(path, flag, perm)
}

func fdRealPath(_ *os.File) (string, bool) { return "", false }
