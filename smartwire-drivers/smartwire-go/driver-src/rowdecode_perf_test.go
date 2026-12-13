package smartwire

// Offline tests and a benchmark for the speed of the row decode path. Every
// field of every row ran a runtime.Caller lookup and a Sprintln for a Debug
// line that nobody read (62% of the CPU of a SELECT * on 1.5M rows).

import (
	"database/sql/driver"
	"encoding/binary"
	"testing"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/oid"
)

// perfRows builds a 'D' row body of text values, one per column type, and the
// rows value that decodes it.
func perfRows() (*rows, []byte) {
	cols := []struct {
		typ oid.Oid
		val string
	}{
		{oid.T_int4, "12345"}, {oid.T_int8, "9876543210"}, {oid.T_numeric, "12345.6789"},
		{oid.T_float8, "3.14159"}, {oid.T_varchar, "hello world varchar"},
		{oid.T_nvarchar, "hello world nvarchar"}, {oid.T_date, "2026-12-13"},
		{oid.T_timestamp, "2026-12-13 10:11:12"}, {oid.T_bool, "t"},
	}
	rs := &rows{cn: &conn{}}
	body := make([]byte, 2) // 9 columns: 2 bitmap bytes, no nulls
	for i, c := range cols {
		rs.colNames = append(rs.colNames, string(rune('a'+i)))
		rs.colTyps = append(rs.colTyps, fieldDesc{OID: c.typ})
		rs.colFmts = append(rs.colFmts, formatText)
		body = binary.BigEndian.AppendUint32(body, uint32(len(c.val)+4))
		body = append(body, c.val...)
	}
	// bitmap bit set means the value is present
	body[0], body[1] = 0xFF, 0x80
	return rs, body
}

func BenchmarkReadTuples(b *testing.B) {
	rs, body := perfRows()
	dest := make([]driver.Value, len(rs.colNames))
	resetLoggerForTest()
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if err := rs.readTuples(readBuf(body), dest); err != nil {
			b.Fatal(err)
		}
	}
}

func TestDisabledLogLevelDoesNoCallerLookup(t *testing.T) {
	rs, body := perfRows()
	dest := make([]driver.Value, len(rs.colNames))
	resetLoggerForTest()
	before := callerLookups.Load()
	for i := 0; i < 10; i++ {
		if err := rs.readTuples(readBuf(body), dest); err != nil {
			t.Fatal(err)
		}
	}
	if n := callerLookups.Load() - before; n != 0 {
		t.Fatalf("logging is off but the row decode ran %d caller lookups", n)
	}
	if dest[0] != int64(12345) && dest[0] != int32(12345) {
		t.Logf("first value %T %v", dest[0], dest[0])
	}
}

func TestEnabledLogLevelStillNamesTheCaller(t *testing.T) {
	dir := t.TempDir() + "/"
	if err := elog.Initialize("DEBUG", dir, ""); err != nil {
		t.Fatal(err)
	}
	defer resetLoggerForTest()
	before := callerLookups.Load()
	rs, body := perfRows()
	dest := make([]driver.Value, len(rs.colNames))
	if err := rs.readTuples(readBuf(body), dest); err != nil {
		t.Fatal(err)
	}
	if callerLookups.Load() == before {
		t.Fatal("DEBUG is on but no caller name was looked up")
	}
}
