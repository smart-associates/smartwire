package smartwire

// Live test for #182 and #188 on every appliance in SMARTWIRE_TEST_HOSTS
// (see tx_live_152_test.go). A context timeout must stop a running NZPLSQL
// loop through the cancel request, and the same connection must answer the
// next query. The loop runs about 4 s by itself, below the 10 s drain, so a
// failed cancel never makes the driver close a socket mid-query. The test
// creates only SWG_182_SPIN and drops it at the end.

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"
)

const live182Proc = `CREATE OR REPLACE PROCEDURE SWG_182_SPIN(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS BEGIN_PROC
DECLARE n ALIAS FOR $1; i INTEGER; s INTEGER;
BEGIN
  i := 0; s := 0;
  WHILE i < n LOOP i := i + 1; s := s + (i % 7); END LOOP;
  RETURN s;
END;
END_PROC`

func TestLive182Cancel(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			db := live152Open(t, host)
			defer db.Close()
			ctx := context.Background()
			conn, err := db.Conn(ctx)
			if err != nil {
				t.Fatal(err)
			}
			defer conn.Close()
			if _, err := conn.ExecContext(ctx, live182Proc); err != nil {
				t.Fatalf("create: %v", err)
			}
			defer func() {
				if _, err := conn.ExecContext(ctx, "DROP PROCEDURE SWG_182_SPIN(INTEGER)"); err != nil {
					t.Errorf("drop: %v", err)
				}
			}()
			t.Run("autocommit", func(t *testing.T) {
				live182CancelSpin(t, func(c context.Context) error {
					var v int
					return conn.QueryRowContext(c, "CALL SWG_182_SPIN(100000)").Scan(&v)
				})
				var one int
				if err := conn.QueryRowContext(ctx, "SELECT 1").Scan(&one); err != nil || one != 1 {
					t.Fatalf("SELECT 1 on the same connection: %d %v", one, err)
				}
			})
			t.Run("inside a transaction", func(t *testing.T) {
				tx, err := conn.BeginTx(ctx, nil)
				if err != nil {
					t.Fatal(err)
				}
				live182CancelSpin(t, func(c context.Context) error {
					var v int
					return tx.QueryRowContext(c, "CALL SWG_182_SPIN(100000)").Scan(&v)
				})
				var x int
				liveWantCode(t, "SELECT after the cancel", tx.QueryRowContext(ctx, "SELECT 5").Scan(&x), "25P02")
				if err := tx.Rollback(); err != nil {
					t.Fatalf("ROLLBACK after the cancel: %v", err)
				}
				var one int
				if err := conn.QueryRowContext(ctx, "SELECT 1").Scan(&one); err != nil || one != 1 {
					t.Fatalf("SELECT 1 after the ROLLBACK: %d %v", one, err)
				}
			})
		})
	}
}

// live182CancelSpin runs call with a 1.5 s timeout and checks that the
// server stopped the statement. NPS answers a cancel with "Query was
// cancelled." or, when the cancel lands while an NZPLSQL statement runs
// inside the procedure, with "Current transaction block is aborted". Both
// are a successful cancel (a timing race on the server).
func live182CancelSpin(t *testing.T, call func(context.Context) error) {
	t.Helper()
	cctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
	defer cancel()
	t0 := time.Now()
	err := call(cctx)
	took := time.Since(t0)
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("CALL with a 1.5 s timeout: err=%v", err)
	}
	if msg := err.Error(); !strings.Contains(msg, "Query was cancelled") &&
		!strings.Contains(msg, "Current transaction block is aborted") {
		t.Fatalf("the CALL did not end with a cancel error from the server: %v", err)
	}
	if took > 3*time.Second {
		t.Fatalf("the cancel took %v; the server did not stop the statement", took)
	}
	t.Logf("cancelled after %v: %v", took, err)
}
