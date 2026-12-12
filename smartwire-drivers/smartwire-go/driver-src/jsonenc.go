package smartwire

import (
	"strings"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/oid"
)

// #1063 (docs/session-settings.md section 9.11): NPS has no fixed wire
// encoding for JSON, JSONB and JSONPATH values. Measured on NPS 11.2 in a
// LATIN9 database: when every character of a value exists in LATIN9, the
// server sends the value in LATIN9. When one character does not, the
// server sends the UTF-8 bytes of the whole value. The wire has no marker.
// The rule is the same for a table column (DBOS row) and a text row.
//
// So the driver decodes such a value as UTF-8, and as LATIN9 when the
// bytes are not valid UTF-8. That decode never fails. Before, the driver
// refused each LATIN9 value that holds a character above ASCII with
// SQLSTATE 22021 (#999), so the value was not readable at all.
//
// Limit of the server: a LATIN9 value whose bytes are also valid UTF-8
// (for example "Ã©", bytes c3 a9) reads as the UTF-8 character ("é"). The
// bytes cannot show this case. The connection key json_encoding forces
// one decode for a site that knows what its values hold.

// jsonEncoding is the decode of JSON, JSONB and JSONPATH bytes. The zero
// value is auto.
type jsonEncoding int

const (
	jsonAuto   jsonEncoding = iota // UTF-8, else LATIN9: the default
	jsonUTF8                       // strict UTF-8; invalid bytes are 22021
	jsonLatin9                     // always LATIN9
)

// jsonEncodingNames holds the accepted values. The match ignores case.
var jsonEncodingNames = map[string]jsonEncoding{
	"auto": jsonAuto, "utf8": jsonUTF8, "latin9": jsonLatin9,
}

// jsonEncodingFromOpts reads the key json_encoding. NewConnector and
// Connector.open call it, so an unknown value fails before any network
// I/O: a silent fall back to auto would hide a spelling mistake.
func jsonEncodingFromOpts(o values) (jsonEncoding, error) {
	v, ok := o["json_encoding"]
	if !ok {
		return jsonAuto, nil
	}
	if e, ok := jsonEncodingNames[strings.ToLower(v)]; ok {
		return e, nil
	}
	return jsonAuto, fmterrorf("invalid json_encoding %s; allowed values: auto (default), utf8, latin9; no connection was opened", shownValue(v))
}

// checkJSONEncoding is the form of jsonEncodingFromOpts that the
// connection checks use.
func checkJSONEncoding(o values) error {
	_, err := jsonEncodingFromOpts(o)
	return err
}

// decode converts the bytes of one JSON, JSONB or JSONPATH value to a Go
// string. Only utf8 can fail (the error wraps errInvalidUTF8, SQLSTATE
// 22021 under the decode-error rule).
func (e jsonEncoding) decode(b []byte, typeName string) (string, error) {
	switch e {
	case jsonUTF8:
		return utf8String(b, typeName)
	case jsonLatin9:
		return decodeLatin9(b), nil
	default:
		if firstInvalidUTF8(b) < 0 {
			return string(b), nil
		}
		return decodeLatin9(b), nil
	}
}

// isJSONOid tells whether typ is JSON, JSONB or JSONPATH.
func isJSONOid(typ oid.Oid) bool {
	return typ == oid.T_json || typ == oid.T_jsonb || typ == oid.T_jsonpath
}
