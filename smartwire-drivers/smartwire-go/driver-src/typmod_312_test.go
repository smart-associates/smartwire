package smartwire

// Offline tests for #312: the typmod header is 16 on NPS 11.2 and 12 on NPS
// 7.2. The driver measures it for each session and never guesses.

import (
	"testing"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/oid"
)

// The values of the issue: the raw typmods of the live row descriptors.
func TestColumnTypeLengthFollowsTheHeader312(t *testing.T) {
	for _, tc := range []struct {
		name   string
		header int
		oid    oid.Oid
		mod    int
		length int64
		prec   int64
		scale  int64
	}{
		{"11.2 varchar(20)", 16, oid.T_varchar, 36, 20, 0, 0},
		{"7.2 varchar(20)", 12, oid.T_varchar, 32, 20, 0, 0},
		{"7.2 char(7)", 12, oid.T_bpchar, 19, 7, 0, 0},
		{"7.2 nvarchar(11)", 12, oid.T_nvarchar, 23, 11, 0, 0},
		{"11.2 numeric(12,3)", 16, oid.T_numeric, 786451, 0, 12, 3},
		{"7.2 numeric(12,3)", 12, oid.T_numeric, 786447, 0, 12, 3},
	} {
		fd := fieldDesc{OID: tc.oid, Mod: tc.mod}
		if tc.oid == oid.T_numeric {
			p, s, ok := fd.PrecisionScale(tc.header)
			if !ok || p != tc.prec || s != tc.scale {
				t.Errorf("%s: precision %d scale %d ok=%v", tc.name, p, s, ok)
			}
			continue
		}
		if l, ok := fd.Length(tc.header); !ok || l != tc.length {
			t.Errorf("%s: length %d ok=%v, want %d", tc.name, l, ok, tc.length)
		}
	}
}

// With no measured header the driver says "not known".
func TestUnknownHeaderIsNotGuessed312(t *testing.T) {
	if _, ok := (fieldDesc{OID: oid.T_varchar, Mod: 36}).Length(0); ok {
		t.Error("length reported with no header")
	}
	if _, _, ok := (fieldDesc{OID: oid.T_numeric, Mod: 786451}).PrecisionScale(0); ok {
		t.Error("precision reported with no header")
	}
}

func rowDescMod(mod int) []byte {
	b := []byte{0, 1}
	b = append(b, wireCstr("X")...)
	b = append(b, be32(int(oid.T_varchar))...)
	b = append(b, 0, 4)
	b = append(b, be32(mod)...)
	b = append(b, 0)
	return wireFrame('T', b)
}

// The probe: the typmod of VARCHAR(1) minus 1 is the header of the session.
func TestSessionMeasuresTheHeader312(t *testing.T) {
	for _, header := range []int{16, 12} {
		cn, _ := scriptedConn(wirePortal(), rowDescMod(1+header), wireDataRow(""), wireTag("SELECT"), wireReady())
		cn.measureTypmodHeader()
		if cn.typmodHeader != header {
			t.Errorf("header %d measured as %d", header, cn.typmodHeader)
		}
	}
	// A failed probe leaves it unknown.
	cn, _ := scriptedConn(wirePortal(), wireError("boom"), wireReady())
	cn.measureTypmodHeader()
	if cn.typmodHeader != 0 {
		t.Errorf("a failed probe gave header %d", cn.typmodHeader)
	}
}
