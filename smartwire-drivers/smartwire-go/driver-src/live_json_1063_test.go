package smartwire

// Live test for #1063 on every appliance in SMARTWIRE_TEST_HOSTS (see
// tx_live_152_test.go). NPS 11 and later only: NPS 7.2 has no JSON types.
// A JSON, JSONB and JSONPATH value with characters that all exist in
// LATIN9, and one with a character that does not, read back unchanged
// through the table path and through the text-row path. json_encoding=utf8
// refuses the LATIN9 form with SQLSTATE 22021, and the same connection
// then still works. The test creates only I1063_J, I1063_B and I1063_P
// and drops them. It runs
// only small statements.

import (
	"errors"
	"testing"
)

func TestLive1063JSONDecode(t *testing.T) {
	const fits, wide = `{"a": "é€"}`, `{"a": "é€ż"}`
	const pathFits, pathWide = `$."é€"`, `$."é€ż"`
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			base := live152DSN(host)
			db := live152OpenDSN(t, base)
			defer db.Close()
			db.SetMaxOpenConns(1)
			if major := live1034Major(t, db); major < 11 {
				t.Skipf("NPS %d has no JSON types", major)
			}
			strict := live152OpenDSN(t, base+" json_encoding=utf8")
			defer strict.Close()
			strict.SetMaxOpenConns(1)
			// One table for each type: NPS limits the record size.
			for _, tc := range []struct{ table, typ, fits, wide string }{
				{"I1063_J", "JSON", fits, wide},
				{"I1063_B", "JSONB", fits, wide},
				{"I1063_P", "JSONPATH", pathFits, pathWide},
			} {
				t.Run(tc.typ, func(t *testing.T) {
					if _, err := db.Exec("CREATE TABLE " + tc.table + " (ID INTEGER, V " + tc.typ + ") DISTRIBUTE ON (ID)"); err != nil {
						t.Fatalf("create: %v", err)
					}
					defer func() {
						if _, err := db.Exec("DROP TABLE " + tc.table); err != nil {
							t.Errorf("drop: %v", err)
						}
					}()
					for id, want := range []string{tc.fits, tc.wide} {
						if _, err := db.Exec("INSERT INTO "+tc.table+" VALUES (?, '"+want+"')", id); err != nil {
							t.Fatalf("insert %d: %v", id, err)
						}
						// The table path.
						var v string
						if err := db.QueryRow("SELECT V FROM "+tc.table+" WHERE ID = ?", id).Scan(&v); err != nil || v != want {
							t.Errorf("row %d, table path: %q, %v, want %q", id, v, err, want)
						}
						// The text-row path: a computed value, no table.
						var c string
						if err := db.QueryRow("SELECT '" + want + "'::" + tc.typ).Scan(&c); err != nil || c != want {
							t.Errorf("row %d, text path: %q, %v, want %q", id, c, err, want)
						}
						t.Logf("row %d: table path %s, text path %s", id, v, c)
						// json_encoding=utf8 is strict.
						err := strict.QueryRow("SELECT V FROM "+tc.table+" WHERE ID = ?", id).Scan(&v)
						var pe *Error
						if id == 0 {
							if err == nil || !errors.As(err, &pe) || pe.Code != sqlStateBadChar {
								t.Errorf("json_encoding=utf8, LATIN9 bytes: %q, %v, want SQLSTATE 22021", v, err)
							}
							var one int
							if err := strict.QueryRow("SELECT 1").Scan(&one); err != nil || one != 1 {
								t.Errorf("the connection after the 22021: %d, %v", one, err)
							}
						} else if err != nil || v != want {
							t.Errorf("json_encoding=utf8, UTF-8 bytes: %q, %v", v, err)
						}
					}
				})
			}
		})
	}
}
