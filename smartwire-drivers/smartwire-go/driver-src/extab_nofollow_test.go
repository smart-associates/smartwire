//go:build !windows
// +build !windows

package smartwire

// Offline regression tests for #51: with localdatadir set, a symlink or a hard
// link at the final component is refused for a load, an unload and a log
// file. No appliance, no network.

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
)

func runLoad(t *testing.T, root, name string) (*conn, []byte, error) {
	t.Helper()
	rc := &scriptConn{in: loadScript(name)}
	cn := &conn{c: rc, opts: values{"localdatadir": root}}
	err := cn.xferTable()
	return cn, rc.written.Bytes(), err
}

func assertLoadRefused(t *testing.T, label, name string, cn *conn, w []byte, err error) {
	t.Helper()
	// #292: the refusal keeps the session (no error from the transfer, the
	// connection is not bad) and records the local reason for 'Z'.
	if err != nil || cn.bad || cn.extLoadErr == "" {
		t.Fatalf("%s: load not refused (err=%v bad=%v reason=%q)", label, err, cn.bad, cn.extLoadErr)
	}
	if bytes.Contains(w, []byte("OUTSIDE-SECRET")) {
		t.Fatalf("%s: the outside file was sent to the server", label)
	}
	// Exact bytes: client version, then the fixed 12-byte ERROR frame. No
	// DONE (it reports a successful empty load), no reason text and no file
	// name (a file-system probing oracle, #51).
	want := append([]byte{0, 0, 0, 1}, extabErrorFrame...)
	if !bytes.Equal(w, want) {
		t.Fatalf("%s: frame\n% x\nwant\n% x", label, w, want)
	}
	cn.stopLoadGuard()
}

func setup(t *testing.T) (root, outside string) {
	root = t.TempDir()
	outside = filepath.Join(t.TempDir(), "outside.dat")
	if err := os.WriteFile(outside, []byte("OUTSIDE-SECRET\n"), 0600); err != nil {
		t.Fatal(err)
	}
	return
}

func TestUnloadRefusesFinalSymlink(t *testing.T) {
	elog.Initialize("OFF", "", "")
	root, outside := setup(t)
	link := filepath.Join(root, "out.dat")
	if err := os.Symlink(outside, link); err != nil {
		t.Fatal(err)
	}
	err := runUnload(t, root, link)
	if err == nil || !strings.Contains(err.Error(), "symbolic link") {
		t.Fatalf("unload through a symlink not refused: %v", err)
	}
	if b, _ := os.ReadFile(outside); string(b) != "OUTSIDE-SECRET\n" {
		t.Fatalf("outside file changed: %q", b)
	}
}

func TestUnloadRefusesHardLink(t *testing.T) {
	elog.Initialize("OFF", "", "")
	root, outside := setup(t)
	link := filepath.Join(root, "out.dat")
	if err := os.Link(outside, link); err != nil {
		t.Skipf("hard link across temp dirs not possible here: %v", err)
	}
	err := runUnload(t, root, link)
	if err == nil || !strings.Contains(err.Error(), "links") {
		t.Fatalf("unload through a hard link not refused: %v", err)
	}
	if b, _ := os.ReadFile(outside); string(b) != "OUTSIDE-SECRET\n" {
		t.Fatalf("outside file changed: %q", b)
	}
}

