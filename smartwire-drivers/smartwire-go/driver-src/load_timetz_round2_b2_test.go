package smartwire

// Review 2 of PR #1113.
//
// S1: the driver gives a TIMETZ value as a time.Time on 0000-01-01 in
// time.FixedZone("", -zone). At offset +00 it has the shape of a TIME, and
// the load wrote it with no zone, so a TIMETZ column got the zone of the
// session. Into a TIMETZ column the load now writes the offset.
//
// NOTE 1: the zone check looked at the offset at the instant, so a value
// in Europe/London loaded in January and failed in July. The load now
// accepts only time.UTC and a fixed zone with offset 0, in every season.

import (
	"errors"
	"testing"
	"time"
	_ "time/tzdata" // Europe/London on every platform

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/oid"
)

func TestLoadTimeTZKeepsItsOffset_B2R2(t *testing.T) {
	plus00, err := textDecode(nil, []byte("03:04:05+00"), oid.T_timetz)
	if err != nil {
		t.Fatal(err)
	}
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_TTZ", "TABLE", fakeDef{"ID", "INTEGER"}, fakeDef{"TZ", "TIME WITH TIME ZONE"}, fakeDef{"TM", "TIME"})
	c := loadConn(t, f, nil)
	res, err := LoadRows(bctx, c, "ICX_TTZ", [][]any{
		{1, plus00, nil},
		// The DBOS row path (conn.go): FixedZone("", -zone).
		{2, time.Date(0, 1, 1, 3, 4, 5, 0, time.FixedZone("", 0)), nil},
		{3, time.Date(0, 1, 1, 3, 4, 5, 500000000, time.FixedZone("", 7200)), nil},
		{4, time.Date(0, 1, 1, 23, 0, 0, 0, time.FixedZone("", -(5*3600+30*60))), nil},
		{5, time.Date(0, 1, 1, 3, 4, 5, 0, time.UTC), time.Date(0, 1, 1, 3, 4, 5, 0, time.FixedZone("", 0))},
		// A TimeOfDay has no zone: it loads as it is.
		{6, TimeOfDay{3, 4, 5, 0}, TimeOfDay{3, 4, 5, 0}},
	}, nil)
	if err != nil {
		t.Fatalf("LoadRows: %v", err)
	}
	if res.Inserted != 6 {
		t.Fatalf("%+v", res)
	}
	want := [][]any{
		{"1", "03:04:05+00", nil},
		{"2", "03:04:05+00", nil},
		{"3", "03:04:05.500000+02", nil},
		{"4", "23:00:00-05:30", nil},
		{"5", "03:04:05+00", "03:04:05"},
		{"6", "03:04:05", "03:04:05"},
	}
	got := f.data[fakeKey{"ADMIN", "ICX_TTZ"}]
	if len(got) != len(want) {
		t.Fatalf("data %#v", got)
	}
	for i := range want {
		for j := range want[i] {
			if got[i][j] != want[i][j] {
				t.Errorf("row %d column %d: %#v, want %#v", i+1, j, got[i][j], want[i][j])
			}
		}
	}

	// A zone that is not 0 cannot go into a TIME column, and an offset
	// with seconds has no NPS text form: refused, nothing sent.
	inserts := len(f.inserts)
	for name, row := range map[string][]any{
		"offset +02 into TIME":    {7, nil, time.Date(0, 1, 1, 3, 4, 5, 0, time.FixedZone("", 7200))},
		"offset with seconds":     {7, time.Date(0, 1, 1, 3, 4, 5, 0, time.FixedZone("", 7201)), nil},
		"named zone into TIMETZ":  {7, time.Date(0, 1, 1, 3, 4, 5, 0, mustZone(t, "Europe/London")), nil},
		"time.Local into TIMETZ":  {7, time.Date(0, 1, 1, 3, 4, 5, 0, time.Local), nil},
		"offset -05:30 into TIME": {7, nil, time.Date(0, 1, 1, 3, 4, 5, 0, time.FixedZone("", -19800))},
	} {
		if _, err := LoadRows(bctx, c, "ICX_TTZ", [][]any{row}, nil); !errors.Is(err, ErrLoadValue) {
			t.Errorf("%s: err %v, want ErrLoadValue", name, err)
		}
	}
	if len(f.inserts) != inserts {
		t.Fatalf("a refused value was sent: %q", f.inserts[inserts:])
	}

	// A new table: the kinds cannot tell TIME from TIMETZ, so the column
	// is TIME. A value at offset 0 loads there; a zone that is not 0 is
	// refused, because TIME would lose it.
	if _, err := LoadRows(bctx, c, "ICX_TTZ_NEW", [][]any{{plus00}},
		&LoadOptions{Columns: []LoadColumn{{Name: "TZ"}}}); err != nil {
		t.Fatal(err)
	}
	if len(f.created) != 1 || !containsAll(f.created[0], `"TZ" TIME)`) {
		t.Fatalf("created %q", f.created)
	}
	if _, err := LoadRows(bctx, c, "ICX_TTZ_NEW2", [][]any{{time.Date(0, 1, 1, 3, 4, 5, 0, time.FixedZone("", 3600))}},
		&LoadOptions{Columns: []LoadColumn{{Name: "TZ"}}}); !errors.Is(err, ErrLoadValue) {
		t.Fatalf("offset +01 into a new TIME column: %v, want ErrLoadValue", err)
	}
	// With the type given, a new TIMETZ column keeps the zone.
	if _, err := LoadRows(bctx, c, "ICX_TTZ_NEW3", [][]any{{time.Date(0, 1, 1, 3, 4, 5, 0, time.FixedZone("", 3600))}},
		&LoadOptions{Columns: []LoadColumn{{Name: "TZ", Type: "TIMETZ"}}}); err != nil {
		t.Fatal(err)
	}
	if got := f.data[fakeKey{"ADMIN", "ICX_TTZ_NEW3"}]; len(got) != 1 || got[0][0] != "03:04:05+01" {
		t.Fatalf("new TIMETZ column: %#v", got)
	}
}

