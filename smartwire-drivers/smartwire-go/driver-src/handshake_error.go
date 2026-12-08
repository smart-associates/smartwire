package smartwire

import (
	"bytes"
	"encoding/binary"
	"strings"
	"time"
)

// The error text that NPS sends in the handshake has three forms (#273):
//
//   - bare text: the text and a NUL (a wrong password);
//   - framed: an int32 zero marker, an int32 length, then the text (a wrong
//     database name);
//   - length only: an int32 length, then the text.
//
// The old reader called readBuf.string on the bytes. The zero marker of the
// framed form is a NUL at byte 0, so it read an empty text and the reason of
// a wrong database name was lost.

const (
	handshakeErrMax      = 2000
	handshakeErrDeadline = 5 * time.Second
)

// parseHandshakeError returns the text of the error bytes in buf and whether
// buf holds the whole message. It never reads past a frame: the length of a
// framed form limits the text, and the text of the bare form ends at its NUL.
func parseHandshakeError(buf []byte) (text string, complete bool) {
	// One to three bytes that start with 0x00 may be the start of a framed
	// message: wait for more, never return an empty reason.
	if n := len(buf); n > 0 && n < 4 && buf[0] == 0 {
		return "", false
	}
	if len(buf) >= 4 && bytes.Equal(buf[:4], []byte{0, 0, 0, 0}) {
		// Framed: marker, length, text. A message with a zero marker and
		// fewer than 8 bytes is not complete.
		if len(buf) < 8 {
			return "", false
		}
		n := int(binary.BigEndian.Uint32(buf[4:8]))
		if n < 0 || n > handshakeErrMax {
			// A length that no message of ours has: read what comes until the
			// connection ends, and use the text up to its NUL.
			return cleanErrText(buf[8:]), false
		}
		if len(buf)-8 < n {
			return cleanErrText(buf[8:]), false
		}
		return cleanErrText(buf[8 : 8+n]), true
	}
	if len(buf) >= 4 {
		// Length only. Bare text starts with printable letters, so the four
		// bytes of a text are a huge number and fail the range test.
		n := int(binary.BigEndian.Uint32(buf[:4]))
		if n > 0 && n <= handshakeErrMax {
			rest := buf[4:]
			if len(rest) >= n {
				return cleanErrText(rest[:n]), true
			}
			return cleanErrText(rest), false
		}
	}
	if i := bytes.IndexByte(buf, 0); i >= 0 {
		return cleanErrText(buf[:i]), true
	}
	return cleanErrText(buf), false
}

// cleanErrText cuts the text at its first NUL and trims the line end.
func cleanErrText(b []byte) string {
	if i := bytes.IndexByte(b, 0); i >= 0 {
		b = b[:i]
	}
	return strings.TrimSpace(string(b))
}

// recvHandshakeError reads the error text that follows an 'E' (or any
// unexpected byte) in the handshake. It stops at the end of the message, at
// handshakeErrMax bytes, at a read error, or at ONE deadline, whichever comes
// first, and it returns the text that it has. The server closes the session
// after the text, so a read error is expected. The connection is marked bad
// by the caller. A deadline that cannot be set is not an error here: the
// connect timeout still applies.
func (cn *conn) recvHandshakeError(first []byte) (text string, rerr error) {
	buf := append([]byte(nil), first...)
	_ = cn.c.SetReadDeadline(time.Now().Add(handshakeErrDeadline))
	tmp := make([]byte, 512)
	for len(buf) < handshakeErrMax {
		if t, done := parseHandshakeError(buf); done {
			return t, nil
		}
		n, err := cn.c.Read(tmp)
		buf = append(buf, tmp[:n]...)
		if err != nil {
			rerr = err
			break
		}
	}
	text, _ = parseHandshakeError(buf)
	return text, rerr
}
