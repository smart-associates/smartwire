package smartwire

// SPARSE CSV LINE MAP (review of jdbc #1117): the map from a record to its
// CSV line keeps one entry for each change of the record-to-line step, not
// one per record, and still names the right line of a bad row.

import (
	"context"
	"errors"
	"testing"
)

func TestCSVLineMapIsSparse_FU(t *testing.T) {
	var m csvLineMap
	for l := int64(2); l <= 100001; l++ { // a header, then 100000 records
		m.add(l)
	}
	if len(m.from) != 1 || m.lineOf(1) != 2 || m.lineOf(50000) != 50001 || m.lineOf(100000) != 100001 || m.lineOf(100001) != 0 || m.lineOf(0) != 0 {
		t.Fatalf("100000 plain records: %d entries, lines %d %d %d", len(m.from), m.lineOf(1), m.lineOf(50000), m.lineOf(100000))
	}
	var s csvLineMap
	lines := []int64{2, 3, 5, 6, 9, 10, 11} // a skipped line, then a record of 3 lines
	for _, l := range lines {
		s.add(l)
	}
	if len(s.from) != 3 {
		t.Fatalf("a skipped line and a line break: %d entries, want 3", len(s.from))
	}
	for i, l := range lines {
		if got := s.lineOf(int64(i + 1)); got != l {
			t.Errorf("record %d: line %d, want %d", i+1, got, l)
		}
	}
	var nilMap *csvLineMap
	if nilMap.lineOf(1) != 0 {
		t.Fatal("a nil map (LoadRows) must give line 0")
	}
}

func TestLoadCSVBadRowLineAfterGapAndLineBreak_FU(t *testing.T) {
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_LINES", "TABLE", fakeDef{"I", "INTEGER"}, fakeDef{"T", "NVARCHAR(20)"})
	c := loadConn(t, f, nil)
	// Line 1 header; line 2 record 1; line 3 empty; lines 4-5 record 2
	// (a quoted line break); line 6 record 3, bad.
	path := writeCSV(t, "I,T\n1,a\n\n2,\"b\nc\"\nx,d\n")
	_, err := LoadCSV(context.Background(), c, "ICX_LINES", path, nil)
	var bre *BadRowsError
	if !errors.As(err, &bre) || len(bre.BadRows) != 1 {
		t.Fatalf("err %v, want one bad row", err)
	}
	if b := bre.BadRows[0]; b.Row != 3 || b.Line != 6 {
		t.Fatalf("bad row %+v, want row 3 on line 6", b)
	}
}
