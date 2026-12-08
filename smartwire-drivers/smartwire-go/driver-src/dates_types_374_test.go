package smartwire

// Offline regression tests for #374 items 5 and 6: DATE, TIMESTAMP and
// TIMETZ text, and the Go types of BOOLEAN and the integer types in the DBOS
// tuple reader. No appliance, no network.

import (
	"database/sql/driver"
	"encoding/binary"
	"testing"
)

// fixedField374 reads one fixed-size field of type typ that holds data.
func fixedField374(t *testing.T, name string, typ int, data []byte) driver.Value {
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

// days374 gives the NPS DATE value: days since 2000-01-01.
func days374(y, m, d int) int64 { return int64(date2j(y, m, d) - date2j(2000, 1, 1)) }

func TestDateFourDigitYearAndBC374(t *testing.T) {
	for _, tc := range []struct {
		y, m, d int
		want    string
	}{
		{1, 1, 1, "0001-01-01"},
		{-43, 3, 15, "0044-03-15 BC"}, // astronomical year -43 is 44 BC
		{0, 12, 31, "0001-12-31 BC"},
		{2026, 12, 8, "2026-12-08"},
		{9999, 12, 31, "9999-12-31"},
	} {
		b := binary.LittleEndian.AppendUint32(nil, uint32(int32(days374(tc.y, tc.m, tc.d))))
		if got := canonTime428(t, fixedField374(t, "date", NzTypeDate, b), "DATE"); got != tc.want {
			t.Fatalf("DATE %d-%d-%d: got %q, want %q", tc.y, tc.m, tc.d, got, tc.want)
		}
	}
}

func TestTimestampFourDigitYearAndBC374(t *testing.T) {
	const day = int64(86400000000)
	for _, tc := range []struct {
		y, m, d int
		us      int64
		want    string
	}{
		{1, 1, 1, 0, "0001-01-01 00:00:00"},
		{-43, 3, 15, 45000000000, "0044-03-15 12:30:00 BC"},
		{2026, 12, 8, 1, "2026-12-08 00:00:00.000001"},
	} {
		v := days374(tc.y, tc.m, tc.d)*day + tc.us
		b := binary.LittleEndian.AppendUint64(nil, uint64(v))
		if got := canonTime428(t, fixedField374(t, "timestamp", NzTypeTimestamp, b), "TIMESTAMP"); got != tc.want {
			t.Fatalf("TIMESTAMP %d-%d-%d: got %q, want %q", tc.y, tc.m, tc.d, got, tc.want)
		}
	}
}

func TestTimetzKeepsOffset374(t *testing.T) {
	// NPS stores the zone in seconds WEST of UTC: +05:30 is -19800.
	for _, tc := range []struct {
		us   int64
		zone int32
		want string
	}{
		{86399000000, 0, "23:59:59+00:00"},
		{45296789000, -19800, "12:34:56.789+05:30"},
		{0, 28800, "00:00:00-08:00"},
		{3600000000, 1800, "01:00:00-00:30"},
	} {
		b := binary.LittleEndian.AppendUint64(nil, uint64(tc.us))
		b = binary.LittleEndian.AppendUint32(b, uint32(tc.zone))
		if got := canonTime428(t, fixedField374(t, "timetz", NzTypeTimeTz, b), "TIMETZ"); got != tc.want {
			t.Fatalf("TIMETZ %d zone %d: got %q, want %q", tc.us, tc.zone, got, tc.want)
		}
	}
}

func TestBoolIsBool374(t *testing.T) {
	for b, want := range map[byte]bool{1: true, 0: false} {
		if got := fixedField374(t, "bool", NzTypeBool, []byte{b}); got != want {
			t.Fatalf("BOOLEAN %d: got %T %v, want bool %v", b, got, got, want)
		}
	}
}

func TestIntegersAreInt64_374(t *testing.T) {
	for _, tc := range []struct {
		typ  int
		data []byte
		want int64
	}{
		{NzTypeInt1, []byte{0x80}, -128},
		{NzTypeInt2, []byte{0x00, 0x80}, -32768},
		{NzTypeInt, []byte{0x00, 0x00, 0x00, 0x80}, -2147483648},
		{NzTypeInt8, []byte{0, 0, 0, 0, 0, 0, 0, 0x80}, -9223372036854775808},
	} {
		if got := fixedField374(t, "int", tc.typ, tc.data); got != tc.want {
			t.Fatalf("type %d: got %T %v, want int64 %d", tc.typ, got, got, tc.want)
		}
	}
}
