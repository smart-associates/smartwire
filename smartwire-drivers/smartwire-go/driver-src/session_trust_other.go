//go:build !unix && !windows

package smartwire

import (
	"errors"
	"io/fs"
	"os"
)

// readTrustedFile cannot check the owner of a file on this system, so it
// refuses a file that exists. A missing file is not an error.
func readTrustedFile(path, kind, trust string) ([]byte, string, error) {
	if _, err := os.Lstat(path); errors.Is(err, fs.ErrNotExist) {
		return nil, "", nil
	}
	return nil, "", fmterrorf("the %s session file %s is refused: the driver cannot check its owner on this system", kind, path)
}
