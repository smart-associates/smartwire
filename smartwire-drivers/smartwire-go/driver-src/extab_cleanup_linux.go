//go:build linux

package smartwire

import (
	"os"
	"path/filepath"
	"syscall"
)

// #862 review: on Linux the check and the removal of a failed unload file
// run relative to the parent directory fd that was opened at the create.
// A directory component swapped after the create cannot redirect them.

// unloadParentFd opens the parent directory of name and checks that it
// holds the created file. It returns -1 when it cannot.
func unloadParentFd(name string, fi os.FileInfo) int {
	dfd, err := syscall.Open(filepath.Dir(name), syscall.O_RDONLY|syscall.O_DIRECTORY|syscall.O_CLOEXEC, 0)
	if err != nil {
		return -1
	}
	if same, _, _ := unloadSameAt(dfd, filepath.Base(name), fi); !same {
		syscall.Close(dfd)
		return -1
	}
	return dfd
}

// unloadSameAt reports whether base in dfd is still the created regular
// file. O_PATH|O_NOFOLLOW opens a symlink itself, never its target.
func unloadSameAt(dfd int, base string, fi os.FileInfo) (same, exists bool, err error) {
	fd, err := syscall.Openat(dfd, base, oPath|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0)
	if err == syscall.ENOENT {
		return false, false, nil
	}
	if err != nil {
		return false, true, err
	}
	defer syscall.Close(fd)
	var st syscall.Stat_t
	if err := syscall.Fstat(fd, &st); err != nil {
		return false, true, err
	}
	want, ok := fi.Sys().(*syscall.Stat_t)
	if !ok {
		return false, true, nil
	}
	return st.Mode&syscall.S_IFMT == syscall.S_IFREG && st.Dev == want.Dev && st.Ino == want.Ino, true, nil
}

// oPath is O_PATH (0x200000 on every Linux port that Go supports except
// sparc64); package syscall does not export it on amd64.
const oPath = 0x200000

func unloadUnlinkAt(dfd int, base string) error { return syscall.Unlinkat(dfd, base) }

func unloadCloseFd(dfd int) { syscall.Close(dfd) }
