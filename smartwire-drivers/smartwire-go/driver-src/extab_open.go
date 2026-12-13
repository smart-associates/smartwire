package smartwire

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"
)

// errDirSwapped marks an open that found a symbolic link, or a path outside
// the root, on a directory of the path (#98).
var errDirSwapped = errors.New("a directory on the path is a symbolic link")

// errSubdirNoWalk: a write below a subdirectory of the root on a platform
// with no descriptor walk (#122).
var errSubdirNoWalk = errors.New("a write below a subdirectory needs a descriptor walk")

// isWriteFlag reports whether an open flag writes or creates.
func isWriteFlag(flag int) bool {
	return flag&(os.O_WRONLY|os.O_RDWR|os.O_CREATE|os.O_APPEND) != 0
}

// belowSubdir reports whether path lies below a subdirectory of the
// canonical root, that is, its directory is not the root itself (#122). An
// unresolvable directory counts as below, so the caller refuses.
func belowSubdir(root, path string) bool {
	real, err := resolvePlain(filepath.Dir(plainPath(path)))
	if err != nil {
		return true
	}
	return filepath.Clean(real) != filepath.Clean(plainPath(root))
}

// pathInside reports whether real is root or lies below it.
func pathInside(root, real string) bool {
	root, real = plainPath(root), filepath.Clean(plainPath(real))
	if runtime.GOOS == "windows" { // NTFS names compare without case
		root, real = strings.ToLower(root), strings.ToLower(real)
	}
	return real == root || strings.HasPrefix(real, strings.TrimSuffix(root, string(filepath.Separator))+string(filepath.Separator))
}

// errExtTabRefused marks a local_data_dir refusal that the open helpers found
// on the opened file (#51). The callers send it through the existing refusal
// path, not the open-error path.
var errExtTabRefused = errors.New("external-table path refused")

// errExtTabExists marks an exclusive open that found the name taken (#656).
var errExtTabExists = errors.New("the file exists already")

// maxLogSuffix bounds the search for a free log file name (#656).
const maxLogSuffix = 1000

// openLogUnique opens a load log, bad or stats file (#656, owner decision):
// exclusive, no symlink follow. When the name exists, it tries name.2,
// name.3 and so on, so an old log is never appended to, replaced or lost.
// It returns the file and the name it used.
func (cn *conn) openLogUnique(path string) (*os.File, string, error) {
	return cn.openUniqueName(path)
}

// openLoadLog creates a log file of the server in the work directory of a
// load (LOCAL_DATA_DIR LOGS OFF LINUX, review of jdbc #1117). The driver
// made that directory itself (mode 0700), so the file is created relative
// to a handle of the directory (os.Root), exclusively, with mode 0600 and
// with no link follow, on every platform. Before, with localdatadir set,
// the open went through the descriptor walk of openBeneath, which exists
// only on Linux with /proc: on Windows and macOS the log was refused, and
// the bad rows of a failed load were lost. When the name exists, name.2,
// name.3 and so on are tried (#656). It returns the file and the path used.
func openLoadLog(dir, base string) (*os.File, string, error) {
	r, err := os.OpenRoot(dir)
	if err != nil {
		return nil, "", err
	}
	defer r.Close()
	for n := 1; n <= maxLogSuffix; n++ {
		name := base
		if n > 1 {
			name = fmt.Sprintf("%s.%d", base, n)
		}
		f, err := r.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
		if errors.Is(err, os.ErrExist) {
			continue
		}
		if err != nil {
			return nil, "", err
		}
		return f, filepath.Join(dir, name), nil
	}
	return nil, "", fmt.Errorf("%w: %q and the names %q.2 to .%d exist already (#656)", errExtTabRefused, base, base, maxLogSuffix)
}

// timeNow is time.Now; a test can fix the clock.
var timeNow = time.Now

// unloadTimestamp reports the unloadtimestamp connection option (#656).
func (cn *conn) unloadTimestamp() bool {
	v, err := strconv.ParseBool(cn.opts["unloadtimestamp"])
	return err == nil && v
}

// openUniqueName opens path, then path.2, path.3 and so on, exclusively and
// with no symlink follow, and returns the file and the name used (#656).
// An existing FIFO counts as a taken name.
func (cn *conn) openUniqueName(path string) (*os.File, string, error) {
	for n := 1; n <= maxLogSuffix; n++ {
		name := path
		if n > 1 {
			name = fmt.Sprintf("%s.%d", path, n)
		}
		f, err := cn.openExtTabMode(name, true, true, false) // a FIFO name is taken
		if errors.Is(err, errExtTabExists) {
			continue
		}
		return f, name, err
	}
	return nil, "", fmt.Errorf("%w: %q and the names %q.2 to .%d exist already (#656)", errExtTabRefused, path, path, maxLogSuffix)
}

