package smartwire

// Live tests for GH #152 through database/sql, on every appliance in
// SMARTWIRE_TEST_HOSTS (comma-separated). They skip when it is not set.
//
//	SMARTWIRE_TEST_HOSTS=<nps7>,<nps11> SMARTWIRE_TEST_DB=SWTEST \
//	SMARTWIRE_TEST_USER=<user> SMARTWIRE_TEST_PASSWORD=<password> \
//	go test -v -run Live152 .
//
// The tests create only objects named SWG_152_* and drop them at the end.

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"
)

func live152Hosts(t *testing.T) []string {
	t.Helper()
	var hosts []string
	for _, h := range strings.Split(os.Getenv("SMARTWIRE_TEST_HOSTS"), ",") {
		if h = strings.TrimSpace(h); h != "" {
			hosts = append(hosts, h)
		}
	}
	if len(hosts) == 0 {
		t.Skip("no appliance configured: set SMARTWIRE_TEST_HOSTS (see TESTS.md)")
	}
	return hosts
}

func live152DSN(host string) string {
	env := func(key, fallback string) string {
		if v := os.Getenv(key); v != "" {
			return v
		}
		return fallback
	}
	return fmt.Sprintf("host=%s port=5480 dbname=%s user=%s password=%s sslmode=disable logLevel=OFF",
		host, env("SMARTWIRE_TEST_DB", "DEVELOPMENT"), env("SMARTWIRE_TEST_USER", "admin"),
		env("SMARTWIRE_TEST_PASSWORD", "password"))
}

// live152Open opens a pool of one connection, so that the session state
// (an open transaction) stays across calls.
func live152Open(t *testing.T, host string) *sql.DB {
	t.Helper()
	return live152OpenDSN(t, live152DSN(host))
}

func live152OpenDSN(t *testing.T, dsn string) *sql.DB {
	t.Helper()
	db, err := sql.Open("smartwire", dsn)
	if err != nil {
		t.Fatal(err)
	}
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	if err := db.Ping(); err != nil {
		t.Fatalf("ping: %v", err)
	}
	return db
}

// otherSession reads the table from a new session: only committed rows.
func otherSession(t *testing.T, host, table string) string {
	t.Helper()
	db, err := sql.Open("smartwire", live152DSN(host))
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	rows, err := db.Query("SELECT a FROM " + table + " ORDER BY a")
	if err != nil {
		t.Fatalf("other session: %v", err)
	}
	defer rows.Close()
	var got []int
	for rows.Next() {
		var a int
		if err := rows.Scan(&a); err != nil {
			t.Fatal(err)
		}
		got = append(got, a)
	}
	if err := rows.Err(); err != nil {
		t.Fatal(err)
	}
	return fmt.Sprint(got)
}

func liveWantCode(t *testing.T, what string, err error, code ErrorCode) {
	t.Helper()
	var pe *Error
	if !errors.As(err, &pe) || pe.Code != code {
		t.Fatalf("%s: err = %v, want SQLSTATE %s", what, err, code)
	}
}

func queryInt(t *testing.T, q interface {
	QueryRowContext(context.Context, string, ...interface{}) *sql.Row
}, sqlText string) int {
	t.Helper()
	var v int
	if err := q.QueryRowContext(context.Background(), sqlText).Scan(&v); err != nil {
		t.Fatalf("%s: %v", sqlText, err)
	}
	return v
}

func TestLive152(t *testing.T) {
	for _, host := range live152Hosts(t) {
		host := host
		t.Run(host, func(t *testing.T) {
			db := live152Open(t, host)
			defer db.Close()
			ctx := context.Background()
			db.Exec("DROP TABLE SWG_152_TX IF EXISTS")
			if _, err := db.Exec("CREATE TABLE SWG_152_TX (a INTEGER) DISTRIBUTE ON (a)"); err != nil {
				t.Fatal(err)
			}
			defer func() {
				if _, err := db.Exec("DROP TABLE SWG_152_TX"); err != nil {
					t.Errorf("cleanup: %v", err)
				}
			}()
			t.Run("transactions on the pool", func(t *testing.T) { liveTxPool(t, host, db) })
			t.Run("transactions on one pinned conn", func(t *testing.T) { liveTxPinned(t, host, db) })
			t.Run("transaction as SQL text", func(t *testing.T) { liveTxText(t, host, db) })
			t.Run("Commit and Rollback with a cancellable context", func(t *testing.T) { liveTxContext(t, host, db) })
			conn, err := db.Conn(ctx)
			if err != nil {
				t.Fatal(err)
			}
			defer conn.Close()
			t.Run("empty and comment-only SQL", func(t *testing.T) { liveEmpty(t, conn) })
			t.Run("Exec of row-returning SQL", func(t *testing.T) { liveExecRows(t, conn) })
			t.Run("multi-statement Query", func(t *testing.T) { liveMulti(t, conn) })
			t.Run("notices", func(t *testing.T) { liveNotices(t, host, conn) })
			t.Run("statement while rows are open", func(t *testing.T) { liveBusy(t, conn) })
		})
	}
}

