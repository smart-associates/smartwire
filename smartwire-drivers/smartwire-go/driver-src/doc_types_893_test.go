package smartwire

// Offline check for #893: the "Supported Data Types" table of doc.go names
// the Go type that a column scans into. This test reads the real type of one
// value of each fixed-size column type, and the type that
// ColumnTypeScanType reports. No appliance, no network.

import (
	"encoding/binary"
	"math"
	"reflect"
	"testing"
	"time"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/oid"
)

func TestDocSupportedTypes893(t *testing.T) {
	le := binary.LittleEndian
	f32 := le.AppendUint32(nil, math.Float32bits(1.5))
	f64 := le.AppendUint64(nil, math.Float64bits(1.5))
	date := le.AppendUint32(nil, uint32(int32(days374(2026, 12, 8))))
	for _, tc := range []struct {
		name string
		typ  int
		data []byte
		want reflect.Type
	}{
		{"byteint", NzTypeInt1, []byte{7}, reflect.TypeOf(int64(0))},
		{"smallint", NzTypeInt2, le.AppendUint16(nil, 7), reflect.TypeOf(int64(0))},
		{"integer", NzTypeInt, le.AppendUint32(nil, 7), reflect.TypeOf(int64(0))},
		{"bigint", NzTypeInt8, le.AppendUint64(nil, 7), reflect.TypeOf(int64(0))},
		{"real", NzTypeFloat, f32, reflect.TypeOf(float64(0))},
		{"double precision", NzTypeDouble, f64, reflect.TypeOf(float64(0))},
		{"date", NzTypeDate, date, reflect.TypeOf(time.Time{})},
		{"time", NzTypeTime, le.AppendUint64(nil, 3600*1000000), reflect.TypeOf(time.Time{})},
		{"timestamp", NzTypeTimestamp, le.AppendUint64(nil, 1), reflect.TypeOf(time.Time{})},
		{"boolean", NzTypeBool, []byte{1}, reflect.TypeOf(false)},
	} {
		got := reflect.TypeOf(fixedField374(t, tc.name, tc.typ, tc.data))
		if got != tc.want {
			t.Errorf("%s: row value is %v, doc.go must say %v", tc.name, got, tc.want)
		}
	}

	// ColumnTypeScanType agrees with the row values above.
	for _, tc := range []struct {
		o    oid.Oid
		want reflect.Type
	}{
		{oid.T_int1, reflect.TypeOf(int64(0))},
		{oid.T_int2, reflect.TypeOf(int64(0))},
		{oid.T_int4, reflect.TypeOf(int64(0))},
		{oid.T_int8, reflect.TypeOf(int64(0))},
		{oid.T_float4, reflect.TypeOf(float64(0))},
		{oid.T_float8, reflect.TypeOf(float64(0))},
		{oid.T_varchar, reflect.TypeOf("")},
		{oid.T_nchar, reflect.TypeOf("")},
		{oid.T_numeric, reflect.TypeOf("")},
		{oid.T_bool, reflect.TypeOf(false)},
		{oid.T_date, reflect.TypeOf(time.Time{})},
		{oid.T_time, reflect.TypeOf(time.Time{})},
		{oid.T_timetz, reflect.TypeOf(time.Time{})},
		{oid.T_timestamp, reflect.TypeOf(time.Time{})},
		{oid.T_varbinary, reflect.TypeOf([]byte(nil))},
	} {
		if got := (fieldDesc{OID: tc.o}).Type(); got != tc.want {
			t.Errorf("ScanType of %s is %v, want %v", oid.TypeName[tc.o], got, tc.want)
		}
	}
}
