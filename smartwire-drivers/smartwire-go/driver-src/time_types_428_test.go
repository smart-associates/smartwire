package smartwire

// Offline tests for #428: a table (DBOS tuple) DATE, TIMESTAMP, TIME and
// TIMETZ value is a time.Time, equal to the value that the text row path
// gives for the same text; NVARCHAR is a string; FLOAT4 is a float64; and
// ColumnTypeScanType names the type of the value. No appliance.

import (
	"encoding/binary"
	"fmt"
	"math"
	"reflect"
	"testing"
	"time"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/oid"
)

// canonTime428 renders a time.Time as NPS text, with " BC" for a year <= 0.
// It fails the test when v is not a time.Time.
func canonTime428(t *testing.T, v interface{}, kind string) string {
	t.Helper()
	tm, ok := v.(time.Time)
	if !ok {
		t.Fatalf("%s: got %T %v, want time.Time", kind, v, v)
	}
	y, bc := tm.Year(), ""
	if y <= 0 {
		y, bc = 1-y, " BC"
	}
	hms := fmt.Sprintf("%02d:%02d:%02d", tm.Hour(), tm.Minute(), tm.Second())
	if us := tm.Nanosecond() / 1000; us != 0 {
		hms += "." + trimZeros428(fmt.Sprintf("%06d", us))
	}
	d := fmt.Sprintf("%04d-%02d-%02d", y, int(tm.Month()), tm.Day())
	switch kind {
	case "DATE":
		return d + bc
	case "TIME":
		return hms
	case "TIMETZ":
		_, off := tm.Zone()
		s := "+"
		if off < 0 {
			s, off = "-", -off
		}
		return fmt.Sprintf("%s%s%02d:%02d", hms, s, off/3600, off%3600/60)
	}
	return d + " " + hms + bc
}

func trimZeros428(s string) string {
	for len(s) > 0 && s[len(s)-1] == '0' {
		s = s[:len(s)-1]
	}
	return s
}

// The DBOS value equals the text-path value of the same text, BC included.
func TestDbosDateTimestampEqualTextPath428(t *testing.T) {
	const day = int64(86400000000)
	for _, tc := range []struct {
		y, m, d int
		us      int64
		text    string
	}{
		{2024, 1, 2, 0, "2024-01-02"},
		{-43, 3, 15, 0, "0044-03-15 BC"},
		{2024, 3, 10, 9000000000, "2024-03-10 02:30:00"},
		{-43, 3, 15, 45000000001, "0044-03-15 12:30:00.000001 BC"},
	} {
		want, err := ParseTimestamp(nil, tc.text)
		if err != nil {
			t.Fatal(err)
		}
		var got interface{}
		if tc.us == 0 && len(tc.text) <= 13 {
			got = fixedField374(t, "date", NzTypeDate, binary.LittleEndian.AppendUint32(nil, uint32(int32(days374(tc.y, tc.m, tc.d)))))
		} else {
			got = fixedField374(t, "timestamp", NzTypeTimestamp, binary.LittleEndian.AppendUint64(nil, uint64(days374(tc.y, tc.m, tc.d)*day+tc.us)))
		}
		gt, ok := got.(time.Time)
		if !ok || !gt.Equal(want) || gt.Location() != want.Location() {
			t.Fatalf("%s: DBOS gave %T %v, the text path gives %v", tc.text, got, got, want)
		}
	}
}

