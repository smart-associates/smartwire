package smartwire

// Live test for #312 on every appliance in SMARTWIRE_TEST_HOSTS: the column
// length, precision and scale are right on NPS 11.2 (header 16) and NPS 7.2
// (header 12). It creates no object.

import "testing"

func TestLive312ColumnTypeSizes(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			db := live152Open(t, host)
			defer db.Close()
			rows, err := db.Query("SELECT CAST('x' AS VARCHAR(20)) AS v, CAST('x' AS CHAR(7)) AS c, CAST(1 AS NUMERIC(12,3)) AS n, CAST('x' AS NVARCHAR(11)) AS nv")
			if err != nil {
				t.Fatal(err)
			}
			defer rows.Close()
			cts, err := rows.ColumnTypes()
			if err != nil {
				t.Fatal(err)
			}
			for i, want := range []int64{20, 7, 0, 11} {
				if i == 2 {
					p, s, ok := cts[i].DecimalSize()
					if !ok || p != 12 || s != 3 {
						t.Errorf("numeric: precision %d scale %d ok=%v, want 12, 3", p, s, ok)
					}
					continue
				}
				if l, ok := cts[i].Length(); !ok || l != want {
					t.Errorf("column %d: length %d ok=%v, want %d", i, l, ok, want)
				}
			}
		})
	}
}
