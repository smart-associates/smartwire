package smartwire

// Live test for #530 on every appliance in SMARTWIRE_TEST_HOSTS. The test
// creates only SW530_M and drops it.

import "testing"

func TestLive530ExecRowTotal(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			db := live152Open(t, host)
			defer db.Close()
			if _, err := db.Exec("CREATE TABLE SW530_M (a INT, b INT) DISTRIBUTE ON (b)"); err != nil {
				t.Fatalf("create: %v", err)
			}
			defer func() {
				if _, err := db.Exec("DROP TABLE SW530_M"); err != nil {
					t.Errorf("drop: %v", err)
				}
			}()
			for _, tc := range []struct {
				sql  string
				args []interface{}
				want int64
			}{
				{"insert into SW530_M values (1,1); insert into SW530_M values (2,2); insert into SW530_M values (3,3)", nil, 3},
				{"insert into SW530_M values (?,?); insert into SW530_M values (1,1)", []interface{}{2, 2}, 2},
				{"update SW530_M set a=a+1 where b<3; delete from SW530_M where b=1", nil, 6},
				{"delete from SW530_M where a>0; select 1", nil, 3},
			} {
				r, err := db.Exec(tc.sql, tc.args...)
				if err != nil {
					t.Fatalf("%s: %v", tc.sql, err)
				}
				if n, err := r.RowsAffected(); err != nil || n != tc.want {
					t.Errorf("%s: RowsAffected %d %v, want %d", tc.sql, n, err, tc.want)
				}
			}
		})
	}
}
