package smartwire

// Live test for #428 on every appliance in SMARTWIRE_TEST_HOSTS (see
// tx_live_152_test.go). For each column, the table value (DBOS path) and the
// same value as an expression (text path) must have the same Go type, equal
// values, and the type that ColumnTypeScanType names. DATE and TIMESTAMP
// must scan into time.Time and sql.NullTime, BC dates included. The test
// creates only SW428_T and drops it.

import (
	"database/sql"
	"reflect"
	"testing"
	"time"
)

const live428Cols = "i1, i2, i4, f4, f8, nv, nu, d, dbc, tm, ttz, ts, tsbc"

func TestLive428TimeTypes(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			db := live152Open(t, host)
			defer db.Close()
			if _, err := db.Exec(`CREATE TABLE SW428_T (i1 BYTEINT, i2 INT2, i4 INT4, f4 FLOAT4, f8 FLOAT8,
				nv NVARCHAR(5), nu NUMERIC(8,2), d DATE, dbc DATE, tm TIME, ttz TIMETZ, ts TIMESTAMP, tsbc TIMESTAMP)`); err != nil {
				t.Fatalf("create: %v", err)
			}
			defer func() {
				if _, err := db.Exec("DROP TABLE SW428_T"); err != nil {
					t.Errorf("drop: %v", err)
				}
			}()
			if _, err := db.Exec(`INSERT INTO SW428_T VALUES (3, 1, 7, 1.5, 2.25, 'n€', 4.25, '2024-01-02',
				'0044-03-15 BC', '01:02:03.5', '01:02:03+02', '2024-03-10 02:30:00.000001', '0044-03-15 12:30:00 BC')`); err != nil {
				t.Fatalf("insert: %v", err)
			}
			table := live428Row(t, db, "SELECT "+live428Cols+" FROM SW428_T")
			expr := live428Row(t, db, `SELECT 3::BYTEINT, 1::INT2, 7::INT4, 1.5::FLOAT4, 2.25::FLOAT8, 'n€'::NVARCHAR(5),
				4.25::NUMERIC(8,2), '2024-01-02'::DATE, '0044-03-15 BC'::DATE, '01:02:03.5'::TIME, '01:02:03+02'::TIMETZ,
				'2024-03-10 02:30:00.000001'::TIMESTAMP, '0044-03-15 12:30:00 BC'::TIMESTAMP`)
			for i := range table {
				tv, ev := table[i], expr[i]
				if reflect.TypeOf(tv.v) != reflect.TypeOf(ev.v) {
					t.Errorf("col %d %s: table %T %v, expression %T %v", i, tv.db, tv.v, tv.v, ev.v, ev.v)
					continue
				}
				if tt, ok := tv.v.(time.Time); ok {
					if !tt.Equal(ev.v.(time.Time)) {
						t.Errorf("col %d %s: table %v, expression %v", i, tv.db, tv.v, ev.v)
					}
				} else if !reflect.DeepEqual(tv.v, ev.v) {
					t.Errorf("col %d %s: table %#v, expression %#v", i, tv.db, tv.v, ev.v)
				}
				for _, c := range []live428Val{tv, ev} {
					if c.scan != reflect.TypeOf(c.v) && c.scan.Kind() != reflect.Interface {
						t.Errorf("col %d %s: ScanType %v, value %T", i, c.db, c.scan, c.v)
					}
				}
			}
			var ts time.Time
			var nt sql.NullTime
			if err := db.QueryRow("SELECT ts FROM SW428_T").Scan(&ts); err != nil || ts.Nanosecond() != 1000 {
				t.Errorf("scan ts into time.Time: %v %v", err, ts)
			}
			if err := db.QueryRow("SELECT dbc FROM SW428_T WHERE i1 = ?", 3).Scan(&nt); err != nil || !nt.Valid || nt.Time.Year() != -43 {
				t.Errorf("scan BC date into sql.NullTime: %v %v", err, nt)
			}
			for _, c := range table {
				t.Logf("%-9s %T %v", c.db, c.v, c.v)
			}
		})
	}
}

type live428Val struct {
	db   string
	scan reflect.Type
	v    interface{}
}

func live428Row(t *testing.T, db *sql.DB, q string) []live428Val {
	t.Helper()
	rows, err := db.Query(q)
	if err != nil {
		t.Fatalf("%s: %v", q, err)
	}
	defer rows.Close()
	cts, _ := rows.ColumnTypes()
	vals := make([]interface{}, len(cts))
	ptrs := make([]interface{}, len(cts))
	for i := range vals {
		ptrs[i] = &vals[i]
	}
	if !rows.Next() {
		t.Fatalf("%s: no row %v", q, rows.Err())
	}
	if err := rows.Scan(ptrs...); err != nil {
		t.Fatal(err)
	}
	for rows.Next() {
	}
	out := make([]live428Val, len(cts))
	for i, ct := range cts {
		out[i] = live428Val{ct.DatabaseTypeName(), ct.ScanType(), vals[i]}
	}
	return out
}
