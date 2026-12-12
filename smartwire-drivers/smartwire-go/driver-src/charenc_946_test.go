package smartwire

// Offline tests for #946 part 3: the connection key char_varchar_encoding
// selects how the driver decodes CHAR, VARCHAR and VARFIXEDCHAR bytes of a
// DBOS row. latin9 is the default. An unknown value fails before any network
// I/O. Under utf8, bytes that are not valid UTF-8 give an error, never a
// replacement character, an empty string or NULL.

import (
	"context"
	"database/sql/driver"
	"encoding/binary"
	"errors"
	"net"
	"strings"
	"testing"
	"time"
)

// i946Latin9 is '€uro Š ž œ Ÿ' in LATIN9, as an NPS table column sends it.
var i946Latin9 = []byte{0xA4, 'u', 'r', 'o', ' ', 0xA6, ' ', 0xB8, ' ', 0xBD, ' ', 0xBE}

const (
	i946AsLatin9 = "€uro Š ž œ Ÿ"
	i946AsLatin1 = "¤uro ¦ ¸ ½ ¾"
)

// readRow946 reads one DBOS row of one field on a connection with the
// encoding enc (the zero value is the default).
func readRow946(t *testing.T, typ int, val []byte, enc charEncoding, dest []driver.Value) (*conn, error) {
	t.Helper()
	var d DbosTupleDesc
	rec := []byte{0, 0, 0}
	if typ == NzTypeChar {
		d = oneField(NzTypeChar, len(val), 3, 0, 1)
		rec = append(rec, val...)
	} else {
		d = oneField(typ, len(val), 0, 0, 0)
		d.fixedFieldsSize = 3
		rec = binary.LittleEndian.AppendUint16(rec, uint16(len(val)+2))
		rec = append(rec, val...)
	}
	// #999: a decode error reads the answer to its 'Z', so the feed holds
	// the end of the answer too.
	cn := &conn{c: newFeedConn(wireJoin(dbosRow(rec), wireTag("SELECT"), wireReady())), respOpen: true, charVarcharEnc: enc}
	res := &rows{cn: cn, dbosTupleDescriptor: d}
	return cn, guarded(t, "946", cn, func() error { return res.Next(dest) })
}

var i946Types = map[string]int{"CHAR": NzTypeChar, "VARCHAR": NzTypeVarChar, "VARFIXEDCHAR": NzTypeVarFixedChar}

func TestCharVarcharEncodingSpellings946(t *testing.T) {
	for v, want := range map[string]charEncoding{
		"latin9": encLatin9, "LATIN9": encLatin9, "latin-9": encLatin9, "ISO-8859-15": encLatin9,
		"latin1": encLatin1, "Latin1": encLatin1, "latin": encLatin1, "iso-8859-1": encLatin1,
		"utf8": encUTF8, "UTF8": encUTF8, "utf-8": encUTF8, "UTF-8": encUTF8,
	} {
		got, err := parseCharVarcharEncoding(v)
		if err != nil || got != want {
			t.Errorf("%q: got %v %v, want %v", v, got, err, want)
		}
		c, err := NewConnector("host=h char_varchar_encoding=" + v)
		if err != nil {
			t.Errorf("NewConnector with %q: %v", v, err)
			continue
		}
		if e, err := charEncodingFromOpts(c.opts); err != nil || e != want {
			t.Errorf("connector %q: got %v %v, want %v", v, e, err, want)
		}
	}
	// No key: latin9, the behaviour before #946.
	if e, err := charEncodingFromOpts(values{}); err != nil || e != encLatin9 {
		t.Errorf("default: got %v %v", e, err)
	}
	// The key configures the driver; the server must never see it.
	if !connKeys["char_varchar_encoding"] || !isDriverSetting("char_varchar_encoding") {
		t.Errorf("char_varchar_encoding: known=%v driverSetting=%v",
			connKeys["char_varchar_encoding"], isDriverSetting("char_varchar_encoding"))
	}
}

