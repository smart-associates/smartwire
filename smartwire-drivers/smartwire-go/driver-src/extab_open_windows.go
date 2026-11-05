//go:build windows
// +build windows

package smartwire

import (
	"errors"
	"os"
	"syscall"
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
