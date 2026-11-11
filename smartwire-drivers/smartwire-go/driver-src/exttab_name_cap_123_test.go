package smartwire

// Offline regression test for #123: a server-sent external-table file name
// with no NUL terminator must fail at maxExtName bytes, not buffer without
// bound. No appliance, no network.

import (
	"bytes"
	"encoding/binary"
	"testing"
)

func TestExtNameCap123(t *testing.T) {
	elog.Initialize("OFF", "", "")
	long := bytes.Repeat([]byte{'A'}, 4*maxExtName)

	// 'l' (load): 4 pad bytes, then a name with no NUL.
	f := newFeedConn(append([]byte{0, 0, 0, 0}, long...))
	cn := &conn{c: f}
	err := guarded(t, "xferTable", cn, func() error { return cn.xferTable() })
	wantProtocolError(t, "xferTable", cn, err)
	if used := 4 + len(long) - f.in.Len(); used > maxExtName+4 {
		t.Fatalf("xferTable consumed %d bytes, want at most %d", used, maxExtName+4)
	}

	// The shared reader: a name of exactly maxExtName-1 bytes is accepted.
	ok := append(bytes.Repeat([]byte{'B'}, maxExtName-1), 0)
	cn = &conn{c: newFeedConn(ok)}
	var got readBuf
	err = guarded(t, "recvExtName ok", cn, func() error { got = cn.recvExtName(); return nil })
	if err != nil || len(got) != maxExtName-1 {
		t.Fatalf("recvExtName: len %d err %v, want %d and no error", len(got), err, maxExtName-1)
	}

	// 'e' (log): the log directory length word is capped too.
	for _, n := range []int32{-1, maxExtName + 1} {
		w := make([]byte, 4)
		binary.BigEndian.PutUint32(w, uint32(n))
		cn = &conn{c: newFeedConn(w)}
		err = guarded(t, "recvExtLen", cn, func() error { cn.recvExtLen(); return nil })
		wantProtocolError(t, "recvExtLen", cn, err)
	}
}