func mustZone(t *testing.T, name string) *time.Location {
	t.Helper()
	loc, err := time.LoadLocation(name)
	if err != nil {
		t.Fatal(err)
	}
	return loc
}

// NOTE 1: the decision depends on the location, never on the season.
func TestLoadTimeZoneDecisionIsSeasonFree_B2R2(t *testing.T) {
	london := mustZone(t, "Europe/London")
	// time.Local is refused even on a host whose zone is UTC all year: the
	// same code must not load on one host and fail on another.
	saved := time.Local
	time.Local = time.FixedZone("HOST", 0)
	t.Cleanup(func() { time.Local = saved })
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_TZS", "TABLE", fakeDef{"TS", "TIMESTAMP"})
	c := loadConn(t, f, nil)
	for name, v := range map[string]time.Time{
		"Europe/London in January (offset 0)": time.Date(2024, 1, 15, 12, 0, 0, 0, london),
		"Europe/London in July (offset 3600)": time.Date(2024, 7, 15, 12, 0, 0, 0, london),
		"time.Local":                          time.Date(2024, 1, 15, 12, 0, 0, 0, time.Local),
		"a fixed zone with offset 3600":       time.Date(2024, 1, 15, 12, 0, 0, 0, time.FixedZone("X", 3600)),
	} {
		_, err := LoadRows(bctx, c, "ICX_TZS", [][]any{{v}}, nil)
		if !errors.Is(err, ErrLoadValue) {
			t.Errorf("%s: err %v, want ErrLoadValue", name, err)
		}
	}
	if len(f.inserts) != 0 {
		t.Fatalf("a refused value was sent: %q", f.inserts)
	}
	for name, v := range map[string]time.Time{
		"time.UTC":                 time.Date(2024, 7, 15, 12, 0, 0, 0, time.UTC),
		`time.FixedZone("", 0)`:    time.Date(2024, 7, 15, 12, 0, 0, 0, time.FixedZone("", 0)),
		`time.FixedZone("UTC", 0)`: time.Date(2024, 7, 15, 12, 0, 0, 0, time.FixedZone("UTC", 0)),
		"the driver's own value":   dbosTime428(2024, 7, 15, 12, 0, 0, 0),
	} {
		if _, err := LoadRows(bctx, c, "ICX_TZS", [][]any{{v}}, nil); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
}

// The text row path gave a TIMETZ value in time.Local when its offset was
// the offset of the local zone (time.Parse does that). The value then
// depended on the zone of the client host. It now is time.UTC at offset 0,
// or a fixed zone, on every host.
func TestTimeTZTextDecodeNeverGivesLocal_B2R2(t *testing.T) {
	saved := time.Local
	time.Local = time.FixedZone("HOST", 0)
	t.Cleanup(func() { time.Local = saved })
	for _, s := range []string{"03:04:05+00", "03:04:05+02", "03:04:05-05:30"} {
		v, err := textDecode(nil, []byte(s), oid.T_timetz)
		if err != nil {
			t.Fatal(err)
		}
		if loc := v.(time.Time).Location(); loc == time.Local {
			t.Errorf("%s: location time.Local", s)
		}
	}
}
