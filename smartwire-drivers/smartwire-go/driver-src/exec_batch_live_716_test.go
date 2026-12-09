package smartwire

// Live test for #716 on every appliance in SMARTWIRE_TEST_HOSTS. It creates
// only SW716_GO and drops it. Statement 3 of a four-statement Exec fails
// (value too large). A second session counts the committed rows.

import (
	"context"
	"errors"
	"strings"
	"testing"
)

func TestLive716ExecBatchFailure(t *testing.T) {
	const multi = "insert into SW716_GO values ('a'); insert into SW716_GO values ('b'); insert into SW716_GO values ('toolong'); insert into SW716_GO values ('d')"
	for _, host := range live152Hosts(t) {
		t.Run("host", func(t *testing.T) {
			db := live152Open(t, host)
			defer db.Close()
			db.Exec("DROP TABLE SW716_GO")
			if _, err := db.Exec("CREATE TABLE SW716_GO (a VARCHAR(2)) DISTRIBUTE ON RANDOM"); err != nil {
				t.Fatalf("create: %v", err)
			}
			defer func() {
				if _, err := db.Exec("DROP TABLE SW716_GO"); err != nil {
					t.Errorf("drop: %v", err)
				}
			}()
			count := func() int {
				o := live152Open(t, host)
				defer o.Close()
				var n int
				if err := o.QueryRow("select count(*) from SW716_GO").Scan(&n); err != nil {
					t.Fatalf("other session: %v", err)
				}
				return n
			}
			check := func(name string, err error, wantRows int, wantWords ...string) {
				var be *BatchError
				if !errors.As(err, &be) || be.SetsRun != 2 || be.RowsRun != 2 {
					t.Fatalf("%s: want *BatchError with 2 sets, got %T %v", name, err, err)
				}
				for _, w := range wantWords {
					if !strings.Contains(err.Error(), w) {
						t.Errorf("%s: error %q lacks %q", name, err, w)
					}
				}
				if n := count(); n != wantRows {
					t.Errorf("%s: other session sees %d rows, want %d", name, n, wantRows)
				}
			}
			_, err := db.Exec(multi)
			check("autocommit", err, 2, "statement 3 failed", "2 rows changed", ", committed")
			if _, err := db.Exec("TRUNCATE TABLE SW716_GO"); err != nil {
				t.Fatal(err)
			}
			tx, err := db.BeginTx(context.Background(), nil)
			if err != nil {
				t.Fatal(err)
			}
			_, err = tx.Exec(multi)
			check("transaction", err, 0, "statement 3 failed", "not committed")
			tx.Rollback()
		})
	}
}
