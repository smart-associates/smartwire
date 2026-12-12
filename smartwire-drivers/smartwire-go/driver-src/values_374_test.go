package smartwire

// Offline regression tests for #374: silent wrong values in the DBOS tuple
// reader and in the text ('D') row decoder. No appliance, no network.

import (
	"bytes"
	"database/sql/driver"
	"encoding/binary"
	"math"
	"testing"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/oid"
)

// fixedRow reads one fixed-size field of type typ that holds data.
func fixedRow(t *testing.T, name string, typ int, data []byte) driver.Value {
	t.Helper()
	elog.Initialize("OFF", "", "")
	rec := append([]byte{0, 0, 0}, data...) // 2-byte length, 1-byte null bitmap
	d := oneField(typ, len(data), 3, 0, len(data))
	d.fixedFieldsSize = 3 + len(data)
	dest := make([]driver.Value, 1)
	cn, err := readRow(t, name, d, rec, dest)
	if err != nil || cn.bad {
		t.Fatalf("%s: err=%v bad=%v", name, err, cn.bad)
	}
	return dest[0]
}

// varRow reads one varying field of type typ that holds data.
func varRow(t *testing.T, name string, typ, size int, data []byte) driver.Value {
	t.Helper()
	elog.Initialize("OFF", "", "")
	rec := []byte{0, 0, 0}
	rec = binary.LittleEndian.AppendUint16(rec, uint16(len(data)+2))
	rec = append(rec, data...)
	d := oneField(typ, size, 0, 0, 0)
	d.fixedFieldsSize = 3
	dest := make([]driver.Value, 1)
	cn, err := readRow(t, name, d, rec, dest)
	if err != nil || cn.bad {
		t.Fatalf("%s: err=%v bad=%v", name, err, cn.bad)
	}
	return dest[0]
}

func le64(v uint64) []byte { return binary.LittleEndian.AppendUint64(nil, v) }

func TestDoubleKeepsAllDigits374(t *testing.T) {
	for _, f := range []float64{math.MaxFloat64, -math.MaxFloat64, 2.2250738585072014e-308, 123456789012345.6, 0.1} {
		got := fixedRow(t, "double", NzTypeDouble, le64(math.Float64bits(f)))
		if v, ok := got.(float64); !ok || v != f {
			t.Fatalf("DOUBLE %v: got %T %v, want float64 %v", f, got, got, f)
		}
	}
}

func TestTimeKeepsMicroseconds374(t *testing.T) {
	for _, tc := range []struct {
		us   uint64
		want string
	}{
		{86399999999, "23:59:59.999999"},
		{43200000123, "12:00:00.000123"},
		{43200500000, "12:00:00.5"},
		{3723000000, "01:02:03"},
	} {
		if got := canonTime428(t, fixedRow(t, "time", NzTypeTime, le64(tc.us)), "TIME"); got != tc.want {
			t.Fatalf("TIME %d us: got %q, want %q", tc.us, got, tc.want)
		}
	}
}

func TestVarbinaryIsBytes374(t *testing.T) {
	data := []byte{0x00, 0xff, 0x27, 0x80}
	got := varRow(t, "varbinary", NzTypeVarBinary, 10, data)
	b, ok := got.([]byte)
	if !ok || !bytes.Equal(b, data) {
		t.Fatalf("VARBINARY: got %T %q, want []byte %x", got, got, data)
	}
}

func TestTextRowVarcharIsUTF8_374(t *testing.T) {
	// Measured on NPS 7.2 and 11.2: a 'D' text row carries the session
	// encoding (nz_encoding utf8), so '€' arrives as e2 82 ac.
	for _, typ := range []oid.Oid{oid.T_varchar, oid.T_bpchar, oid.T_char} {
		got, err := textDecode(nil, []byte("\xe2\x82\xac \xc5\xa0"), typ)
		if err != nil || got != "€ Š" {
			t.Fatalf("oid %d: got %q err=%v, want \"€ Š\"", typ, got, err)
		}
	}
}
