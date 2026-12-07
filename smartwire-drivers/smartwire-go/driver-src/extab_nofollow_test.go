//go:build !windows
// +build !windows

package smartwire

// Offline regression tests for #51: with localdatadir set, a symlink or a hard
// link at the final component is refused for a load, an unload and a log
// file. No appliance, no network.

import (
	"bytes"
	"encoding/binary"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

func be32(v int) []byte { b := make([]byte, 4); binary.BigEndian.PutUint32(b, uint32(v)); return b }

// unloadScript is the server side of one unload of payload into name, then 'Z'.
func unloadScript(name string, payload []byte) []byte {
	var s bytes.Buffer
	s.WriteByte('u')
	s.Write(make([]byte, 4+10+16))
	s.Write(be32(len(name)))
	s.WriteString(name)
	s.WriteByte('U')
	s.Write(make([]byte, 4)) // message header
	s.Write(make([]byte, 4)) // receiveAndWriteDatatoExternal pad
	s.Write(be32(EXTAB_SOCK_DATA))
	s.Write(be32(len(payload)))
	s.Write(payload)
	s.Write(be32(EXTAB_SOCK_DONE))
	s.WriteByte('Z')
	s.Write(make([]byte, 4)) // marker
	s.Write(make([]byte, 4)) // length 0 (#152: NPS sends it; the reader reads it)
	return s.Bytes()
}

func runUnload(t *testing.T, root, target string) error {
	t.Helper()
	cn := &conn{c: newFeedConn(unloadScript(target, []byte("SECRET-ROW\n"))), opts: values{"localdatadir": root}}
	_, _, err := cn.simpleExec("select 1")
	return err
}

// loadScript is the server side of a load request for name.
func loadScript(name string) *bytes.Buffer {
	var in bytes.Buffer
	in.Write([]byte{0, 0, 0, 0})
	in.WriteString(name)
	in.WriteByte(0)
	for _, v := range []uint32{1, 1, 65536} {
		binary.Write(&in, binary.BigEndian, v)
	}
	return &in
}

func runLoad(t *testing.T, root, name string) (*conn, []byte, error) {
	t.Helper()
	rc := &scriptConn{in: loadScript(name)}
	cn := &conn{c: rc, opts: values{"localdatadir": root}}
	err := cn.xferTable()
	return cn, rc.written.Bytes(), err
}

func assertLoadRefused(t *testing.T, label, name string, cn *conn, w []byte, err error) {
	t.Helper()
	if err == nil || !cn.bad {
		t.Fatalf("%s: load not refused (err=%v bad=%v)", label, err, cn.bad)
	}
	if bytes.Contains(w, []byte("OUTSIDE-SECRET")) {
		t.Fatalf("%s: the outside file was sent to the server", label)
	}
	f := w[4:]
	if !bytes.HasPrefix(f, []byte{0, 0, 0, EXTAB_SOCK_ERROR}) {
		t.Fatalf("%s: no ERROR frame (DONE reports a successful empty load): % x", label, f)
	}
	// The frame must hold only the fixed text and the name the server sent:
	// no reason, no resolved path (a file-system probing oracle).
	mlen := int(binary.BigEndian.Uint16(f[4:6]))
	msg := string(f[6 : 6+mlen])
	olen := int(binary.BigEndian.Uint16(f[6+mlen : 8+mlen]))
	obj := string(f[8+mlen : 8+mlen+olen])
	if msg != extTabRefusedFrameText {
		t.Fatalf("%s: frame text %q, want only %q", label, msg, extTabRefusedFrameText)
	}
	if obj != name || len(f) != 8+mlen+olen {
		t.Fatalf("%s: frame object %q (want %q), %d bytes total", label, obj, name, len(f))
	}
	// Exact bytes: client version, ERROR, fixed text, server name. No DONE.
	want := []byte{0, 0, 0, 1, 0, 0, 0, EXTAB_SOCK_ERROR}
	for _, s := range []string{extTabRefusedFrameText, name} {
		want = append(want, byte(len(s)>>8), byte(len(s)))
		want = append(want, s...)
	}
	if !bytes.Equal(w, want) {
		t.Fatalf("%s: frame\n% x\nwant\n% x", label, w, want)
	}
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
	got := make(chan []byte, 1)
	go func() {
		f, err := os.Open(fifo)
		if err != nil {
			got <- nil
			return
		}
		defer f.Close()
		var b bytes.Buffer
		b.ReadFrom(f)
		got <- b.Bytes()
	}()
	if err := runUnload(t, root, fifo); err != nil {
		t.Fatalf("fifo unload: %v", err)
	}
	select {
	case b := <-got:
		if string(b) != "SECRET-ROW\n" {
			t.Fatalf("fifo reader got %q", b)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("fifo reader did not finish")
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
	if !strings.Contains(cn.extRefused, "symbolic link") {
		t.Fatalf("log symlink not refused: %q", cn.extRefused)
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
