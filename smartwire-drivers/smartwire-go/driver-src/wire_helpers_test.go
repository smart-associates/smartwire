package smartwire

// Shared wire helpers for the offline tests. They have no build tag, so every
// platform compiles the tests that use them. The #874 fix moved them here from
// extab_nofollow_test.go, which is Unix-only. On Windows, the untagged tests
// then failed to vet with "undefined: be32" and "undefined: loadScript".

import (
	"bytes"
	"encoding/binary"
	"testing"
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
	// unloadoverwrite=true: these #51 tests reach the link checks, not the
	// #656 exclusive create, which refuses any existing name first.
	cn := &conn{c: newFeedConn(unloadScript(target, []byte("SECRET-ROW\n"))), opts: values{"localdatadir": root, "unloadoverwrite": "true"}}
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
