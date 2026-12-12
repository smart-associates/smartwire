//go:build unix

package smartwire

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"syscall"
)

// readTrustedFile refuses a link (the file or its folder), opens the file
// with no-follow, checks it through the open descriptor, and reads that same
// file, so nobody can swap the file between the check and the read. It
// returns nil data when the file does not exist. key changes when the file
// changes (size, times, inode, owner, mode).
func readTrustedFile(path, kind, trust string) ([]byte, string, error) {
	lst, err := os.Lstat(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, "", nil
	}
	if err != nil {
		return nil, "", fmterrorf("cannot read the %s session file %s: %v", kind, path, err)
	}
	if lst.Mode()&os.ModeSymlink != 0 {
		return nil, "", fmterrorf("the %s session file %s is refused: it is a symbolic link, junction or reparse point", kind, path)
	}
	abs, err := filepath.Abs(path)
	if err != nil {
		return nil, "", fmterrorf("cannot read the %s session file %s: %v", kind, path, err)
	}
	folder := filepath.Dir(abs)
	if fl, err := os.Lstat(folder); err != nil {
		return nil, "", fmterrorf("cannot read the folder of the %s session file %s: %v", kind, path, err)
	} else if fl.Mode()&os.ModeSymlink != 0 {
		return nil, "", fmterrorf("the %s session file %s is refused: its folder %s is a symbolic link, junction or reparse point", kind, path, folder)
	}
	// O_NONBLOCK: a FIFO in place of the file must not block the open; the
	// regular-file check refuses it.
	fd, err := syscall.Open(path, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_CLOEXEC|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, "", fmterrorf("cannot read the %s session file %s: %v", kind, path, err)
	}
	f := os.NewFile(uintptr(fd), path)
	defer f.Close()
	var st syscall.Stat_t
	if err := syscall.Fstat(fd, &st); err != nil {
		return nil, "", fmterrorf("cannot read the %s session file %s: %v", kind, path, err)
	}
	fi, err := f.Stat()
	if err != nil {
		return nil, "", fmterrorf("cannot read the %s session file %s: %v", kind, path, err)
	}
	if why := posixTrustVerdict(trust, fi.Mode().IsRegular(), fi.Mode().Perm(), int(st.Uid), os.Geteuid()); why != "" {
		return nil, "", fmterrorf("the %s session file %s is refused: %s", kind, path, why)
	}
	data, err := io.ReadAll(f)
	if err != nil {
		return nil, "", fmterrorf("cannot read the %s session file %s: %v", kind, path, err)
	}
	key := fmt.Sprintf("%s|%d|%d|%v|%d|%o", path, fi.Size(), fi.ModTime().UnixNano(), st.Ino, st.Uid, fi.Mode())
	return data, key, nil
}
