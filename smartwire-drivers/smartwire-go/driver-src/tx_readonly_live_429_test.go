package smartwire

// Live test for #429 on every appliance in SMARTWIRE_TEST_HOSTS (see
// tx_live_152_test.go). A write in a BeginTx(ReadOnly) transaction must
// fail, and nothing must commit. The test creates only SW429_RO and drops it.

import (
	"context"
	"database/sql"
	"testing"
)

func TestLive429ReadOnlyTx(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			db := live152Open(t, host)
			defer db.Close()
			ctx := context.Background()
			if _, err := db.Exec("CREATE TABLE SW429_RO (a INT)"); err != nil {
				t.Fatalf("create: %v", err)
			}
			defer func() {
				if _, err := db.Exec("DROP TABLE SW429_RO"); err != nil {
					t.Errorf("drop: %v", err)
				}
			}()
			tx, err := db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
			if err != nil {
				t.Fatalf("begin read-only: %v", err)
			}
			var one int
			if err := tx.QueryRow("SELECT 1").Scan(&one); err != nil || one != 1 {
				t.Fatalf("read in a read-only transaction: %v %d", err, one)
			}
			if _, err := tx.Exec("INSERT INTO SW429_RO VALUES (1)"); err == nil {
				t.Error("INSERT in a read-only transaction succeeded")
			} else {
				t.Logf("INSERT refused as expected: %v", err)
			}
			_ = tx.Rollback()
			// A read-write transaction on the same pooled connection writes.
			tx, err = db.BeginTx(ctx, nil)
			if err != nil {
				t.Fatal(err)
			}
			if _, err := tx.Exec("INSERT INTO SW429_RO VALUES (2)"); err != nil {
				t.Fatalf("insert in a read-write transaction: %v", err)
			}
			if err := tx.Commit(); err != nil {
				t.Fatal(err)
			}
			var n int
			if err := db.QueryRow("SELECT COUNT(*) FROM SW429_RO WHERE a = 1").Scan(&n); err != nil || n != 0 {
				t.Fatalf("rows from the read-only transaction: %d %v", n, err)
			}
			if err := db.QueryRow("SELECT COUNT(*) FROM SW429_RO WHERE a = 2").Scan(&n); err != nil || n != 1 {
				t.Fatalf("rows from the read-write transaction: %d %v", n, err)
			}
		})
	}
}