func TestCharVarcharEncodingUnknownFailsAtConnect946(t *testing.T) {
	for _, dsn := range []string{
		"host=h char_varchar_encoding=ebcdic",
		"host=h char_varchar_encoding=''",
		"host=h char_varchar_encoding=latin2",
		"host=h char_varchar_encoding=utf16",
	} {
		_, err := NewConnector(dsn)
		if err == nil || !strings.Contains(err.Error(), "char_varchar_encoding") {
			t.Errorf("%q: error %v, want a char_varchar_encoding error", dsn, err)
		}
	}
	// A Connector made in another way must fail in open, before the dial.
	// The dialer fails the test if the driver dials.
	c := &Connector{opts: values{"host": "h", "port": "5480", "user": "u",
		"char_varchar_encoding": "klingon"}, dialer: noDial946{t}}
	if _, err := c.open(context.Background()); err == nil || !strings.Contains(err.Error(), "char_varchar_encoding") {
		t.Errorf("open: error %v, want a char_varchar_encoding error", err)
	}
}

type noDial946 struct{ t *testing.T }

func (d noDial946) Dial(network, address string) (net.Conn, error) {
	d.t.Errorf("the driver dialed %s with an unknown char_varchar_encoding", address)
	return nil, errors.New("no dial")
}

func (d noDial946) DialTimeout(network, address string, _ time.Duration) (net.Conn, error) {
	return d.Dial(network, address)
}

func TestCharVarcharEncodingDecode946(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for name, typ := range i946Types {
		for _, tc := range []struct {
			enc  charEncoding
			in   []byte
			want string
		}{
			{encLatin9, i946Latin9, i946AsLatin9},
			{encLatin1, i946Latin9, i946AsLatin1},
			{encUTF8, []byte(i946AsLatin9), i946AsLatin9},
			{encUTF8, []byte("plain"), "plain"},
		} {
			dest := make([]driver.Value, 1)
			cn, err := readRow946(t, typ, tc.in, tc.enc, dest)
			if err != nil || cn.bad {
				t.Fatalf("%s %v: err=%v bad=%v", name, tc.enc, err, cn.bad)
			}
			if dest[0] != tc.want {
				t.Errorf("%s %v: got %q, want %q", name, tc.enc, dest[0], tc.want)
			}
		}
	}
}

func TestCharVarcharEncodingLeavesNationalTypes946(t *testing.T) {
	elog.Initialize("OFF", "", "")
	// NVARCHAR stays UTF-8 under latin1 and latin9.
	for _, enc := range []charEncoding{encLatin9, encLatin1} {
		dest := make([]driver.Value, 1)
		if _, err := readRow946(t, NzTypeNVarChar, []byte(i946AsLatin9), enc, dest); err != nil || dest[0] != i946AsLatin9 {
			t.Errorf("NVARCHAR %v: got %q %v", enc, dest[0], err)
		}
	}
}

func TestCharVarcharEncodingInvalidUTF8IsAnError946(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for name, typ := range i946Types {
		dest := []driver.Value{"untouched"}
		cn, err := readRow946(t, typ, i946Latin9, encUTF8, dest)
		if err == nil {
			t.Fatalf("%s: invalid UTF-8 gave %q and no error", name, dest[0])
		}
		if !errors.Is(err, errCharDecode) || !strings.Contains(err.Error(), "char_varchar_encoding") {
			t.Errorf("%s: error %v does not name the cause and the key", name, err)
		}
		// The whole row was read: the connection stays usable.
		if cn.bad {
			t.Errorf("%s: the connection is marked bad", name)
		}
		// rows.Close discards rows with Next(nil): a row that is not
		// returned to the caller must not fail the close.
		if _, err := readRow946(t, typ, i946Latin9, encUTF8, nil); err != nil {
			t.Errorf("%s: discarded row: %v", name, err)
		}
	}
}
