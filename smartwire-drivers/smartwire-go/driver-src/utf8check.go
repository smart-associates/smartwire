package smartwire

import (
	"errors"
	"fmt"
	"unicode/utf8"
)

// #999: NCHAR and NVARCHAR values, and every text value of a 'D' row, are
// UTF-8 on the wire (#1063: but not JSON, JSONB and JSONPATH, see
// jsonenc.go). Before, the driver converted
// the bytes with string(b) and did no check, so bytes that are not valid
// UTF-8 reached the caller in silence (a later conversion turns them into
// U+FFFD). Now such a value fails the statement with SQLSTATE 22021
// (character_not_in_repertoire), as the Rust driver does since PR #993.

// errInvalidUTF8 marks a UTF-8 value whose bytes are not valid UTF-8.
var errInvalidUTF8 = errors.New("the bytes of a UTF-8 value are not valid UTF-8")

// sqlStateBadChar is the SQLSTATE of a value that the driver cannot decode.
const sqlStateBadChar ErrorCode = "22021"

// firstInvalidUTF8 returns the offset of the first byte that does not start
// a valid UTF-8 sequence, or -1 when b is valid UTF-8.
func firstInvalidUTF8(b []byte) int {
	if utf8.Valid(b) {
		return -1
	}
	at := 0
	for at < len(b) {
		r, n := utf8.DecodeRune(b[at:])
		if r == utf8.RuneError && n <= 1 {
			return at
		}
		at += n
	}
	return -1
}

// utf8String converts the bytes of a UTF-8 value to a string. Invalid bytes
// give an error that wraps errInvalidUTF8 and names the type.
func utf8String(b []byte, typeName string) (string, error) {
	if at := firstInvalidUTF8(b); at >= 0 {
		return "", fmt.Errorf("%w: invalid UTF-8 byte 0x%02x at byte offset %d of a %s value",
			errInvalidUTF8, b[at], at, typeName)
	}
	return string(b), nil
}

// isDecodeError reports whether err is a value that the driver could not
// decode (#946, #999). The bytes were read in full, so the connection is
// in step: such an error is a client-side read error, not a server error.
func isDecodeError(err error) bool {
	return errors.Is(err, errInvalidUTF8) || errors.Is(err, errCharDecode)
}

// newDecodeError is the error of a value that the driver could not decode.
// It carries SQLSTATE 22021 and names the column (1-based) and its name.
func newDecodeError(col int, name string, cause error) *Error {
	label := fmt.Sprintf("column %d", col)
	if name != "" {
		label += " (" + name + ")"
	}
	msg := fmt.Sprintf("smartwire: [22021] %s: %v; the driver read the server answer to its end, and the rows after this one were not returned",
		label, cause)
	return &Error{Severity: "ERROR", Code: sqlStateBadChar, Message: msg, Column: name,
		raw: msg, hasRaw: true, cause: cause}
}