func TestUnloadPlainFileAndFifoStillWork(t *testing.T) {
	elog.Initialize("OFF", "", "")
	root, _ := setup(t)
	plain := filepath.Join(root, "plain.dat")
	if err := runUnload(t, root, plain); err != nil {
		t.Fatalf("plain unload: %v", err)
	}
	if b, _ := os.ReadFile(plain); string(b) != "SECRET-ROW\n" {
		t.Fatalf("plain unload wrote %q", b)
	}

	fifo := filepath.Join(root, "pipe")
	if err := syscall.Mkfifo(fifo, 0600); err != nil {
		t.Skipf("mkfifo: %v", err)
	}
	// #656: the reader must be open before the unload (an open with no
	// reader is refused). The data stays in the pipe until it is read.
	r, err := os.OpenFile(fifo, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	if err := runUnload(t, root, fifo); err != nil {
		t.Fatalf("fifo unload: %v", err)
	}
	b := make([]byte, 64)
	n, _ := r.Read(b)
	if string(b[:n]) != "SECRET-ROW\n" {
		t.Fatalf("fifo reader got %q", b[:n])
	}
}

func TestLoadRefusesFinalSymlink(t *testing.T) {
	elog.Initialize("OFF", "", "")
	root, outside := setup(t)
	link := filepath.Join(root, "in.dat")
	if err := os.Symlink(outside, link); err != nil {
		t.Fatal(err)
	}
	cn, w, err := runLoad(t, root, link)
	assertLoadRefused(t, "symlink", link, cn, w, err)
}

func TestLoadRefusesHardLink(t *testing.T) {
	elog.Initialize("OFF", "", "")
	root, outside := setup(t)
	link := filepath.Join(root, "in.dat")
	if err := os.Link(outside, link); err != nil {
		t.Skipf("hard link across temp dirs not possible here: %v", err)
	}
	cn, w, err := runLoad(t, root, link)
	assertLoadRefused(t, "hard link", link, cn, w, err)
}

// The containment refusal (a path outside the root) also answers ERROR, not DONE.
func TestLoadOutsideRootSendsErrorNotDone(t *testing.T) {
	elog.Initialize("OFF", "", "")
	root, outside := setup(t)
	cn, w, err := runLoad(t, root, outside)
	assertLoadRefused(t, "outside", outside, cn, w, err)
}

func TestLoadPlainFileStillWorks(t *testing.T) {
	elog.Initialize("OFF", "", "")
	root, _ := setup(t)
	plain := filepath.Join(root, "in.dat")
	os.WriteFile(plain, []byte("ROW\n"), 0600)
	cn, w, err := runLoad(t, root, plain)
	if err != nil || cn.bad {
		t.Fatalf("plain load: err=%v bad=%v", err, cn.bad)
	}
	if !bytes.Contains(w, []byte("ROW\n")) || !bytes.HasSuffix(w, []byte{0, 0, 0, EXTAB_SOCK_DONE}) {
		t.Fatalf("plain load sent % x", w)
	}
}

// The log path ('e') uses the same open: a symlinked .nzlog is refused.
func TestLogFileRefusesFinalSymlink(t *testing.T) {
	elog.Initialize("OFF", "", "")
	root, outside := setup(t)
	if err := os.Symlink(outside, filepath.Join(root, "job.nzlog")); err != nil {
		t.Fatal(err)
	}
	var s bytes.Buffer
	s.Write(be32(4))
	s.WriteString("LOG!")
	s.Write(be32(0))
	cn := &conn{c: newFeedConn(s.Bytes()), opts: values{"localdatadir": root}}
	cn.getFileFromBE(root, "job", 1)
	// #333: a refused log file is skipped with a notice, never a load failure.
	if cn.extRefused != "" {
		t.Fatalf("log refusal must not fail the load: %q", cn.extRefused)
	}
	// #656: the link is not followed; the log goes to a fresh name.
	if n := strings.Join(cn.Notices(), "|"); !strings.Contains(n, "job.nzlog.2") {
		t.Fatalf("no notice that names the new log file: %q", n)
	}
	if b, _ := os.ReadFile(outside); string(b) != "OUTSIDE-SECRET\n" {
		t.Fatalf("outside file changed: %q", b)
	}
}

// getFileFromBE: an unknown log type drains the stream and writes nothing,
// and a log directory that cannot be opened returns false. Behaviour guard
// (a nil *os.File returns ErrInvalid in Go, so the old code did not panic
// here either); it keeps the explicit unknown-type branch and the deferred
// close honest.
func TestLogFileUnknownTypeAndFailedOpenDoNotPanic(t *testing.T) {
	elog.Initialize("OFF", "", "")
	frames := func() []byte {
		var s bytes.Buffer
		s.Write(be32(4))
		s.WriteString("LOG!")
		s.Write(be32(0))
		return s.Bytes()
	}
	dir := t.TempDir()
	for _, tc := range []struct {
		name, logDir string
		logType      int
	}{
		{"unknown log type", dir, 9},
		{"log directory missing", filepath.Join(dir, "does-not-exist"), 1},
	} {
		func() {
			defer func() {
				if r := recover(); r != nil {
					t.Fatalf("%s: panic %v", tc.name, r)
				}
			}()
			cn := &conn{c: newFeedConn(frames()), opts: values{}}
			if ok := cn.getFileFromBE(tc.logDir, "job", tc.logType); ok {
				t.Fatalf("%s: returned true, want false", tc.name)
			}
		}()
	}
	if entries, _ := os.ReadDir(dir); len(entries) != 0 {
		t.Fatalf("unknown log type wrote a file: %v", entries)
	}
}