// extTabRoot returns the canonical localdatadir, or "" when it is unset or
// cannot be resolved.
func (cn *conn) extTabRoot() string {
	cfg := cn.opts["localdatadir"]
	if cfg == "" {
		return ""
	}
	root, err := resolvePlain(cfg)
	if err != nil {
		return ""
	}
	return root
}

// resolvePlain resolves p through every symbolic link to an absolute path
// in the normal form. WINDOWS CONTAINMENT (review of #1126): the \\?\
// prefix is removed BEFORE the resolve, so that a ".." inside a verbatim
// path is normalised before any inside-root check, and again AFTER it, so
// that the result compares with the other paths of the driver. On other
// platforms no path starts with the prefix, and plainPath changes nothing.
func resolvePlain(p string) (string, error) {
	real, err := filepath.EvalSymlinks(plainPath(p))
	if err != nil {
		return "", err
	}
	if real, err = filepath.Abs(real); err != nil {
		return "", err
	}
	return plainPath(real), nil
}

// openExtTab opens a path that checkedExtTabPath accepted (#51).
//
// With localdatadir unset, it is a plain open, as before. With localdatadir
// set, it opens the final component without following a symlink, then checks
// the OPENED file: a FIFO is allowed, a regular file must have one link, and
// any other type is refused. For a load (forWrite false) it also checks that
// the resolved path stays inside the root. A refusal returns an error that
// wraps errExtTabRefused; other open errors are returned as they are.
func (cn *conn) openExtTab(path string, forWrite bool) (*os.File, error) {
	return cn.openExtTabMode(path, forWrite, false, true)
}

// unloadOverwrite reports the unloadoverwrite connection option (#656).
func (cn *conn) unloadOverwrite() bool {
	v, err := strconv.ParseBool(cn.opts["unloadoverwrite"])
	return err == nil && v
}

// openExtTabMode is openExtTab. With exclusive set, a write creates the file
// with O_EXCL (#656): the server names the unload file, so without this rule
// a server could replace any client file the user can write. An existing FIFO
// is still opened, because a reader process waits on it and it holds no data.
// Any other existing path is refused with errExtTabRefused, and the file
// keeps its content.
//
// allowFifo false (a log file) counts an existing FIFO as a taken name.
func (cn *conn) openExtTabMode(path string, forWrite, exclusive, allowFifo bool) (*os.File, error) {
	flag := os.O_RDONLY
	if forWrite {
		// #466 (owner decision): an unload replaces the file. Append made a
		// repeated export duplicate the rows. The truncate comes after the
		// checks, so a refused file (a hard link) keeps its content.
		flag = os.O_WRONLY | os.O_CREATE
		if exclusive && path != os.DevNull {
			flag |= os.O_EXCL
		}
		if path != os.DevNull {
			flag |= oNonblock // #656 review: a FIFO with no reader never hangs
		}
	}
	f, err := cn.openExtTabMode2(path, forWrite, flag)
	if err != nil && flag&os.O_EXCL != 0 && errors.Is(err, os.ErrExist) {
		exists := fmt.Errorf("%w: %w: the unload file %q exists already; the driver does not overwrite an existing file. Remove the file, choose a new name, or set the connection option unloadoverwrite=true or unloadtimestamp=true (#656)", errExtTabRefused, errExtTabExists, path)
		if !allowFifo {
			return nil, exists
		}
		// The name check is only a hint. Reopen with no create, no
		// truncate and no symlink follow, then require that the OPENED
		// handle is a FIFO before any write: a regular file swapped in
		// between is never written.
		if li, lerr := os.Lstat(path); lerr != nil || li.Mode()&os.ModeNamedPipe == 0 {
			return nil, exists
		}
		ff, ferr := cn.openExtTabMode2(path, forWrite, os.O_WRONLY|oNonblock)
		if ferr != nil {
			return nil, ferr
		}
		if fi, serr := ff.Stat(); serr != nil || fi.Mode()&os.ModeNamedPipe == 0 {
			ff.Close()
			return nil, exists
		}
		return ff, nil
	}
	return f, err
}

// openExtTabMode2 is openExtTabFlag plus the #656 FIFO rule: the open uses
// O_NONBLOCK, so a FIFO with no reader gives ENXIO and a clear refusal. After
// the open, Fd() puts the file back in blocking mode for the writes.
func (cn *conn) openExtTabMode2(path string, forWrite bool, flag int) (*os.File, error) {
	f, err := cn.openExtTabFlag(path, forWrite, flag)
	if err != nil && forWrite && isNoReaderError(err) {
		return nil, fmt.Errorf("%w: the unload file %q is a FIFO with no reader; start the reader first (#656)", errExtTabRefused, path)
	}
	if err == nil && flag&oNonblock != 0 {
		f.Fd() // clears O_NONBLOCK: Fd sets the descriptor to blocking mode
	}
	return f, err
}

