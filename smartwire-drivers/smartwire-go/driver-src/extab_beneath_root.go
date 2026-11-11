//go:build go1.24 && !linux && !windows

package smartwire

import (
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

// openBeneath on macOS and the BSDs (#122) opens path through os.Root, which
// walks from a descriptor of the root and refuses any component that leaves
// it, so a directory swapped for a symlink after the containment check
// cannot redirect the open. O_NOFOLLOW keeps the final-component rule (#51).
func openBeneath(root, path string, flag int, perm os.FileMode) (*os.File, error) {
	rel, err := filepath.Rel(root, path)
	if err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return nil, errDirSwapped
	}
	r, err := os.OpenRoot(root)
	if err != nil {
		return nil, err
	}
	defer r.Close()
	f, err := r.OpenFile(rel, flag|syscall.O_NOFOLLOW, perm)
	if err != nil && strings.Contains(err.Error(), "path escapes from parent") {
		return nil, errDirSwapped
	}
	return f, err
}
