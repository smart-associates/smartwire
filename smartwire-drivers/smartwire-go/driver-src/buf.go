package smartwire

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"syscall"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/oid"
)

// protocolError reports a malformed or truncated server message, or a read
// error in the middle of one (#52). It is raised with panic inside the
// decoders, and errRecover turns it into an error and marks the connection
// bad: after a malformed message the stream position is unknown.
type protocolError struct {
	msg string
	// cause is set when the read failed because the server closed or reset
	// the connection (#526). The text then says so, and errors.Is finds
	// io.EOF or the socket error. The server sent nothing malformed.
	cause error
}

func (e *protocolError) Error() string {
	var ne net.Error
	if e.cause != nil && errors.As(e.cause, &ne) && ne.Timeout() {
		// Review 2 N5 of PR #1034: a read deadline expired (the drain
		// deadline after a cancel). The server did not close anything.
		return "smartwire: the server did not answer before the read deadline (" + e.msg + "): " + e.cause.Error()
	}
	if e.cause != nil {
		return "smartwire: the server closed the connection (" + e.msg + "): " + e.cause.Error()
	}
	return "smartwire: malformed server message: " + e.msg
}

func (e *protocolError) Unwrap() error { return e.cause }

// readFailed raises the error of a failed socket read (#526): a closed or
// reset connection keeps its cause; any other fault is a malformed message.
func readFailed(what string, err error) {
	var ne net.Error
	if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) ||
		errors.Is(err, syscall.ECONNRESET) || errors.Is(err, net.ErrClosed) || errors.As(err, &ne) {
		panic(&protocolError{msg: what, cause: err})
	}
	malformed("%s: %v", what, err)
}

func malformed(format string, args ...interface{}) {
	panic(&protocolError{msg: fmt.Sprintf(format, args...)})
}

type readBuf []byte

// need raises a protocolError when fewer than n bytes remain.
func (b *readBuf) need(n int, what string) {
	if n < 0 || len(*b) < n {
		malformed("%s needs %d bytes, %d remain", what, n, len(*b))
	}
}

func (b *readBuf) int32() (n int) {
	b.need(4, "int32")
	n = int(int32(binary.BigEndian.Uint32(*b)))
	*b = (*b)[4:]
	return
}

func (b *readBuf) oid() (n oid.Oid) {
	b.need(4, "oid")
	n = oid.Oid(binary.BigEndian.Uint32(*b))
	*b = (*b)[4:]
	return
}

// N.B: this is actually an unsigned 16-bit integer, unlike int32
func (b *readBuf) int16() (n int) {
	b.need(2, "int16")
	n = int(binary.BigEndian.Uint16(*b))
	*b = (*b)[2:]
	return
}

// string returns the text up to the NUL terminator. A missing terminator
// gives "" and consumes nothing, as before #52: several fork call sites read
// fixed-size buffers that may hold no terminator.
func (b *readBuf) string() string {
	i := bytes.IndexByte(*b, 0)
	if i < 0 {
		elog.Infoln(chopPath(funName()), "invalid message format; expected string terminator")
		return ""
	}
	s := (*b)[:i]
	*b = (*b)[i+1:]
	return string(s)
}

func (b *readBuf) next(n int) (v []byte) {
	b.need(n, "field")
	v = (*b)[:n]
	*b = (*b)[n:]
	return
}

func (b *readBuf) byte() byte {
	return b.next(1)[0]
}

// recvN reads n bytes for a decoder that runs under errRecover. A read error
// marks the connection bad and raises a protocolError: before #52 the callers
// ignored the error and decoded a zero-filled buffer.
func (cn *conn) recvN(n int) readBuf {
	r, err := cn.recv_n_bytes(n)
	if err != nil {
		cn.bad = true
		readFailed(fmt.Sprintf("read of %d bytes failed", n), err)
	}
	return r
}

// recvByte is recvN for one byte.
func (cn *conn) recvByte() byte {
	t, err := cn.recvSingleByte()
	if err != nil {
		cn.bad = true
		readFailed("read of 1 byte failed", err)
	}
	return t
}

// maxExtName caps a server-sent external-table file name or log directory
// (#123, as #95 and #115 do in the other drivers).
const maxExtName = 65536

// recvExtName reads a NUL-terminated external-table file name. A name of
// maxExtName bytes or more marks the connection bad and raises a
// protocolError, so a server cannot make the client buffer without bound.
func (cn *conn) recvExtName() readBuf {
	var name readBuf
	for c := cn.recvByte(); c != 0; c = cn.recvByte() {
		if len(name) >= maxExtName-1 {
			cn.bad = true
			malformed("external table file name of %d bytes or more", maxExtName)
		}
		name = append(name, c)
	}
	return name
}

// recvExtLen reads the length word of a length-prefixed external-table name
// and refuses a value outside 0..maxExtName.
func (cn *conn) recvExtLen() int {
	b := cn.recvN(4)
	n := b.int32()
	if n < 0 || n > maxExtName {
		cn.bad = true
		malformed("external table name length %d outside 0..%d", n, maxExtName)
	}
	return n
}

type writeBuf struct {
	buf []byte
	pos int
}

func (b *writeBuf) int32(n int) {
	x := make([]byte, 4)
	binary.BigEndian.PutUint32(x, uint32(n))
	b.buf = append(b.buf, x...)
}

func (b *writeBuf) int16(n int) {
	x := make([]byte, 2)
	binary.BigEndian.PutUint16(x, uint16(n))
	b.buf = append(b.buf, x...)
}

func (b *writeBuf) string(s string) {
	b.buf = append(b.buf, (s + "\000")...)
}

func (b *writeBuf) byte(c byte) {
	b.buf = append(b.buf, c)
}

func (b *writeBuf) bytes(v []byte) {
	b.buf = append(b.buf, v...)
}

func (b *writeBuf) wrap() []byte {
	p := b.buf[b.pos:]
	binary.BigEndian.PutUint32(p, uint32(len(p)))
	return b.buf
}

func (b *writeBuf) next(c byte) {
	p := b.buf[b.pos:]
	binary.BigEndian.PutUint32(p, uint32(len(p)))
	b.pos = len(b.buf) + 1
	b.buf = append(b.buf, c, 0, 0, 0, 0)
}
