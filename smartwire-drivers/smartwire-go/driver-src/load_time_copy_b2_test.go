package smartwire

// The review of PR #1113: the driver's own DATE, TIME and TIMESTAMP values
// must load back. The driver gives DATE and TIMESTAMP in
// time.FixedZone("", 0) (dbosTime428 and ParseTimestamp) and a TIME on
// 0000-01-01 (GH #428). Before the fix the load refused every one of them,
// so a SELECT then LoadRows copy failed on each temporal column.

import (
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/oid"
)

func TestLoadCopiesTheDriversOwnTimeValues_B2(t *testing.T) {
	// The text row path.
	tsText, err := ParseTimestamp(nil, "2024-01-02 03:04:05.000006")
	if err != nil {
		t.Fatal(err)
	}
	dText, err := ParseTimestamp(nil, "2024-01-02")
	if err != nil {
		t.Fatal(err)
	}
	tmAny, err := textDecode(nil, []byte("03:04:05.5"), oid.T_time)
	if err != nil {
		t.Fatal(err)
	}
	tmText := tmAny.(time.Time)
	// The DBOS row path.
	tsDBOS := dbosTime428(1999, 12, 31, 23, 59, 59, 0)
	dDBOS := dbosTime428(1, 1, 1, 0, 0, 0, 0)
	tmDBOS := time.Date(0, time.January, 1, 0, 0, 1, 250000000, time.UTC)
	for _, v := range []time.Time{tsText, dText, tsDBOS, dDBOS} {
		if v.Location() == time.UTC {
			t.Fatalf("%v: the test needs the driver's FixedZone, not time.UTC", v)
		}
	}

	f := newLoadFake()
	f.addTable("ADMIN", "ICX_TCOPY", "TABLE", fakeDef{"ID", "INTEGER"}, fakeDef{"D", "DATE"},
		fakeDef{"TM", "TIME"}, fakeDef{"TS", "TIMESTAMP"})
	c := loadConn(t, f, nil)
	res, err := LoadRows(bctx, c, "ICX_TCOPY", [][]any{
		{1, dText, tmText, tsText},
		{2, dDBOS, tmDBOS, tsDBOS},
	}, nil)
	if err != nil {
		t.Fatalf("copy of the driver's values: %v", err)
	}
	if res.Inserted != 2 {
		t.Fatalf("%+v", res)
	}
	got := f.data[fakeKey{"ADMIN", "ICX_TCOPY"}]
	want := [][]any{
		{"1", "2024-01-02", "03:04:05.500000", "2024-01-02 03:04:05.000006"},
		{"2", "0001-01-01", "00:00:01.250000", "1999-12-31 23:59:59"},
	}
	if len(got) != 2 {
		t.Fatalf("data %#v", got)
	}
	for i := range want {
		for j := range want[i] {
			if got[i][j] != want[i][j] {
				t.Errorf("row %d column %d: %#v, want %#v", i+1, j, got[i][j], want[i][j])
			}
		}
	}

	// A new table: the TIME shape gives a TIME column, a DATE at midnight
	// and a TIMESTAMP give TIMESTAMP columns (Go has one time type).
	if _, err := LoadRows(bctx, c, "ICX_TNEW", [][]any{{tmDBOS, tsDBOS}},
		&LoadOptions{Columns: []LoadColumn{{Name: "TM"}, {Name: "TS"}}}); err != nil {
		t.Fatal(err)
	}
	if len(f.created) != 1 || !containsAll(f.created[0], `"TM" TIME,`, `"TS" TIMESTAMP)`) {
		t.Fatalf("created %q", f.created)
	}

	// The refusals: nothing more is sent.
	inserts := len(f.inserts)
	for name, v := range map[string][]any{
		"time of day into DATE":    {3, time.Date(2024, 1, 2, 3, 4, 5, 0, time.UTC), nil, nil},
		"offset 3600 into DATE":    {3, time.Date(2024, 1, 2, 0, 0, 0, 0, time.FixedZone("", 3600)), nil, nil},
		"TIMETZ shape with a zone": {3, nil, time.Date(0, 1, 1, 3, 4, 5, 0, time.FixedZone("", 7200)), nil},
		"TIME with nanoseconds":    {3, nil, time.Date(0, 1, 1, 3, 4, 5, 1, time.UTC), nil},
	} {
		_, err := LoadRows(bctx, c, "ICX_TCOPY", [][]any{v}, nil)
		if !errors.Is(err, ErrLoadValue) {
			t.Errorf("%s: err %v, want ErrLoadValue", name, err)
		}
	}
	if len(f.inserts) != inserts {
		t.Fatalf("a refused value was sent: %q", f.inserts[inserts:])
	}
}

func containsAll(s string, parts ...string) bool {
	for _, p := range parts {
		if !strings.Contains(s, p) {
			return false
		}
	}
	return true
}
