//go:build darwin
// +build darwin

package smartwire

import (
	"os"
	"syscall"
	"unsafe"
)

// fdRealPath uses fcntl(F_GETPATH) (#98).
func fdRealPath(f *os.File) (string, bool) {
	const fGetPath = 50 // F_GETPATH, sys/fcntl.h
	var buf [1024]byte  // MAXPATHLEN
	_, _, errno := syscall.Syscall(syscall.SYS_FCNTL, f.Fd(), fGetPath, uintptr(unsafe.Pointer(&buf[0])))
	if errno != 0 {
		return "", false
	}
	for i, b := range buf {
		if b == 0 {
			return string(buf[:i]), true
		}
	}
	return "", false
}
