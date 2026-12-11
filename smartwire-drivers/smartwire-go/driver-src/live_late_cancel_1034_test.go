package smartwire

// Live test of M1 of the PR #1034 review on every appliance in
// SMARTWIRE_TEST_HOSTS (see TESTS.md). Inside a transaction the caller
// reads one row of a small, complete answer, then waits past the deadline
// (query_timeout, or a caller context). The driver must not send a late
// cancel: on NPS it aborts the idle transaction, and the next statement or
// COMMIT fails. The test creates I1034_QT and I1034_CTX in the test
// database and drops them, on a connection with no timeout. It runs no
// long query, and the deadline (8 s) is far above the time of its small
// statements also on a loaded host, so no cancel goes out: it is safe on
// NPS 7.2.
// TestLive1034CommentEndsAtCR checks the lexer rule of review N1.

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"
)

func TestLive1034NoLateCancelInTransaction(t *testing.T) {
	sessionTestEnv(t, noSessionFiles(t)...)
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			for _, tc := range []struct {
				name, table, dsnExtra string
				callerDeadline        bool
			}{
				{"query_timeout", "I1034_QT", fmt.Sprintf(" session.query_timeout=%d", int(live1034Deadline/time.Second)), false},
				{"caller deadline", "I1034_CTX", "", true},
			} {
				t.Run(tc.name, func(t *testing.T) {
					db, err := live979SessionDB(t, live152DSN(host)+tc.dsnExtra, nil)
					if err != nil {
						t.Fatal(err)
					}
					defer db.Close()
					plain := live152Open(t, host)
					defer plain.Close()
					live1034LateCancel(t, db, plain, host, tc.table, tc.callerDeadline)
				})
			}
		})
	}
}

// live1034Deadline is the query_timeout and the caller deadline of the
// late-cancel test. The caller holds the rows 2.5 s longer.
const live1034Deadline = 8 * time.Second

func live1034LateCancel(t *testing.T, db, plain *sql.DB, host, table string, callerDeadline bool) {
	ctx := context.Background()
	if _, err := plain.ExecContext(ctx, "CREATE TABLE "+table+" (A INTEGER) DISTRIBUTE ON RANDOM"); err != nil {
		t.Fatalf("create: %v", err)
	}
	defer func() {
		if _, err := plain.ExecContext(ctx, "DROP TABLE "+table); err != nil {
			t.Errorf("drop: %v", err)
		}
	}()
	tx, err := db.BeginTx(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	committed := false
	defer func() {
		if !committed {
			_ = tx.Rollback()
		}
	}()
	for i := 1; i <= 3; i++ {
		if _, err := tx.ExecContext(ctx, fmt.Sprintf("INSERT INTO %s VALUES (%d)", table, i)); err != nil {
			t.Fatalf("insert %d: %v", i, err)
		}
	}
	qctx, stop := ctx, context.CancelFunc(func() {})
	if callerDeadline {
		qctx, stop = context.WithTimeout(ctx, live1034Deadline)
	}
	defer stop()
	rows, err := tx.QueryContext(qctx, "SELECT A FROM "+table+" ORDER BY A")
	if err != nil {
		t.Fatalf("query: %v", err)
	}
	var got []int
	if !rows.Next() {
		t.Fatalf("no first row: %v", rows.Err())
	}
	var a int
	if err := rows.Scan(&a); err != nil {
		t.Fatal(err)
	}
	got = append(got, a)
	// The whole answer is on the client. The caller works on row 1 past
	// the deadline.
	time.Sleep(live1034Deadline + 2500*time.Millisecond)
	for rows.Next() {
		if err := rows.Scan(&a); err != nil {
			t.Fatal(err)
		}
		got = append(got, a)
	}
	rerr := rows.Err()
	rows.Close()
	if callerDeadline {
		// database/sql closes the rows when the caller context ends, and
		// reports the context error. The transaction must stay usable.
		if rerr != nil && !errors.Is(rerr, context.DeadlineExceeded) {
			t.Fatalf("rows: %v", rerr)
		}
	} else if rerr != nil || fmt.Sprint(got) != "[1 2 3]" {
		t.Fatalf("query_timeout cut a complete answer: rows %v, err %v", got, rerr)
	}
	t.Logf("rows read %v, rows error %v", got, rerr)
	if _, err := tx.ExecContext(ctx, "INSERT INTO "+table+" VALUES (4)"); err != nil {
		t.Fatalf("the next statement in the transaction failed (a late cancel aborted it?): %v", err)
	}
	if err := tx.Commit(); err != nil {
		t.Fatalf("COMMIT failed (a late cancel aborted the transaction?): %v", err)
	}
	committed = true
	if s := otherSession(t, host, table); s != "[1 2 3 4]" {
		t.Fatalf("another session reads %s, want [1 2 3 4]", s)
	}
}

// live1034Major is the major release of the appliance, from
// _v_system_info (a one-row view).
func live1034Major(t *testing.T, db *sql.DB) int {
	t.Helper()
	var v string
	if err := db.QueryRow("SELECT system_software_version FROM _v_system_info").Scan(&v); err != nil {
		t.Fatalf("server version: %v", err)
	}
	var major int
	if _, err := fmt.Sscanf(strings.TrimPrefix(strings.TrimSpace(v), "Release "), "%d", &major); err != nil {
		t.Fatalf("server version %q: %v", v, err)
	}
	return major
}

// PR #1034 review N1: the server ends a -- comment at a lone '\r'. The
// driver lexer (scanSQLOutside) must follow the same rule.
func TestLive1034CommentEndsAtCR(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			db := live152Open(t, host)
			defer db.Close()
			rows, err := db.Query("SELECT 1 AS A -- c\r, 2 AS B")
			if err != nil {
				t.Fatal(err)
			}
			cols, err := rows.Columns()
			rows.Close()
			if err != nil || len(cols) != 2 {
				t.Fatalf("columns %v, err %v: the server did not end the comment at CR", cols, err)
			}
		})
	}
}

