//go:build !linux

package smartwire

import (
	"errors"
	"os"
)

// #862 review: macOS, the BSDs and Windows use the name for the check and
// the removal (Lstat, os.SameFile, os.Remove). A directory component that
// is swapped between the check and the removal is not detected: a stated
// limit. Linux uses the parent directory fd (extab_cleanup_linux.go).

func unloadParentFd(string, os.FileInfo) int { return -1 }

func unloadSameAt(int, string, os.FileInfo) (bool, bool, error) {
	return false, false, errors.New("no directory fd on this platform")
}

func unloadUnlinkAt(int, string) error { return errors.New("no directory fd on this platform") }

func unloadCloseFd(int) {}
