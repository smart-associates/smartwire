//go:build linux
// +build linux

package smartwire

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

// extTestAfterResolve runs inside openBeneath after the parent directory is
// resolved. Tests set it to swap a directory in the race window (#98).
var extTestAfterResolve func()

// extTestNoProc makes tests act as if /proc/self/fd were absent (#122).
var extTestNoProc bool

// openBeneath opens path below the canonical root without following a
// symbolic link on ANY component (#98). It opens a descriptor of the root and
// walks down each directory with O_NOFOLLOW through /proc/self/fd, then opens
// the final component the same way. A directory swapped for a symlink after
// the containment check fails here, before the leaf is created. Without /proc
// a write below a subdirectory is refused (#122); other opens fall back to
// openNoFollow, and fdRealPath then still checks the result.
func openBeneath(root, path string, flag int, perm os.FileMode) (*os.File, error) {
	if fi, err := os.Stat("/proc/self/fd"); err != nil || !fi.IsDir() || extTestNoProc {
		// (#122) No descriptor walk: refuse a write below a subdirectory.
		if isWriteFlag(flag) && belowSubdir(root, path) {
			return nil, errSubdirNoWalk
		}
		return openNoFollow(path, flag, perm)
	}
	dir, base := filepath.Split(path)
	if dir == "" {
		dir = "."
	}
	realDir, err := filepath.EvalSymlinks(dir)
	if err != nil {
		return nil, err
	}
	realDir, err = filepath.Abs(realDir)
	if err != nil {
		return nil, err
	}
	if !pathInside(root, realDir) {
		return nil, errDirSwapped
	}
	if extTestAfterResolve != nil {
		extTestAfterResolve()
	}
	rel := strings.TrimPrefix(strings.TrimPrefix(realDir, root), "/")
	d, err := os.OpenFile(root, os.O_RDONLY|syscall.O_DIRECTORY, 0)
	if err != nil {
		return nil, err
	}
	for _, comp := range strings.Split(rel, "/") {
		if comp == "" {
			continue
		}
		next := fmt.Sprintf("/proc/self/fd/%d/%s", d.Fd(), comp)
		nd, err := os.OpenFile(next, os.O_RDONLY|syscall.O_DIRECTORY|syscall.O_NOFOLLOW, 0)
		d.Close()
		if err != nil {
			if errors.Is(err, syscall.ELOOP) || errors.Is(err, syscall.ENOTDIR) {
				return nil, errDirSwapped
			}
			return nil, err
		}
		d = nd
	}
	defer d.Close()
	return os.OpenFile(fmt.Sprintf("/proc/self/fd/%d/%s", d.Fd(), base), flag|syscall.O_NOFOLLOW, perm)
}

// fdRealPath returns the real path of the opened file (#98).
func fdRealPath(f *os.File) (string, bool) {
	p, err := os.Readlink(fmt.Sprintf("/proc/self/fd/%d", f.Fd()))
	if err != nil {
		return "", false
	}
	return p, true
}
