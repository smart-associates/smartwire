package smartwire

// Offline regression test for #673: a query with no FROM clause ('D' text
// row) gave INTERVAL, NCHAR and VARBINARY as []byte of the server text. The
// table path gave string, string and the decoded bytes. The table path also
// padded the INTERVAL fraction ("06.500000"); the server text is "06.5".
// Server texts measured on NPS 7.2 and 11.2.

import (
	"bytes"
	"testing"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/oid"
)

func TestNoFromTypesMatchTablePath673(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, tc := range []struct {
		typ  oid.Oid
		in   string
		want interface{}
	}{
		{oid.T_interval, "-3 days -04:05:06.5", "-3 days -04:05:06.5"},
		{oid.T_nchar, "ab   ", "ab   "},
		{oid.T_varbinary, "X'00FF'", []byte{0x00, 0xff}},
		{oid.T_varbinary, "X''", []byte{}},
		{oid.T_st_geometry, "X'0A'", []byte{0x0a}},
	} {
		got, err := textDecode(nil, []byte(tc.in), tc.typ)
		if err != nil {
			t.Fatalf("%v %q: %v", tc.typ, tc.in, err)
		}
		switch w := tc.want.(type) {
		case string:
			if g, ok := got.(string); !ok || g != w {
				t.Fatalf("%v %q: got %T %q, want string %q", tc.typ, tc.in, got, got, w)
			}
		case []byte:
			if g, ok := got.([]byte); !ok || !bytes.Equal(g, w) {
				t.Fatalf("%v %q: got %T %v, want %v", tc.typ, tc.in, got, got, w)
			}
		}
	}
	if _, err := textDecode(nil, []byte("00FF"), oid.T_varbinary); err == nil {
		t.Fatal("a VARBINARY text that is not X'..' must be an error, not data")
	}
}

func TestIntervalFractionHasNoTrailingZeros673(t *testing.T) {
	us := int64(3_600_000_000)
	for _, tc := range []struct {
		span Interval
		want string
	}{
		{Interval{time: -(3*24*us + 4*us + 5*60_000_000 + 6_500_000)}, "-3 days -04:05:06.5"},
		{Interval{time: 4*us + 5*60_000_000 + 6_000_001}, "04:05:06.000001"},
		{Interval{time: 4*us + 5*60_000_000 + 6_120_000}, "04:05:06.12"},
		{Interval{time: 4*us + 5*60_000_000 + 6_000_000}, "04:05:06"},
	} {
		if got := IntervalToText(&tc.span); got != tc.want {
			t.Fatalf("got %q, want %q", got, tc.want)
		}
	}
}
