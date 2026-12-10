//go:build !windows
// +build !windows

package smartwire

import (
	"errors"
	"os"
	"syscall"
)

// openNoFollow opens path; O_NOFOLLOW makes the open fail when the final
// component is a symbolic link (#51).
func openNoFollow(path string, flag int, perm os.FileMode) (*os.File, error) {
	return os.OpenFile(path, flag|syscall.O_NOFOLLOW, perm)
}

// isSymlinkOpenError reports the O_NOFOLLOW refusal: ELOOP on Linux and
// macOS, EMLINK on FreeBSD.
func isSymlinkOpenError(err error) bool {
	return errors.Is(err, syscall.ELOOP) || errors.Is(err, syscall.EMLINK)
}

// linkCount returns the link count of the opened file.
func linkCount(_ *os.File, info os.FileInfo) (uint64, bool) {
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return 0, false
	}
	return uint64(st.Nlink), true
}

// oNonblock makes an open of a FIFO with no reader fail with ENXIO instead of
// a wait without end (#656 review).
const oNonblock = syscall.O_NONBLOCK

// isNoReaderError reports ENXIO: a FIFO opened for a write has no reader.
func isNoReaderError(err error) bool { return errors.Is(err, syscall.ENXIO) }
