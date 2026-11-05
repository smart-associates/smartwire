package smartwire

// Offline regression tests for #52: a malformed server message gives a driver
// error, not a panic, a huge allocation or a hang. No appliance, no network.

import (
	"bufio"
	"bytes"
	"database/sql/driver"
	"encoding/binary"
	"errors"
	"runtime"
	"testing"
	"time"
)

// guarded runs f under errRecover and fails the test on a panic or when f
// does not return within the timeout.
func guarded(t *testing.T, name string, cn *conn, f func() error) error {
	t.Helper()
	type out struct {
		err   error
		panic interface{}
	}
	done := make(chan out, 1)
	go func() {
		var o out
		defer func() {
			if v := recover(); v != nil {
				o.panic = v
			}
			done <- o
		}()
		o.err = func() (err error) {
			defer cn.errRecover(&err)
			return f()
		}()
	}()
	select {
	case o := <-done:
		if o.panic != nil {
			t.Fatalf("%s: panic %v", name, o.panic)
		}
		return o.err
	case <-time.After(3 * time.Second):
		t.Fatalf("%s: no return within 3 s (hang)", name)
	}
	return nil
}

func wantProtocolError(t *testing.T, name string, cn *conn, err error) {
	t.Helper()
	var pe *protocolError
	if !errors.As(err, &pe) {
		t.Fatalf("%s: err = %v (%T), want a malformed-message error", name, err, err)
	}
	if !cn.bad {
		t.Fatalf("%s: cn.bad not set", name)
	}
}

// buf.go: every readBuf accessor checks the remaining length.
func TestReadBufShortReadsAreProtocolErrors(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for name, f := range map[string]func(*readBuf){
		"int32":   func(b *readBuf) { b.int32() },
		"int16":   func(b *readBuf) { b.int16() },
		"oid":     func(b *readBuf) { b.oid() },
		"next":    func(b *readBuf) { b.next(5) },
		"next<0":  func(b *readBuf) { b.next(-1) },
		"byte":    func(b *readBuf) { e := readBuf{}; e.byte() },
		"rowdesc": func(b *readBuf) { parsePortalRowDescribe(b) },
		"error":   func(b *readBuf) { e := readBuf{'S'}; parseError(&e) },
		"notify":  func(b *readBuf) { recvNotification(b) },
	} {
		// The accessor itself must raise a protocolError, not a runtime
		// fault, so that callers outside errRecover (the notify goroutine)
		// also see an error.
		var got interface{}
		func() {
			defer func() { got = recover() }()
			b := readBuf{0}
			f(&b)
		}()
		if _, ok := got.(*protocolError); !ok {
			t.Errorf("%s: raised %T %v, want *protocolError", name, got, got)
		}
	}
}

// error.go: a runtime fault in a decoder is an error, not a process crash.
func TestErrRecoverTurnsRuntimeFaultIntoError(t *testing.T) {
	elog.Initialize("OFF", "", "")
	cn := &conn{}
	err := guarded(t, "index", cn, func() error {
		var s []int
		i := 3
		_ = s[i]
		return nil
	})
	wantProtocolError(t, "index", cn, err)
}

// A DBOS descriptor field count that the message cannot hold is refused
// before any allocation.
func TestDbosDescriptorHugeFieldCount(t *testing.T) {
	elog.Initialize("OFF", "", "")
	msg := make(readBuf, 9*4+8)
	binary.BigEndian.PutUint32(msg[8*4:], 1<<24) // numFields
	cn := &conn{}
	res := &rows{cn: cn}
	var before, after runtime.MemStats
	runtime.ReadMemStats(&before)
	err := guarded(t, "numFields", cn, func() error { m := msg; res.Res_get_dbos_column_descriptions(&m); return nil })
	runtime.ReadMemStats(&after)
	wantProtocolError(t, "numFields", cn, err)
	if grew := after.TotalAlloc - before.TotalAlloc; grew > 16<<20 {
		t.Fatalf("descriptor allocated %d bytes for a 44-byte message", grew)
	}
}

// dbosRow is a 'Y' message holding rec.
func dbosRow(rec []byte) []byte {
	m := append([]byte{'Y'}, make([]byte, 8)...)
	m = append(m, be32(len(rec))...)
	return append(m, rec...)
}

func oneField(typ, size, offset, phys, fixed int) DbosTupleDesc {
	return DbosTupleDesc{numFields: 1, field_type: []int{typ}, field_size: []int{size},
		field_offset: []int{offset}, field_physField: []int{phys}, field_fixedSize: []int{fixed}}
}

