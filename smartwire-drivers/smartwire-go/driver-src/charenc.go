package smartwire

import (
	"errors"
	"fmt"
	"strings"
	"unicode/utf8"
)

// #946: the connection key char_varchar_encoding selects how the driver
// decodes the CHAR, VARCHAR and VARFIXEDCHAR bytes of a DBOS row (a table
// column). An NPS database stores these types in one byte per character,
// normally LATIN9. Some sites store LATIN1 or raw UTF-8 bytes in them, and
// the LATIN9 decode then gave wrong characters with no sign. NCHAR,
// NVARCHAR and JSON are always UTF-8. A text row ('D') carries the session
// encoding, UTF-8, so the key does not apply there (see textDecode, #374).

// charEncoding is the decode of CHAR and VARCHAR bytes. The zero value is
// LATIN9, so a connection that does not set the key keeps the behaviour
// that the driver had before #946.
type charEncoding int

const (
	encLatin9 charEncoding = iota // ISO 8859-15, the default
	encLatin1                     // ISO 8859-1
	encUTF8
)

func (e charEncoding) String() string {
	switch e {
	case encLatin1:
		return "latin1"
	case encUTF8:
		return "utf8"
	default:
		return "latin9"
	}
}

// charEncodingNames holds the accepted spellings, the same as the Python
// driver accepts. The match ignores case.
var charEncodingNames = map[string]charEncoding{
	"latin9": encLatin9, "latin-9": encLatin9, "iso-8859-15": encLatin9,
	"latin1": encLatin1, "latin": encLatin1, "iso-8859-1": encLatin1,
	"utf8": encUTF8, "utf-8": encUTF8,
}

// errCharDecode marks CHAR or VARCHAR bytes that the configured encoding
// cannot decode.
var errCharDecode = errors.New("the bytes of a CHAR or VARCHAR value are not valid in the configured encoding")

// parseCharVarcharEncoding returns the encoding of a key value. An unknown
// value is an error: a silent fall back to LATIN9 would give wrong
// characters with no sign.
func parseCharVarcharEncoding(v string) (charEncoding, error) {
	if e, ok := charEncodingNames[strings.ToLower(v)]; ok {
		return e, nil
	}
	return encLatin9, fmterrorf("invalid char_varchar_encoding %s; allowed values: latin9 (default), latin-9, iso-8859-15, latin1, latin, iso-8859-1, utf8, utf-8; no connection was opened",
		shownValue(v))
}

// charEncodingFromOpts reads the key. NewConnector and Connector.open call
// it, so an unknown value fails before any network I/O.
func charEncodingFromOpts(o values) (charEncoding, error) {
	v, ok := o["char_varchar_encoding"]
	if !ok {
		return encLatin9, nil
	}
	return parseCharVarcharEncoding(v)
}

// checkCharVarcharEncoding is the form of charEncodingFromOpts that the
// connection checks use.
func checkCharVarcharEncoding(o values) error {
	_, err := charEncodingFromOpts(o)
	return err
}

// decode converts the bytes of one CHAR or VARCHAR value to a Go string.
// Under utf8, bytes that are not valid UTF-8 give an error. A string(b)
// conversion would keep the invalid bytes, and a later conversion would
// turn them into U+FFFD in silence.
func (e charEncoding) decode(b []byte) (string, error) {
	switch e {
	case encLatin1:
		return decodeLatin1(b), nil
	case encUTF8:
		if !utf8.Valid(b) {
			at := 0
			for at < len(b) {
				r, n := utf8.DecodeRune(b[at:])
				if r == utf8.RuneError && n <= 1 {
					break
				}
				at += n
			}
			return "", fmt.Errorf("%w: invalid UTF-8 byte 0x%02x at byte offset %d; set char_varchar_encoding to the encoding of the database",
				errCharDecode, b[at], at)
		}
		return string(b), nil
	default:
		return decodeLatin9(b), nil
	}
}

// decodeLatin1 converts ISO 8859-1 bytes to a Go UTF-8 string: each byte is
// the code point of the same value.
func decodeLatin1(s []byte) string {
	r := make([]rune, len(s))
	for i, b := range s {
		r[i] = rune(b)
	}
	return string(r)
}
