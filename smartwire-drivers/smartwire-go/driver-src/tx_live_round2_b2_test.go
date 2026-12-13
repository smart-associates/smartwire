package smartwire

// Live test of the findings of review 2 of PR #1113 on every appliance in
// SMARTWIRE_TEST_HOSTS (see tx_live_152_test.go for the variables).
//
//   - B1: a ctx that ends inside fn of Transaction gives a clean rollback,
//     and the same *sql.Conn runs the next query. The timeout ends at an
//     idle point of fn (after its short INSERT), so no running statement
//     is cancelled: NPS 7.2 restarts when a client closes its socket during
//     a running query, and this test never does that.
//   - B1: tx.Commit and tx.Rollback inside fn go to the server; COMMIT as
//     SQL text inside fn is refused and nothing is committed.
//   - S1: a TIMETZ value that the driver returns loads into a TIMETZ column
//     with its offset (also +00), and reads back the same.
//
// Every object is named ICX_GO_B2_R2* and dropped at the end.

import (
	"context"
	"database/sql"
	"errors"
	"testing"
	"time"
)

func TestLiveRound2B2(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run("appliance", func(t *testing.T) {
			ctx := context.Background()
			db := live152Open(t, host)
			defer db.Close()
			c, err := db.Conn(ctx)
			if err != nil {
				t.Fatal(err)
			}
			defer c.Close()
			var version string
			if err := c.QueryRowContext(ctx, "SELECT version()").Scan(&version); err != nil {
				t.Fatal(err)
			}
			t.Logf("%s", version)
			liveB2DropAll(t, ctx, c)
			defer func() {
				liveB2DropAll(t, ctx, c)
				if left := liveB2Tables(t, ctx, c); len(left) != 0 {
					t.Errorf("objects left after the drop: %q", left)
				} else {
					t.Logf("cleanup: no ICX_GO_B2_* table is left")
				}
			}()
			exec := func(q string) {
				t.Helper()
				if _, err := c.ExecContext(ctx, q); err != nil {
					t.Fatalf("%s: %v", q, err)
				}
			}
			count := func() int {
				t.Helper()
				var n int
				if err := c.QueryRowContext(ctx, "SELECT COUNT(*) FROM ICX_GO_B2_R2TX").Scan(&n); err != nil {
					t.Fatalf("count: %v", err)
				}
				return n
			}
			state := func() (bad, inTx, block bool) {
				t.Helper()
				if err := c.Raw(func(dc any) error {
					cn := dc.(*conn)
					bad, inTx, block = cn.bad, cn.isInTransaction(), cn.txBlock
					return nil
				}); err != nil {
					t.Fatal(err)
				}
				return
			}
			exec("CREATE TABLE ICX_GO_B2_R2TX (I INTEGER) DISTRIBUTE ON RANDOM")

			// B1: the ctx times out at an idle point inside fn.
			tctx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
			err = Transaction(tctx, c, nil, func(tx *sql.Tx) error {
				if _, err := tx.ExecContext(ctx, "INSERT INTO ICX_GO_B2_R2TX VALUES (1)"); err != nil {
					return err
				}
				<-tctx.Done()
				// database/sql now rolls back on its own goroutine.
				time.Sleep(300 * time.Millisecond)
				return tctx.Err()
			})
			cancel()
			if !errors.Is(err, context.DeadlineExceeded) {
				t.Fatalf("ctx timeout: %v, want context.DeadlineExceeded", err)
			}
			if bad, inTx, block := state(); bad || inTx || block {
				t.Fatalf("after the timeout: bad=%v inTx=%v block=%v", bad, inTx, block)
			}
			if n := count(); n != 0 {
				t.Fatalf("after the timeout %d rows, want 0 (rolled back)", n)
			}
			var one int
			if err := c.QueryRowContext(ctx, "SELECT 1").Scan(&one); err != nil || one != 1 {
				t.Fatalf("query on the same *sql.Conn after the timeout: %v", err)
			}
			t.Logf("B1 ctx timeout inside fn: rolled back, connection good, next query ran")

			// B1: tx.Rollback and tx.Commit inside fn go to the server.
			err = Transaction(ctx, c, nil, func(tx *sql.Tx) error {
				if _, err := tx.ExecContext(ctx, "INSERT INTO ICX_GO_B2_R2TX VALUES (2)"); err != nil {
					return err
				}
				return tx.Rollback()
			})
			if !errors.Is(err, sql.ErrTxDone) || count() != 0 {
				t.Fatalf("tx.Rollback inside fn: %v, %d rows", err, count())
			}
			err = Transaction(ctx, c, nil, func(tx *sql.Tx) error {
				if _, err := tx.ExecContext(ctx, "INSERT INTO ICX_GO_B2_R2TX VALUES (3)"); err != nil {
					return err
				}
				return tx.Commit()
			})
			if !errors.Is(err, sql.ErrTxDone) || count() != 1 {
				t.Fatalf("tx.Commit inside fn: %v, %d rows", err, count())
			}
			// The caller's COMMIT as SQL text stays refused.
			err = Transaction(ctx, c, nil, func(tx *sql.Tx) error {
				if _, err := tx.ExecContext(ctx, "INSERT INTO ICX_GO_B2_R2TX VALUES (4)"); err != nil {
					return err
				}
				_, err := tx.ExecContext(ctx, "COMMIT")
				return err
			})
			if !errors.Is(err, ErrTransactionControl) || count() != 1 {
				t.Fatalf("COMMIT as SQL text: %v, %d rows", err, count())
			}
			if bad, inTx, block := state(); bad || inTx || block {
				t.Fatalf("after the API cases: bad=%v inTx=%v block=%v", bad, inTx, block)
			}
			t.Logf("B1 tx.Rollback, tx.Commit sent; COMMIT as SQL refused")

			// S1: TIMETZ copies with its offset.
			src := `SELECT 1 AS ID, CAST('03:04:05+00' AS TIMETZ) AS TZ
				UNION ALL SELECT 2, CAST('03:04:05.5+05:30' AS TIMETZ)
				UNION ALL SELECT 3, CAST('23:59:59-08' AS TIMETZ) ORDER BY 1`
			rows, err := c.QueryContext(ctx, src)
			if err != nil {
				t.Fatal(err)
			}
			var load [][]any
			var orig []time.Time
			for rows.Next() {
				var id int
				var tz time.Time
				if err := rows.Scan(&id, &tz); err != nil {
					t.Fatal(err)
				}
				load = append(load, []any{id, tz})
				orig = append(orig, tz)
			}
			if err := rows.Err(); err != nil {
				t.Fatal(err)
			}
			rows.Close()
			exec("CREATE TABLE ICX_GO_B2_R2TZ (ID INTEGER, TZ TIMETZ) DISTRIBUTE ON RANDOM")
			res, err := LoadRows(ctx, c, "icx_go_b2_r2tz", load, nil)
			if err != nil || res.Inserted != 3 {
				t.Fatalf("LoadRows TIMETZ: %+v %v", res, err)
			}
			var srcText, gotText []string
			for _, r := range liveB2Rows(t, ctx, c, `SELECT CAST(TZ AS VARCHAR(40)) FROM (`+src+`) s ORDER BY ID`) {
				srcText = append(srcText, r[0])
			}
			for _, r := range liveB2Rows(t, ctx, c, `SELECT CAST(TZ AS VARCHAR(40)) FROM ICX_GO_B2_R2TZ ORDER BY ID`) {
				gotText = append(gotText, r[0])
			}
			if len(srcText) != 3 || len(gotText) != 3 {
				t.Fatalf("texts %q %q", srcText, gotText)
			}
			for i := range srcText {
				if srcText[i] != gotText[i] {
					t.Errorf("row %d: loaded %q, source %q", i+1, gotText[i], srcText[i])
				}
			}
			rows, err = c.QueryContext(ctx, "SELECT TZ FROM ICX_GO_B2_R2TZ ORDER BY ID")
			if err != nil {
				t.Fatal(err)
			}
			i := 0
			for rows.Next() {
				var tz time.Time
				if err := rows.Scan(&tz); err != nil {
					t.Fatal(err)
				}
				_, o1 := orig[i].Zone()
				_, o2 := tz.Zone()
				if !tz.Equal(orig[i]) || o1 != o2 {
					t.Errorf("row %d: read back %v, source %v", i+1, tz, orig[i])
				}
				i++
			}
			rows.Close()
			t.Logf("S1 TIMETZ copy: %q", gotText)
		})
	}
}
