package smartwire

// Live test of M1 of the PR #1034 review on every appliance in
// SMARTWIRE_TEST_HOSTS (see TESTS.md). Inside a transaction the caller
// reads one row of a small, complete answer, then waits past the deadline
// (query_timeout, or a caller context). The driver must not send a late
// cancel: on NPS it aborts the idle transaction, and the next statement or
// COMMIT fails. The test creates I1034_QT and I1034_CTX in the test
// database and drops them. It runs no long query, so it is safe on NPS 7.2.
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
				{"query_timeout", "I1034_QT", " session.query_timeout=1", false},
				{"caller deadline", "I1034_CTX", "", true},
			} {
				t.Run(tc.name, func(t *testing.T) {
					db, err := live979SessionDB(t, live152DSN(host)+tc.dsnExtra, nil)
					if err != nil {
						t.Fatal(err)
					}
					defer db.Close()
					live1034LateCancel(t, db, host, tc.table, tc.callerDeadline)
				})
			}
		})
	}
}

func live1034LateCancel(t *testing.T, db *sql.DB, host, table string, callerDeadline bool) {
	ctx := context.Background()
	if _, err := db.ExecContext(ctx, "CREATE TABLE "+table+" (A INTEGER) DISTRIBUTE ON RANDOM"); err != nil {
		t.Fatalf("create: %v", err)
	}
	defer func() {
		if _, err := db.ExecContext(ctx, "DROP TABLE "+table); err != nil {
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
		qctx, stop = context.WithTimeout(ctx, time.Second)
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
	// the deadline of 1 s.
	time.Sleep(2500 * time.Millisecond)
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