func (cn *conn) openExtTabFlag(path string, forWrite bool, flag int) (*os.File, error) {
	if cn.opts["localdatadir"] == "" || path == os.DevNull {
		open := os.OpenFile
		if forWrite && path != os.DevNull {
			// #656 (coordinator decision): a write never follows a final
			// symlink, also with unloadoverwrite=true. The option replaces
			// the file itself, never the target of a link.
			open = openNoFollow
		}
		f, err := open(path, flag, 0644)
		if err != nil && forWrite && isSymlinkOpenError(err) {
			return nil, fmt.Errorf("%w: the unload file %q is a symbolic link; the driver does not follow a link for a write, also with unloadoverwrite=true (#656)", errExtTabRefused, path)
		}
		if err == nil && forWrite && path != os.DevNull {
			// #656: the opened handle must be a regular file or a FIFO
			// before any truncate or write (never a device).
			if fi, serr := f.Stat(); serr != nil || !(fi.Mode().IsRegular() || fi.Mode()&os.ModeNamedPipe != 0) {
				f.Close()
				return nil, fmt.Errorf("%w: the unload file %q is not a regular file or a FIFO (#656)", errExtTabRefused, path)
			}
		}
		if err == nil && forWrite && flag&os.O_CREATE != 0 { // not on the FIFO reopen
			err = truncateRegular(f)
		}
		return f, err
	}
	refuse := func(why string) error {
		return fmt.Errorf("%w: the server asked for %q, %s (local_data_dir, #51)", errExtTabRefused, path, why)
	}
	root := cn.extTabRoot()
	if root == "" {
		return nil, refuse("and the configured localdatadir cannot be resolved")
	}
	f, err := openBeneath(root, path, flag, 0644)
	if err != nil {
		if errors.Is(err, errSubdirNoWalk) {
			return nil, fmt.Errorf("%w: the server asked for %q, which is below a subdirectory of localdatadir, and this platform has no safe descriptor walk for a write there; write the file directly in localdatadir (#122)", errExtTabRefused, path)
		}
		if errors.Is(err, errDirSwapped) {
			return nil, fmt.Errorf("%w: the server asked for %q, and a directory on that path is a symbolic link or no longer lies inside localdatadir (#98)", errExtTabRefused, path)
		}
		if isSymlinkOpenError(err) {
			return nil, refuse("whose final component is a symbolic link")
		}
		return nil, err
	}
	info, err := f.Stat()
	if err != nil {
		f.Close()
		return nil, refuse(fmt.Sprintf("which cannot be checked after the open: %v", err))
	}
	switch mode := info.Mode(); {
	case mode&os.ModeNamedPipe != 0:
		// A FIFO is allowed: a reader or a writer process on the other end.
	case mode.IsRegular():
		n, ok := linkCount(f, info)
		if !ok {
			f.Close()
			return nil, refuse("whose link count cannot be read")
		}
		if n != 1 {
			f.Close()
			return nil, refuse(fmt.Sprintf("which is a regular file with %d links", n))
		}
	default:
		f.Close()
		return nil, refuse(fmt.Sprintf("which is not a regular file or a FIFO (mode %v)", mode))
	}
	// (#98) The real path of the OPENED descriptor, for a write and a load:
	// a directory swapped for a symlink between the containment check and the
	// open would otherwise redirect the open outside the root. Nothing is
	// removed on a refusal; a file outside the root is not ours to delete.
	if real, ok := fdRealPath(f); ok && !pathInside(root, real) {
		f.Close()
		return nil, fmt.Errorf("%w: the server asked for %q, but the opened file is %q, outside the configured localdatadir (#98)", errExtTabRefused, path, real)
	}
	if !forWrite {
		real, err := resolvePlain(path)
		if root == "" || err != nil || !pathInside(root, real) {
			f.Close()
			return nil, refuse(fmt.Sprintf("which resolves to %q, outside the configured localdatadir", real))
		}
		// The name must still point to the file that was opened.
		if li, err := os.Lstat(path); err != nil || !os.SameFile(li, info) {
			f.Close()
			return nil, refuse("which changed during the open")
		}
	}
	if forWrite && flag&os.O_CREATE != 0 { // #656: the FIFO reopen (no O_CREATE) never truncates
		if err := truncateRegular(f); err != nil {
			return nil, err
		}
	}
	return f, nil
}

// truncateRegular empties an opened regular file (#466). A FIFO or the null
// device is left as it is. On an error the file is closed.
func truncateRegular(f *os.File) error {
	info, err := f.Stat()
	if err == nil && info.Mode().IsRegular() {
		err = f.Truncate(0)
	}
	if err != nil {
		f.Close()
		return fmt.Errorf("cannot empty the unload file %q: %w", f.Name(), err)
	}
	return nil
}