func readRow(t *testing.T, name string, d DbosTupleDesc, rec []byte, dest []driver.Value) (*conn, error) {
	t.Helper()
	cn := &conn{c: newFeedConn(dbosRow(rec))}
	res := &rows{cn: cn, dbosTupleDescriptor: d}
	return cn, guarded(t, name, cn, func() error { return res.Next(dest) })
}

func TestDbosTupleMalformed(t *testing.T) {
	elog.Initialize("OFF", "", "")
	rec := []byte{0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8}
	cases := []struct {
		name string
		d    DbosTupleDesc
		rec  []byte
	}{
		// INT8 declared 1 byte: the decoder read 8 bytes through an unsafe
		// pointer, past the end of the field.
		{"int8 short", oneField(NzTypeInt8, 1, 10, 0, 1), rec},
		{"physField out of range", oneField(NzTypeInt8, 8, 3, 99, 1), rec},
		{"offset past record", oneField(NzTypeInt8, 8, 1000, 0, 1), rec},
		{"record shorter than bitmap", oneField(NzTypeInt8, 8, 3, 0, 1), []byte{0}},
		{"varchar length 0", oneField(NzTypeVarChar, 10, 1<<31-1, 0, 0), []byte{0, 0, 0, 0, 0}},
		{"char huge", oneField(NzTypeChar, 1<<30, 3, 0, 1), rec},
	}
	for _, tc := range cases {
		cn, err := readRow(t, tc.name, tc.d, tc.rec, make([]driver.Value, 1))
		wantProtocolError(t, tc.name, cn, err)
	}
}

// rows.Close calls Next(nil); a DBOS row then must be discarded, not panic.
func TestDbosTupleNilDestIsDiscarded(t *testing.T) {
	elog.Initialize("OFF", "", "")
	rec := []byte{0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0}
	d := oneField(NzTypeInt8, 8, 3, 0, 1)
	if cn, err := readRow(t, "nil dest", d, rec, nil); err != nil || cn.bad {
		t.Fatalf("nil dest: err=%v bad=%v", err, cn.bad)
	}
	dest := make([]driver.Value, 1)
	if _, err := readRow(t, "good", d, rec, dest); err != nil || dest[0] != int64(1) {
		t.Fatalf("good row: err=%v value=%v", err, dest[0])
	}
}

// A load block size of 0 looped forever; -1 panicked; 2^30 allocated 1 GB.
func TestLoadBlockSizeChecked(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, size := range []int{0, -1, 1 << 30} {
		var in bytes.Buffer
		in.Write([]byte{0, 0, 0, 0})
		in.WriteString("/dev/null")
		in.WriteByte(0)
		in.Write(be32(1))
		in.Write(be32(1))
		in.Write(be32(size))
		cn := &conn{c: &scriptConn{in: &in}}
		err := guarded(t, "block size", cn, cn.xferTable)
		wantProtocolError(t, "block size", cn, err)
	}
}

// A read error inside a message ends the statement and marks the
// connection bad; before #52 the error was ignored and zeros decoded.
func TestTruncatedMessageMarksConnectionBad(t *testing.T) {
	elog.Initialize("OFF", "", "")
	script := []byte{'C', 0, 0, 0, 0, 0, 0, 0, 100, 'I', 'N'}
	cn := &conn{c: newFeedConn(script)}
	_, err := cn.Exec("insert", nil)
	if err == nil || !cn.bad {
		t.Fatalf("truncated CommandComplete: err=%v bad=%v", err, cn.bad)
	}
}

// copy.go: the CopyIn response goroutine recovers a decoder panic.
func TestCopyInResploopSurvivesMalformedError(t *testing.T) {
	elog.Initialize("OFF", "", "")
	msg := []byte{'E', 0, 0, 0, 5, 0, 0, 'S'} // 'S' field with no terminators
	cn := &conn{}
	cn.buf = bufio.NewReader(bytes.NewReader(msg))
	ci := &copyin{cn: cn, done: make(chan bool, 1)}
	go ci.resploop()
	select {
	case <-ci.done:
	case <-time.After(3 * time.Second):
		t.Fatal("resploop did not finish")
	}
	if ci.err == nil || !cn.bad {
		t.Fatalf("err=%v bad=%v", ci.err, cn.bad)
	}
}