func liveTxPool(t *testing.T, host string, db *sql.DB) {
	ctx := context.Background()
	exec := func(tx *sql.Tx, q string) error { _, err := tx.ExecContext(ctx, q); return err }
	tx, err := db.BeginTx(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := exec(tx, "INSERT INTO SWG_152_TX VALUES (1)"); err != nil {
		t.Fatal(err)
	}
	if err := tx.Commit(); err != nil {
		t.Fatalf("commit 1: %v", err)
	}
	tx, _ = db.BeginTx(ctx, nil)
	exec(tx, "INSERT INTO SWG_152_TX VALUES (2)")
	if err := tx.Rollback(); err != nil {
		t.Fatalf("rollback 2: %v", err)
	}
	// The defect: an error, then the INSERT and the Commit returned nil.
	tx, _ = db.BeginTx(ctx, nil)
	if err := exec(tx, "INSERT INTO SWG_152_TX VALUES (3)"); err != nil {
		t.Fatal(err)
	}
	if err := exec(tx, "SELECT 1/0"); err == nil {
		t.Fatal("SELECT 1/0: no error")
	}
	liveWantCode(t, "INSERT after the error", exec(tx, "INSERT INTO SWG_152_TX VALUES (4)"), "25P02")
	var x int
	liveWantCode(t, "SELECT after the error", tx.QueryRowContext(ctx, "SELECT 5").Scan(&x), "25P02")
	err = tx.Commit()
	liveWantCode(t, "Commit of the failed transaction", err, "40000")
	if !errors.Is(err, ErrInFailedTransaction) {
		t.Fatalf("Commit error %v is not ErrInFailedTransaction", err)
	}
	// Two more transactions on the same pooled connection are real.
	for _, v := range []int{6, 7} {
		tx, err := db.BeginTx(ctx, nil)
		if err != nil {
			t.Fatal(err)
		}
		if err := exec(tx, fmt.Sprintf("INSERT INTO SWG_152_TX VALUES (%d)", v)); err != nil {
			t.Fatal(err)
		}
		if err := tx.Commit(); err != nil {
			t.Fatalf("commit %d: %v", v, err)
		}
	}
	if got := otherSession(t, host, "SWG_152_TX"); got != "[1 6 7]" {
		t.Fatalf("other session sees %s, want [1 6 7]", got)
	}
	if got := queryInt(t, db, "SELECT COUNT(*) FROM SWG_152_TX"); got != 3 {
		t.Fatalf("same pool sees %d rows, want 3", got)
	}
}

func liveTxPinned(t *testing.T, host string, db *sql.DB) {
	ctx := context.Background()
	conn, err := db.Conn(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	for _, step := range []struct {
		v      int
		commit bool
	}{{8, true}, {9, false}, {10, true}, {11, false}, {12, true}} {
		tx, err := conn.BeginTx(ctx, nil)
		if err != nil {
			t.Fatalf("begin %d: %v", step.v, err)
		}
		if _, err := tx.ExecContext(ctx, fmt.Sprintf("INSERT INTO SWG_152_TX VALUES (%d)", step.v)); err != nil {
			t.Fatal(err)
		}
		if step.commit {
			err = tx.Commit()
		} else {
			err = tx.Rollback()
		}
		if err != nil {
			t.Fatalf("end %d: %v", step.v, err)
		}
	}
	if got := otherSession(t, host, "SWG_152_TX"); got != "[1 6 7 8 10 12]" {
		t.Fatalf("other session sees %s, want [1 6 7 8 10 12]", got)
	}
}

func liveTxText(t *testing.T, host string, db *sql.DB) {
	ctx := context.Background()
	conn, err := db.Conn(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	exec := func(q string) error { _, err := conn.ExecContext(ctx, q); return err }
	if err := exec("BEGIN"); err != nil {
		t.Fatal(err)
	}
	exec("INSERT INTO SWG_152_TX VALUES (13)")
	if err := exec("SELECT 1/0"); err == nil {
		t.Fatal("SELECT 1/0: no error")
	}
	liveWantCode(t, "INSERT after the error", exec("INSERT INTO SWG_152_TX VALUES (14)"), "25P02")
	liveWantCode(t, "COMMIT as SQL text", exec("COMMIT"), "40000")
	// The connection is usable and out of the transaction.
	if got := queryInt(t, conn, "SELECT 42"); got != 42 {
		t.Fatalf("SELECT 42 = %d", got)
	}
	if got := otherSession(t, host, "SWG_152_TX"); got != "[1 6 7 8 10 12]" {
		t.Fatalf("other session sees %s, want [1 6 7 8 10 12]", got)
	}
	// A transaction as SQL text after that is real.
	if err := exec("BEGIN WORK"); err != nil {
		t.Fatal(err)
	}
	exec("INSERT INTO SWG_152_TX VALUES (15)")
	if err := exec("COMMIT WORK"); err != nil {
		t.Fatalf("COMMIT WORK: %v", err)
	}
	if got := otherSession(t, host, "SWG_152_TX"); got != "[1 6 7 8 10 12 15]" {
		t.Fatalf("other session sees %s, want [1 6 7 8 10 12 15]", got)
	}
}

func liveEmpty(t *testing.T, conn *sql.Conn) {
	ctx := context.Background()
	for i, q := range []string{"-- only a comment", "/* c */", "", "   ", "-- a\n-- b\n", ";"} {
		rows, err := conn.QueryContext(ctx, q)
		if err != nil {
			t.Fatalf("Query(%q): %v", q, err)
		}
		cols, _ := rows.Columns()
		if rows.Next() || len(cols) != 0 {
			t.Fatalf("Query(%q): cols %v and a row", q, cols)
		}
		if err := rows.Close(); err != nil {
			t.Fatalf("Query(%q) close: %v", q, err)
		}
		if _, err := conn.ExecContext(ctx, q); err != nil {
			t.Fatalf("Exec(%q): %v", q, err)
		}
		if got := queryInt(t, conn, fmt.Sprintf("SELECT %d", 42+i)); got != 42+i {
			t.Fatalf("after %q: SELECT %d read %d", q, 42+i, got)
		}
	}
}

func liveExecRows(t *testing.T, conn *sql.Conn) {
	ctx := context.Background()
	for i, q := range []string{"SELECT 1;", "SELECT 7 AS a; ", "/* c */ SELECT 5 AS z",
		"SELECT 1 AS x; SELECT 2 AS y", "SELECT a FROM SWG_152_TX"} {
		res, err := conn.ExecContext(ctx, q)
		if err != nil {
			t.Fatalf("Exec(%q): %v", q, err)
		}
		if n, err := res.RowsAffected(); err != nil || n != 0 {
			t.Fatalf("Exec(%q): RowsAffected %d %v, want 0", q, n, err)
		}
		if got := queryInt(t, conn, fmt.Sprintf("SELECT %d", 50+i)); got != 50+i {
			t.Fatalf("after Exec(%q): read %d", q, got)
		}
	}
}

func liveMulti(t *testing.T, conn *sql.Conn) {
	ctx := context.Background()
	read := func(q string) ([][]string, error) {
		rows, err := conn.QueryContext(ctx, q)
		if err != nil {
			return nil, err
		}
		defer rows.Close()
		var sets [][]string
		for {
			var set []string
			for rows.Next() {
				var v string
				if err := rows.Scan(&v); err != nil {
					return sets, err
				}
				set = append(set, v)
			}
			sets = append(sets, set)
			if !rows.NextResultSet() {
				break
			}
		}
		return sets, rows.Err()
	}
	for _, c := range []struct{ q, want string }{
		{"SELECT 1 AS x; SELECT 2 AS y", "[[1] [2]]"},
		{"SELECT 1 AS x; SET DATESTYLE TO 'ISO'; SELECT 'b' AS y; SELECT 3", "[[1] [b] [3]]"},
		{"SELECT a FROM SWG_152_TX WHERE a < 7 ORDER BY a; SELECT COUNT(*) FROM SWG_152_TX", "[[1 6] [7]]"},
	} {
		sets, err := read(c.q)
		if err != nil || fmt.Sprint(sets) != c.want {
			t.Fatalf("%q: sets %v err %v, want %s", c.q, sets, err, c.want)
		}
	}
	sets, err := read("SELECT 1 AS x; SELECT 1/0")
	if err == nil || !strings.Contains(err.Error(), "Divide by 0") || fmt.Sprint(sets) != "[[1]]" {
		t.Fatalf("error in statement 2: sets %v err %v", sets, err)
	}
	if got := queryInt(t, conn, "SELECT 60"); got != 60 {
		t.Fatalf("after the multi-statement error: read %d", got)
	}
}

func liveNotices(t *testing.T, host string, conn *sql.Conn) {
	ctx := context.Background()
	notices := func() []string {
		var n []string
		if err := conn.Raw(func(dc interface{}) error {
			n = dc.(NoticeReader).Notices()
			return nil
		}); err != nil {
			t.Fatal(err)
		}
		return n
	}
	if _, err := conn.ExecContext(ctx, "SHOW DATESTYLE"); err != nil {
		t.Fatal(err)
	}
	if n := notices(); len(n) != 1 || !strings.Contains(n[0], "Output style is") {
		t.Fatalf("SHOW DATESTYLE notices %q", n)
	}
	rows, err := conn.QueryContext(ctx, "EXPLAIN SELECT a FROM SWG_152_TX")
	if err != nil {
		t.Fatal(err)
	}
	cols, _ := rows.Columns()
	if rows.Next() || len(cols) != 0 {
		t.Fatalf("EXPLAIN: a fake result set, cols %v", cols)
	}
	rows.Close()
	if n := notices(); len(n) == 0 || !strings.Contains(strings.Join(n, "\n"), "SWG_152_TX") {
		t.Fatalf("EXPLAIN notices %q", n)
	}
	conn.ExecContext(ctx, "BEGIN")
	conn.ExecContext(ctx, "BEGIN")
	if n := notices(); len(n) != 1 || !strings.Contains(n[0], "already a transaction in progress") {
		t.Fatalf("nested BEGIN notices %q", n)
	}
	if _, err := conn.ExecContext(ctx, "ROLLBACK"); err != nil {
		t.Fatal(err)
	}

	// The Connector handler gets each notice.
	c, err := NewConnector(live152DSN(host))
	if err != nil {
		t.Fatal(err)
	}
	var seen []string
	c.SetNoticeHandler(func(n string) { seen = append(seen, n) })
	db := sql.OpenDB(c)
	defer db.Close()
	if _, err := db.Exec("SHOW DATESTYLE"); err != nil {
		t.Fatal(err)
	}
	if len(seen) != 1 || !strings.Contains(seen[0], "Output style is") {
		t.Fatalf("handler saw %q", seen)
	}
}

// HIGH 1 of the review: Commit and Rollback of failed and healthy
// transactions return in time with WithCancel and WithTimeout contexts.
// Light statements only (rule F2).
func liveTxContext(t *testing.T, host string, db *sql.DB) {
	for _, kind := range []string{"WithCancel", "WithTimeout"} {
		for _, c := range []struct {
			name           string
			failed, commit bool
		}{{"failed commit", true, true}, {"failed rollback", true, false}, {"healthy commit", false, true}, {"healthy rollback", false, false}} {
			var ctx context.Context
			var cancel context.CancelFunc
			if kind == "WithCancel" {
				ctx, cancel = context.WithCancel(context.Background())
			} else {
				ctx, cancel = context.WithTimeout(context.Background(), time.Minute)
			}
			done := make(chan error, 1)
			go func() {
				tx, err := db.BeginTx(ctx, nil)
				if err != nil {
					done <- err
					return
				}
				q := "SELECT 1"
				if c.failed {
					q = "SELECT 1/0"
				}
				tx.ExecContext(ctx, q)
				if c.commit {
					done <- tx.Commit()
				} else {
					done <- tx.Rollback()
				}
			}()
			select {
			case err := <-done:
				switch {
				case c.failed && c.commit:
					liveWantCode(t, kind+" "+c.name, err, "40000")
				case err != nil:
					t.Fatalf("%s %s: %v", kind, c.name, err)
				}
			case <-time.After(20 * time.Second):
				t.Fatalf("%s %s: no return within 20 s", kind, c.name)
			}
			cancel()
			if got := queryInt(t, db, "SELECT 61"); got != 61 {
				t.Fatalf("%s %s: next statement read %d", kind, c.name, got)
			}
		}
	}
}

// MEDIUM 2 of the review: a statement while rows are open is refused, and
// the rows stay readable.
func liveBusy(t *testing.T, conn *sql.Conn) {
	ctx := context.Background()
	rows, err := conn.QueryContext(ctx, "SELECT 1 AS x; SELECT 2 AS y")
	if err != nil {
		t.Fatal(err)
	}
	if !rows.Next() {
		t.Fatalf("no first row: %v", rows.Err())
	}
	if _, err := conn.ExecContext(ctx, "SELECT 3"); err == nil || !strings.Contains(err.Error(), "busy") {
		t.Fatalf("statement while rows are open: %v", err)
	}
	var sets []int
	for {
		for {
			var v int
			if err := rows.Scan(&v); err != nil {
				t.Fatal(err)
			}
			sets = append(sets, v)
			if !rows.Next() {
				break
			}
		}
		if !rows.NextResultSet() || !rows.Next() {
			break
		}
	}
	if err := rows.Close(); err != nil || fmt.Sprint(sets) != "[1 2]" {
		t.Fatalf("rows after the refusal: %v err %v", sets, err)
	}
	if got := queryInt(t, conn, "SELECT 62"); got != 62 {
		t.Fatalf("after Close: read %d", got)
	}
}
