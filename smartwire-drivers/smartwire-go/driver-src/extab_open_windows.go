//go:build windows
// +build windows

package smartwire

import (
	"errors"
	"os"
	"strings"
	"syscall"
	"unsafe"
)

var errReparsePoint = errors.New("final component is a reparse point")

// openNoFollow refuses a final component that is a symbolic link or another
// reparse point (#51). The os package has no no-follow open on Windows, so
// the name is checked with Lstat before the open, and the opened handle is
// compared with that Lstat result after the open (os.SameFile uses the
// volume serial number and the file index). A swap between the two calls is
// refused by the comparison.
func openNoFollow(path string, flag int, perm os.FileMode) (*os.File, error) {
	before, lerr := os.Lstat(path)
	if lerr == nil && before.Mode()&(os.ModeSymlink|os.ModeIrregular) != 0 {
		return nil, errReparsePoint
	}
	f, err := os.OpenFile(path, flag, perm)
	if err != nil {
		return nil, err
	}
	after, err := os.Lstat(path)
	if err != nil || after.Mode()&(os.ModeSymlink|os.ModeIrregular) != 0 {
		f.Close()
		return nil, errReparsePoint
	}
	opened, err := f.Stat()
	if err != nil || !os.SameFile(after, opened) || (lerr == nil && !os.SameFile(before, opened)) {
		f.Close()
		return nil, errReparsePoint
	}
	return f, nil
}

func isSymlinkOpenError(err error) bool { return errors.Is(err, errReparsePoint) }

// linkCount reads NumberOfLinks from the opened handle.
func linkCount(f *os.File, _ os.FileInfo) (uint64, bool) {
	var fi syscall.ByHandleFileInformation
	if err := syscall.GetFileInformationByHandle(syscall.Handle(f.Fd()), &fi); err != nil {
		return 0, false
	}
	return uint64(fi.NumberOfLinks), true
}

var procGetFinalPathNameByHandleW = syscall.NewLazyDLL("kernel32.dll").NewProc("GetFinalPathNameByHandleW")

// openBeneath on Windows uses the reparse-point checks of openNoFollow; the
// real path of the opened handle is then checked by fdRealPath (#98). A user
// can create a junction without privilege, and there is no descriptor walk
// here, so a write below a subdirectory of the root is refused (#122).
func openBeneath(root, path string, flag int, perm os.FileMode) (*os.File, error) {
	if isWriteFlag(flag) && belowSubdir(root, path) {
		return nil, errSubdirNoWalk
	}
	return openNoFollow(path, flag, perm)
}

// fdRealPath uses GetFinalPathNameByHandleW (#98). The \\?\ prefix is
// removed so the result compares with the EvalSymlinks form of the root.
func fdRealPath(f *os.File) (string, bool) {
	buf := make([]uint16, 32768)
	n, _, _ := procGetFinalPathNameByHandleW.Call(f.Fd(), uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)), 0)
	if n == 0 || int(n) >= len(buf) {
		return "", false
	}
	p := syscall.UTF16ToString(buf[:n])
	if strings.HasPrefix(p, `\\?\UNC\`) {
		p = `\\` + p[len(`\\?\UNC\`):]
	} else {
		p = strings.TrimPrefix(p, `\\?\`)
	}
	return p, true
}

// oNonblock: Windows has no FIFO files, so there is nothing to do (#656).
const oNonblock = 0

func isNoReaderError(error) bool { return false }