// Review 2 M1: a server that keeps sending rows does not extend
// query_timeout. The caller reads a long stream (a cross join) without a
// pause; the cancel must still go out, the error must name the timeout,
// and the connection must answer the next query. A long query: NPS 11 and
// later only. It creates I1034_S and drops it.
func TestLive1034StreamTimeout(t *testing.T) {
	sessionTestEnv(t, noSessionFiles(t)...)
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			db, err := live979SessionDB(t, live152DSN(host)+" session.query_timeout=1", nil)
			if err != nil {
				t.Fatal(err)
			}
			defer db.Close()
			if major := live1034Major(t, db); major < 11 {
				t.Skipf("NPS %d: no long query on this release", major)
			}
			ctx := context.Background()
			if _, err := db.ExecContext(ctx, "CREATE TABLE I1034_S (A INTEGER) DISTRIBUTE ON RANDOM"); err != nil {
				t.Fatalf("create: %v", err)
			}
			defer func() {
				if _, err := db.ExecContext(ctx, "DROP TABLE I1034_S"); err != nil {
					t.Errorf("drop: %v", err)
				}
			}()
			if _, err := db.ExecContext(ctx, "INSERT INTO I1034_S VALUES (1)"); err != nil {
				t.Fatal(err)
			}
			for i := 0; i < 10; i++ { // 1024 rows
				if _, err := db.ExecContext(ctx, "INSERT INTO I1034_S SELECT A + 1 FROM I1034_S"); err != nil {
					t.Fatal(err)
				}
			}
			start := time.Now()
			rows, err := db.QueryContext(ctx, "SELECT a.A, b.A, c.A FROM I1034_S a, I1034_S b, I1034_S c")
			if err != nil {
				t.Fatalf("query: %v", err)
			}
			n := 0
			for rows.Next() {
				n++
				if time.Since(start) > 20*time.Second {
					break // the timeout did not fire; the check below fails
				}
			}
			rerr := rows.Err()
			rows.Close()
			took := time.Since(start)
			t.Logf("read %d rows in %.1f s; error: %v", n, took.Seconds(), rerr)
			if rerr == nil || !strings.Contains(rerr.Error(), "session setting query_timeout") || !errors.Is(rerr, context.DeadlineExceeded) {
				t.Fatalf("the stream ended with %v after %d rows: query_timeout did not stop it", rerr, n)
			}
			if took > 15*time.Second {
				t.Fatalf("the timeout took %v", took)
			}
			var one int
			if err := db.QueryRow("SELECT 1").Scan(&one); err != nil || one != 1 {
				t.Fatalf("SELECT 1 after the timeout: %d, %v", one, err)
			}
		})
	}
}