func TestDbosTimeTimetzEqualTextPath428(t *testing.T) {
	want, _ := mustParse("15:04:05", oid.T_time, []byte("01:02:03.5"))
	got := fixedRow(t, "time", NzTypeTime, le64(3723500000))
	if gt, ok := got.(time.Time); !ok || !gt.Equal(want) {
		t.Fatalf("TIME: DBOS gave %T %v, the text path gives %v", got, got, want)
	}
	wantTz, _ := mustParse("15:04:05-07", oid.T_timetz, []byte("01:02:03+02"))
	b := binary.LittleEndian.AppendUint64(nil, 3723000000)
	b = binary.LittleEndian.AppendUint32(b, uint32(0xFFFFE3E0)) // +02, seconds west
	gotTz := fixedField374(t, "timetz", NzTypeTimeTz, b)
	gt, ok := gotTz.(time.Time)
	if !ok || !gt.Equal(wantTz) {
		t.Fatalf("TIMETZ: DBOS gave %T %v, the text path gives %v", gotTz, gotTz, wantTz)
	}
	if _, off := gt.Zone(); off != 7200 {
		t.Fatalf("TIMETZ offset %d, want 7200", off)
	}
}

func TestDbosNvarcharIsString428(t *testing.T) {
	got := varRow(t, "nvarchar", NzTypeNVarChar, 20, []byte("n€"))
	if s, ok := got.(string); !ok || s != "n€" {
		t.Fatalf("NVARCHAR: got %T %v, want string \"n€\"", got, got)
	}
}

func TestDbosFloat4IsFloat64_428(t *testing.T) {
	got := fixedField374(t, "float4", NzTypeFloat, binary.LittleEndian.AppendUint32(nil, math.Float32bits(1.5)))
	if f, ok := got.(float64); !ok || f != 1.5 {
		t.Fatalf("FLOAT4: got %T %v, want float64 1.5", got, got)
	}
}

func TestTextByteintIsInt64_428(t *testing.T) {
	got, err := textDecode(nil, []byte("-3"), oid.T_int1)
	if i, ok := got.(int64); err != nil || !ok || i != -3 {
		t.Fatalf("BYTEINT text: got %T %v %v, want int64 -3", got, got, err)
	}
}

func TestTextNumericIsString428(t *testing.T) {
	got, err := textDecode(nil, []byte("4.25"), oid.T_numeric)
	if s, ok := got.(string); err != nil || !ok || s != "4.25" {
		t.Fatalf("NUMERIC text: got %T %v %v, want string", got, got, err)
	}
}

func TestScanTypeMatchesValue428(t *testing.T) {
	for o, want := range map[oid.Oid]reflect.Type{
		oid.T_int4: reflect.TypeOf(int64(0)), oid.T_int2: reflect.TypeOf(int64(0)), oid.T_int1: reflect.TypeOf(int64(0)),
		oid.T_float4: reflect.TypeOf(float64(0)), oid.T_float8: reflect.TypeOf(float64(0)),
		oid.T_nvarchar: reflect.TypeOf(""), oid.T_bpchar: reflect.TypeOf(""), oid.T_nchar: reflect.TypeOf(""),
		oid.T_numeric: reflect.TypeOf(""), oid.T_varbinary: reflect.TypeOf([]byte(nil)),
		oid.T_date: reflect.TypeOf(time.Time{}), oid.T_timetz: reflect.TypeOf(time.Time{}),
	} {
		if got := (fieldDesc{OID: o}).Type(); got != want {
			t.Errorf("ScanType of %s: %v, want %v", oid.TypeName[o], got, want)
		}
	}
}

// NPS drops zero seconds in TIMESTAMP text; the text path must still parse.
func TestParseTimestampWithoutSeconds428(t *testing.T) {
	for text, want := range map[string]time.Time{
		"2024-03-10 02:30":         time.Date(2024, 3, 10, 2, 30, 0, 0, time.UTC),
		"0044-03-15 12:30 BC":      time.Date(-43, 3, 15, 12, 30, 0, 0, time.UTC),
		"2024-03-10 02:30:07":      time.Date(2024, 3, 10, 2, 30, 7, 0, time.UTC),
		"2024-03-10 02:30:07.5 BC": time.Date(-2023, 3, 10, 2, 30, 7, 500000000, time.UTC),
	} {
		got, err := ParseTimestamp(nil, text)
		if err != nil || !got.Equal(want) {
			t.Errorf("%q: got %v %v, want %v", text, got, err, want)
		}
	}
}