// openExtTabSink opens an unload or log target. A #51 refusal is recorded with
// extRefuse and the null device is opened instead, so the protocol continues
// and the statement fails at ReadyForQuery, as the containment refusal does.
//
// It also returns the name it opened: the timestamp name can differ from
// path (#862 removes that file when the statement fails).
func (cn *conn) openExtTabSink(path string, exclusive bool) (*os.File, string, error) {
	used := path
	f, err := cn.openExtTabMode(path, true, exclusive, true)
	if exclusive && errors.Is(err, errExtTabExists) && cn.unloadTimestamp() {
		// #656 (owner decision): with unloadtimestamp=true a taken name gives
		// NAME.YYYYMMDD-HHMMSS (local time), then .2, .3; each open is
		// exclusive and never follows a symlink. unloadoverwrite wins: this
		// code runs only when the open is exclusive.
		f, used, err = cn.openUniqueName(path + "." + timeNow().Format("20060102-150405"))
		if err == nil {
			msg := fmt.Sprintf("the unload file %q exists already; the driver wrote the rows to %q (unloadtimestamp, #656)", path, used)
			elog.Infof(chopPath(funName()), "WARNING: %s", msg)
			cn.addNotice("WARNING: " + msg)
		}
	}
	if errors.Is(err, errExtTabRefused) {
		cn.extRefuse(err.Error())
		nf, nerr := os.OpenFile(os.DevNull, os.O_WRONLY|os.O_APPEND, 0644)
		return nf, os.DevNull, nerr
	}
	return f, used, err
}

// unloadCreated is a file that this statement created by an exclusive
// create (#862): the name used and the identity of the opened file.
type unloadCreated struct {
	name string
	file *os.File
	info os.FileInfo
	dfd  int // the parent directory fd (Linux), or -1
}

// newUnloadCreated records a created unload file and, where the platform
// allows, its parent directory fd (#862 review).
func newUnloadCreated(name string, f *os.File, fi os.FileInfo) unloadCreated {
	return unloadCreated{name, f, fi, unloadParentFd(name, fi)}
}

// forgetUnloads drops the records and closes their directory fds (#862).
func (cn *conn) forgetUnloads() {
	for _, c := range cn.unloadCreated {
		if c.dfd >= 0 {
			unloadCloseFd(c.dfd)
		}
	}
	cn.unloadCreated = nil
}

// unloadRemove and unloadBeforeCleanup let a test make the removal fail or
// swap the name (#862).
var (
	unloadRemove        = os.Remove
	unloadRemoveAt      = unloadUnlinkAt
	unloadBeforeCleanup func()
)

// removeFailedUnloads runs when a statement fails (#862). Before, a failed
// unload left a 0-byte or partial file, and the #656 no-overwrite rule then
// refused every retry. It removes each file that this statement created by
// an exclusive create, but only when the name still points at that file
// (os.SameFile on Lstat: device and inode, no symlink follow); a swapped
// name stays. The original error stays the error. A failed removal is
// logged as a WARNING and added to the error text, never hidden.
func (cn *conn) removeFailedUnloads(err error) error {
	created := cn.unloadCreated
	defer cn.forgetUnloads()
	if len(created) > 0 && unloadBeforeCleanup != nil {
		unloadBeforeCleanup()
	}
	var problems []string
	for _, c := range created {
		c.file.Close() // Windows cannot remove an open file; a second Close is harmless
		var same bool
		var rm func() error
		if c.dfd >= 0 {
			// Linux: relative to the parent fd of the create (#862 review).
			base := filepath.Base(c.name)
			s, exists, serr := unloadSameAt(c.dfd, base, c.info)
			if !exists && serr == nil {
				continue // already gone
			}
			same = s
			rm = func() error { return unloadRemoveAt(c.dfd, base) }
		} else {
			now, lerr := os.Lstat(c.name)
			if lerr != nil {
				continue // already gone
			}
			same = now.Mode().IsRegular() && os.SameFile(now, c.info)
			name := c.name
			rm = func() error { return unloadRemove(name) }
		}
		if !same {
			elog.Infof(chopPath(funName()), "WARNING: unload failed: the name %q now points at another file; the driver does not remove it (#862)", c.name)
			continue
		}
		if rerr := rm(); rerr != nil && !os.IsNotExist(rerr) {
			note := fmt.Sprintf("the driver could not remove the incomplete unload file %q: %v (#862)", c.name, rerr)
			elog.Infof(chopPath(funName()), "WARNING: %s", note)
			problems = append(problems, note)
			continue
		}
		elog.Infof(chopPath(funName()), "WARNING: unload failed: the driver removed the incomplete file %q (#862)", c.name)
	}
	if len(problems) == 0 || err == nil {
		return err
	}
	return fmt.Errorf("%w; %s", err, strings.Join(problems, "; "))
}