// Review 3 of PR #1034: a caller that works 15 ms with each row of a long
// stream under query_timeout=1. The server keeps the socket buffer full,
// so only the hard cap (lateCancelHardCap, 30 s) sends the cancel. The
// caller gets the timeout error, and SELECT 1 then runs on the SAME
// connection (one open connection). NPS 11 and later only: no cancel test
// on NPS 7.2 (issue #1045).
func TestLive1034SlowCallerCap(t *testing.T) {
	sessionTestEnv(t, noSessionFiles(t)...)
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			db, err := live979SessionDB(t, live152DSN(host)+" session.query_timeout=1", nil)
			if err != nil {
				t.Fatal(err)
			}
			defer db.Close()
			db.SetMaxOpenConns(1)
			if major := live1034Major(t, db); major < 11 {
				t.Skipf("NPS %d: no cancel test on this release", major)
			}
			ctx := context.Background()
			if _, err := db.ExecContext(ctx, "CREATE TABLE I1034_C (A INTEGER) DISTRIBUTE ON RANDOM"); err != nil {
				t.Fatalf("create: %v", err)
			}
			defer func() {
				if _, err := db.ExecContext(ctx, "DROP TABLE I1034_C"); err != nil {
					t.Errorf("drop: %v", err)
				}
			}()
			if _, err := db.ExecContext(ctx, "INSERT INTO I1034_C VALUES (1)"); err != nil {
				t.Fatal(err)
			}
			for i := 0; i < 10; i++ { // 1024 rows
				if _, err := db.ExecContext(ctx, "INSERT INTO I1034_C SELECT A + 1 FROM I1034_C"); err != nil {
					t.Fatal(err)
				}
			}
			start := time.Now()
			rows, err := db.QueryContext(ctx, "SELECT a.A, b.A, c.A FROM I1034_C a, I1034_C b, I1034_C c")
			if err != nil {
				t.Fatalf("query: %v", err)
			}
			n := 0
			for rows.Next() {
				n++
				time.Sleep(15 * time.Millisecond)
				if time.Since(start) > 90*time.Second {
					break // no cancel; the check below fails
				}
			}
			rerr := rows.Err()
			rows.Close()
			took := time.Since(start)
			t.Logf("slow caller: read %d rows in %.1f s; error: %v", n, took.Seconds(), rerr)
			if rerr == nil || !strings.Contains(rerr.Error(), "session setting query_timeout") {
				t.Fatalf("the stream ended with %v after %d rows: the hard cap did not stop it", rerr, n)
			}
			if limit := time.Second + lateCancelHardCap + 15*time.Second; took > limit {
				t.Fatalf("the timeout error came after %v, more than %v", took, limit)
			}
			var one int
			if err := db.QueryRow("SELECT 1").Scan(&one); err != nil || one != 1 {
				t.Fatalf("SELECT 1 on the same connection after the cap: %d, %v", one, err)
			}
		})
	}
}

