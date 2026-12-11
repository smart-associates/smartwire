package smartwire

// Offline tests for #1063 (docs/session-settings.md section 9.11): a JSON,
// JSONB or JSONPATH value decodes as UTF-8, and as LATIN9 when its bytes
// are not valid UTF-8. It never fails with SQLSTATE 22021, unless the key
// json_encoding=utf8 forces the strict decode. No appliance.

import (
	"context"
	"database/sql/driver"
	"strings"
	"testing"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/oid"
)

// The byte forms that NPS 11.2 sends (measured, issue #1063).
var (
	i1063Latin9    = []byte{'{', '"', 'a', '"', ':', '"', 0xE9, 0xA4, '"', '}'} // {"a":"é€"} in LATIN9
	i1063UTF8      = []byte(`{"a":"é€ż"}`)                                      // one character is not in LATIN9
	i1063Ambiguous = []byte{0xC3, 0xA9}                                         // "Ã©" in LATIN9, "é" in UTF-8
)

func TestJSONEncodingDecode1063(t *testing.T) {
	for _, tc := range []struct {
		enc     jsonEncoding
		in      []byte
		want    string
		wantErr bool
	}{
		{jsonAuto, i1063Latin9, `{"a":"é€"}`, false},
		{jsonAuto, i1063UTF8, `{"a":"é€ż"}`, false},
		{jsonAuto, i1063Ambiguous, "é", false}, // the documented limit
		{jsonAuto, []byte("plain"), "plain", false},
		{jsonAuto, nil, "", false},
		{jsonUTF8, i1063UTF8, `{"a":"é€ż"}`, false},
		{jsonUTF8, i1063Latin9, "", true},
		{jsonLatin9, i1063Latin9, `{"a":"é€"}`, false},
		{jsonLatin9, i1063Ambiguous, "Ã©", false},
	} {
		got, err := tc.enc.decode(tc.in, "JSON")
		if (err != nil) != tc.wantErr || got != tc.want {
			t.Errorf("mode %d, bytes % x: got %q, %v; want %q, error %v", tc.enc, tc.in, got, err, tc.want, tc.wantErr)
		}
		if err != nil && !isDecodeError(err) {
			t.Errorf("mode %d: %v is not a decode error (22021)", tc.enc, err)
		}
	}
}

func TestJSONEncodingKey1063(t *testing.T) {
	for v, want := range map[string]jsonEncoding{"auto": jsonAuto, "AUTO": jsonAuto, "utf8": jsonUTF8, "Utf8": jsonUTF8, "latin9": jsonLatin9, "LATIN9": jsonLatin9} {
		got, err := jsonEncodingFromOpts(values{"json_encoding": v})
		if err != nil || got != want {
			t.Errorf("json_encoding=%s: %d, %v", v, got, err)
		}
	}
	if got, err := jsonEncodingFromOpts(values{}); err != nil || got != jsonAuto {
		t.Errorf("no key: %d, %v, want auto", got, err)
	}
	// The key is a driver key: the DSN check accepts it, and the driver
	// never sends it to the server as a session parameter.
	if !connKeys["json_encoding"] || !isDriverSetting("json_encoding") {
		t.Errorf("json_encoding: connKeys=%v isDriverSetting=%v", connKeys["json_encoding"], isDriverSetting("json_encoding"))
	}
	for _, dsn := range []string{
		"host=h json_encoding=latin1",
		"host=h json_encoding=''",
		"host=h json_encoding=utf-16",
	} {
		if _, err := NewConnector(dsn); err == nil || !strings.Contains(err.Error(), "json_encoding") {
			t.Errorf("%q: error %v, want a json_encoding error", dsn, err)
		}
	}
	// A Connector made in another way fails in open, before the dial.
	c := &Connector{opts: values{"host": "h", "port": "5480", "user": "u", "json_encoding": "klingon"}, dialer: noDial946{t}}
	if _, err := c.open(context.Background()); err == nil || !strings.Contains(err.Error(), "json_encoding") {
		t.Errorf("open: error %v, want a json_encoding error", err)
	}
}

// The table path (DBOS row).
func TestJSONDbosRow1063(t *testing.T) {
	for name, typ := range i1063DbosTypes {
		for _, tc := range []struct {
			enc  jsonEncoding
			in   []byte
			want string // "" means SQLSTATE 22021
		}{
			{jsonAuto, i1063Latin9, `{"a":"é€"}`},
			{jsonAuto, i1063UTF8, `{"a":"é€ż"}`},
			{jsonLatin9, i1063Latin9, `{"a":"é€"}`},
			{jsonUTF8, i1063UTF8, `{"a":"é€ż"}`},
			{jsonUTF8, i1063Latin9, ""},
		} {
			cn, res := dbosConn999(typ, tc.in, wireTag("SELECT"), wireReady())
			cn.jsonEnc = tc.enc
			dest := make([]driver.Value, 1)
			err := guarded(t, name, cn, func() error { return res.Next(dest) })
			if tc.want == "" {
				wantCode(t, name+" utf8", err, sqlStateBadChar)
			} else if err != nil || dest[0] != tc.want {
				t.Errorf("%s mode %d, bytes % x: got %q, %v; want %q", name, tc.enc, tc.in, dest[0], err, tc.want)
			}
			// After the decode error the answer is read to its 'Z'.
			if cn.bad || (tc.want == "" && cn.respOpen) {
				t.Errorf("%s mode %d: bad=%v respOpen=%v", name, tc.enc, cn.bad, cn.respOpen)
			}
		}
	}
}

// The text-row path ('D'). NCHAR and NVARCHAR stay strict beside it.
func TestJSONTextRow1063(t *testing.T) {
	read := func(typ oid.Oid, enc jsonEncoding, val []byte) (string, error, *conn) {
		cn, _ := scriptedConn(wirePortal(), wireRowDescOid999("J1063", typ), wireDataRow(string(val)), wireTag("SELECT"), wireReady())
		cn.jsonEnc = enc
		dest := make([]driver.Value, 1)
		err := guarded(t, oid.TypeName[typ], cn, func() error {
			r, err := cn.QueryContext(context.Background(), "SELECT J1063", nil)
			if err != nil {
				return err
			}
			defer r.Close()
			return r.Next(dest)
		})
		s, _ := dest[0].(string)
		return s, err, cn
	}
	for _, typ := range []oid.Oid{oid.T_json, oid.T_jsonb, oid.T_jsonpath} {
		name := oid.TypeName[typ]
		if got, err, _ := read(typ, jsonAuto, i1063Latin9); err != nil || got != `{"a":"é€"}` {
			t.Errorf("%s auto, LATIN9 bytes: %q, %v", name, got, err)
		}
		if got, err, _ := read(typ, jsonAuto, i1063UTF8); err != nil || got != `{"a":"é€ż"}` {
			t.Errorf("%s auto, UTF-8 bytes: %q, %v", name, got, err)
		}
		if got, err, _ := read(typ, jsonLatin9, i1063Ambiguous); err != nil || got != "Ã©" {
			t.Errorf("%s latin9: %q, %v", name, got, err)
		}
		_, err, cn := read(typ, jsonUTF8, i1063Latin9)
		wantCode(t, name+" utf8", err, sqlStateBadChar)
		if cn.bad || cn.respOpen {
			t.Errorf("%s utf8: bad=%v respOpen=%v", name, cn.bad, cn.respOpen)
		}
	}
	// The rule is for the JSON types only.
	if _, err, _ := read(oid.T_nvarchar, jsonAuto, i1063Latin9); err == nil {
		t.Error("NVARCHAR with LATIN9 bytes gave no error: it must stay strict UTF-8")
	}
}
