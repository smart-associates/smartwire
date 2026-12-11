//go:build windows

package smartwire

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
)

func isReparse(fi os.FileInfo) bool {
	if fi.Mode()&os.ModeSymlink != 0 {
		return true
	}
	if a, ok := fi.Sys().(*syscall.Win32FileAttributeData); ok {
		return a.FileAttributes&windows.FILE_ATTRIBUTE_REPARSE_POINT != 0
	}
	return false
}

// readTrustedFile refuses a link, junction or other reparse point (the
// file or its folder), opens the file itself (FILE_FLAG_OPEN_REPARSE_POINT:
// a reparse point is opened, not followed), checks the reparse attribute
// and the security of the open handle, and reads that same handle. For the
// machine trust it checks the folder too.
func readTrustedFile(path, kind, trust string) ([]byte, string, error) {
	lst, err := os.Lstat(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, "", nil
	}
	if err != nil {
		return nil, "", fmterrorf("cannot read the %s session file %s: %v", kind, path, err)
	}
	if isReparse(lst) {
		return nil, "", fmterrorf("the %s session file %s is refused: it is a symbolic link, junction or reparse point", kind, path)
	}
	abs, err := filepath.Abs(path)
	if err != nil {
		return nil, "", fmterrorf("cannot read the %s session file %s: %v", kind, path, err)
	}
	folder := filepath.Dir(abs)
	if fl, err := os.Lstat(folder); err != nil {
		return nil, "", fmterrorf("cannot read the folder of the %s session file %s: %v", kind, path, err)
	} else if isReparse(fl) {
		return nil, "", fmterrorf("the %s session file %s is refused: its folder %s is a symbolic link, junction or reparse point", kind, path, folder)
	}
	p, err := windows.UTF16PtrFromString(abs)
	if err != nil {
		return nil, "", fmterrorf("cannot read the %s session file %s: %v", kind, path, err)
	}
	h, err := windows.CreateFile(p, windows.GENERIC_READ|windows.READ_CONTROL, windows.FILE_SHARE_READ,
		nil, windows.OPEN_EXISTING, windows.FILE_FLAG_OPEN_REPARSE_POINT, 0)
	if err != nil {
		return nil, "", fmterrorf("cannot read the %s session file %s: %v", kind, path, err)
	}
	f := os.NewFile(uintptr(h), path)
	defer f.Close()
	var info windows.ByHandleFileInformation
	if err := windows.GetFileInformationByHandle(h, &info); err != nil {
		return nil, "", fmterrorf("cannot read the %s session file %s: %v", kind, path, err)
	}
	if info.FileAttributes&windows.FILE_ATTRIBUTE_REPARSE_POINT != 0 {
		return nil, "", fmterrorf("the %s session file %s is refused: the open file is a reparse point", kind, path)
	}
	if info.FileAttributes&windows.FILE_ATTRIBUTE_DIRECTORY != 0 {
		return nil, "", fmterrorf("the %s session file %s is refused: it is not a regular file", kind, path)
	}
	userSID := ""
	if trust == "user" {
		tu, err := windows.GetCurrentProcessToken().GetTokenUser()
		if err != nil {
			return nil, "", fmterrorf("the %s session file %s is refused: cannot read the current user: %v", kind, path, err)
		}
		userSID = tu.User.Sid.String()
	}
	sd, err := windows.GetSecurityInfo(h, windows.SE_FILE_OBJECT, windows.OWNER_SECURITY_INFORMATION|windows.DACL_SECURITY_INFORMATION)
	if err := windowsTrust(sd, err, trust, userSID); err != "" {
		return nil, "", fmterrorf("the %s session file %s is refused: %s", kind, path, err)
	}
	if trust == "machine" {
		sd, err := windows.GetNamedSecurityInfo(folder, windows.SE_FILE_OBJECT, windows.OWNER_SECURITY_INFORMATION|windows.DACL_SECURITY_INFORMATION)
		if err := windowsTrust(sd, err, trust, userSID); err != "" {
			return nil, "", fmterrorf("the %s session file %s is refused: its folder %s: %s", kind, path, folder, err)
		}
	}
	data, err := io.ReadAll(f)
	if err != nil {
		return nil, "", fmterrorf("cannot read the %s session file %s: %v", kind, path, err)
	}
	key := fmt.Sprintf("%s|%d|%d|%d|%d|%d|%d", path, info.FileSizeHigh, info.FileSizeLow,
		info.LastWriteTime.Nanoseconds(), info.FileIndexHigh, info.FileIndexLow, info.FileAttributes)
	return data, key, nil
}

// windowsTrust reads the owner and the DACL and returns the verdict, or ""
// when the object is acceptable.
func windowsTrust(sd *windows.SECURITY_DESCRIPTOR, err error, trust, userSID string) string {
	if err != nil {
		return "cannot read its security: " + err.Error()
	}
	owner, _, err := sd.Owner()
	if err != nil || owner == nil {
		return fmt.Sprintf("cannot read its owner: %v", err)
	}
	dacl, _, err := sd.DACL()
	if errors.Is(err, windows.ERROR_OBJECT_NOT_FOUND) || (err == nil && dacl == nil) {
		return windowsACLVerdict(trust, owner.String(), nil, true, userSID)
	}
	if err != nil {
		return fmt.Sprintf("cannot read its DACL: %v", err)
	}
	var aces []aceInfo
	for i := uint32(0); i < uint32(dacl.AceCount); i++ {
		var ace *windows.ACCESS_ALLOWED_ACE
		if err := windows.GetAce(dacl, i, &ace); err != nil {
			return fmt.Sprintf("cannot read its DACL entry %d: %v", i, err)
		}
		a := aceInfo{typ: ace.Header.AceType, flags: ace.Header.AceFlags}
		if a.typ == aceAllowed || a.typ == aceDenied {
			a.known = true
			a.mask = uint32(ace.Mask)
			a.sid = (*windows.SID)(unsafe.Pointer(&ace.SidStart)).String()
		}
		aces = append(aces, a)
	}
	return windowsACLVerdict(trust, owner.String(), aces, false, userSID)
}
