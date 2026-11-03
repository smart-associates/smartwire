package smartwire

// Offline test for #29: a load from a client file that does not open. No
// appliance is necessary.

import (
	"bytes"
	"encoding/binary"
	"path/filepath"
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
	if err := cn.xferTable(); err == nil {
		t.Fatal("a load from a missing file returned no error")
	}
	if !cn.bad {
		t.Fatal("the connection is not marked bad; the server ends the session")
	}
	w := rc.written.Bytes()
	if !bytes.HasPrefix(w, []byte{0, 0, 0, 1}) { // client version
		t.Fatalf("no client version first: % x", w)
	}
	f := w[4:]
	if !bytes.HasPrefix(f, []byte{0, 0, 0, EXTAB_SOCK_ERROR}) {
		t.Fatalf("no ERROR frame: % x", f)
	}
	mlen := int(binary.BigEndian.Uint16(f[4:6]))
	msg := f[6 : 6+mlen]
	olen := int(binary.BigEndian.Uint16(f[6+mlen : 8+mlen]))
	obj := f[8+mlen : 8+mlen+olen]
	if !bytes.Contains(msg, []byte("no such file")) || string(obj) != missing {
		t.Fatalf("message %q, object %q", msg, obj)
	}
	if len(f) != 8+mlen+olen {
		t.Fatalf("%d bytes after the frame", len(f)-8-mlen-olen)
	}
}