// Review 3 of PR #1034, the late 'E' (docs/session-settings.md 9.10.1).
// The hard cap is 300 ms here. In a transaction the caller holds row 1 of
// a small, complete answer past query_timeout and the cap, so the cancel
// reaches an idle transaction and NPS aborts it. The next statement fails
// with SQLSTATE 57014 and names the late cancel; COMMIT fails with 40000;
// nothing is committed; the SAME connection then runs SELECT 1. Outside a
// transaction the late cancel changes nothing. NPS 11 and later only: no
// cancel test on NPS 7.2 (issue #1045).
func TestLive1034LateCancelAbortsTransaction(t *testing.T) {
	sessionTestEnv(t, noSessionFiles(t)...)
	shortCap1034(t, 300*time.Millisecond)
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			db, err := live979SessionDB(t, live152DSN(host)+" session.query_timeout=1", nil)
			if err != nil {
				t.Fatal(err)
			}
			defer db.Close()
			db.SetMaxOpenConns(1)
			if major := live1034Major(t, db); major < 11 {
				t.Skipf("NPS %d: no cancel test on this release", major)
			}
			ctx := context.Background()
			if _, err := db.ExecContext(ctx, "CREATE TABLE I1034_L (A INTEGER) DISTRIBUTE ON RANDOM"); err != nil {
				t.Fatalf("create: %v", err)
			}
			defer func() {
				if _, err := db.ExecContext(ctx, "DROP TABLE I1034_L"); err != nil {
					t.Errorf("drop: %v", err)
				}
			}()
			// hold reads row 1 of a complete answer and keeps the rows open
			// past the timeout and the cap.
			hold := func(q interface {
				QueryContext(context.Context, string, ...any) (*sql.Rows, error)
			}) error {
				rows, err := q.QueryContext(ctx, "SELECT A FROM I1034_L ORDER BY A")
				if err != nil {
					t.Fatalf("query: %v", err)
				}
				defer rows.Close()
				if !rows.Next() {
					t.Fatalf("no first row: %v", rows.Err())
				}
				time.Sleep(2500 * time.Millisecond)
				for rows.Next() {
				}
				return rows.Err()
			}
			for _, next := range []string{"INSERT", "COMMIT"} {
				tx, err := db.BeginTx(ctx, nil)
				if err != nil {
					t.Fatal(err)
				}
				for i := 1; i <= 3; i++ {
					if _, err := tx.ExecContext(ctx, fmt.Sprintf("INSERT INTO I1034_L VALUES (%d)", i)); err != nil {
						t.Fatalf("insert: %v", err)
					}
				}
				rerr := hold(tx)
				if rerr == nil || !strings.Contains(rerr.Error(), "session setting query_timeout") {
					t.Fatalf("%s: rows after the cap: %v", next, rerr)
				}
				var pe *Error
				if next == "INSERT" {
					_, err = tx.ExecContext(ctx, "INSERT INTO I1034_L VALUES (4)")
					if err == nil || !errors.As(err, &pe) || pe.Code != "57014" || !strings.Contains(err.Error(), "aborted the transaction") {
						t.Fatalf("INSERT after the late cancel: %v", err)
					}
					t.Logf("INSERT after the late cancel: %v", err)
				}
				err = tx.Commit()
				if err == nil || !errors.As(err, &pe) || pe.Code != "40000" {
					t.Fatalf("%s: COMMIT after the late cancel: %v", next, err)
				}
				if next == "COMMIT" && !strings.Contains(err.Error(), "aborted the transaction") {
					t.Fatalf("COMMIT does not name the late cancel: %v", err)
				}
				t.Logf("%s: COMMIT after the late cancel: %v", next, err)
				var n int
				if err := db.QueryRowContext(ctx, "SELECT COUNT(*) FROM I1034_L").Scan(&n); err != nil || n != 0 {
					t.Fatalf("%s: rows after the aborted transaction: %d, %v (the same connection must be in step, and nothing committed)", next, n, err)
				}
			}
			// Outside a transaction: the cancel crosses the complete answer,
			// NPS sends nothing, and the next statements run.
			if _, err := db.ExecContext(ctx, "INSERT INTO I1034_L VALUES (1)"); err != nil {
				t.Fatal(err)
			}
			if _, err := db.ExecContext(ctx, "INSERT INTO I1034_L VALUES (2)"); err != nil {
				t.Fatal(err)
			}
			rerr := hold(db)
			t.Logf("outside a transaction: rows error %v", rerr)
			for i := 0; i < 3; i++ {
				var n int
				if err := db.QueryRowContext(ctx, "SELECT COUNT(*) FROM I1034_L").Scan(&n); err != nil || n != 2 {
					t.Fatalf("statement %d after a late cancel outside a transaction: %d, %v", i, n, err)
				}
			}
		})
	}
}
