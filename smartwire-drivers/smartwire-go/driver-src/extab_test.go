package smartwire

// Offline test for #29: a load from a client file that does not open. No
// appliance is necessary.

import (
	"bytes"
	"encoding/binary"
	"path/filepath"
	"strings"
	"testing"
)

// scriptConn is a net.Conn that reads a fixed script and records each write.
type scriptConn struct {
	recordConn
	in *bytes.Buffer
}

func (s *scriptConn) Read(p []byte) (int, error) { return s.in.Read(p) }

func TestFailedLoadSendsTheErrorFrame(t *testing.T) {
	elog.Initialize("OFF", "", "")
	// A missing file in a directory that exists: a missing directory is
	// refused earlier, by the path containment check (GH #5).
	missing := filepath.Join(t.TempDir(), "missing.dat")
	var in bytes.Buffer
	in.Write([]byte{0, 0, 0, 0}) // pad
	in.WriteString(missing)
	in.WriteByte(0)
	for _, v := range []uint32{1, 1, 65536} { // host version, format, block size
		binary.Write(&in, binary.BigEndian, v)
	}
	rc := &scriptConn{in: &in}
	cn := &conn{c: rc}
	defer cn.stopLoadGuard()
	// #292: the transfer returns no error and the connection stays open: the
	// reason goes in the error of the statement, at 'Z'.
	if err := cn.xferTable(); err != nil {
		t.Fatalf("xferTable: %v", err)
	}
	if cn.bad {
		t.Fatal("the connection is marked bad; the 12-byte frame keeps the session")
	}
	if !strings.Contains(cn.extLoadErr, "no such file") || !strings.Contains(cn.extLoadErr, missing) {
		t.Fatalf("local reason %q", cn.extLoadErr)
	}
	// Exactly the client version, then the fixed 12-byte frame. A longer
	// frame makes NPS read byte 13 as a new command and end the session.
	want := append([]byte{0, 0, 0, 1}, 0, 0, 0, 2, 0, 2, 'E', 'R', 0, 2, 'O', 'R')
	if w := rc.written.Bytes(); !bytes.Equal(w, want) {
		t.Fatalf("wrote\n% x\nwant\n% x", w, want)
	}
}
