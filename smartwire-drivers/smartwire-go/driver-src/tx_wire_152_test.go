package smartwire

// Offline regression tests for GH #152. Each script replays the exact bytes
// that NPS 7.2 and NPS 11.2 send (captured live on 2026-12-07): every message
// is a type byte, a 4-byte marker (the command number), an int32 length and
// the body. ReadyForQuery 'Z' has length 0; EmptyQueryResponse 'I' has length
// 1 and a NUL body. No appliance, no network.

import (
	"bytes"
	"context"
	"database/sql/driver"
	"errors"
	"fmt"
	"io"
	"strings"
	"testing"
)

func wireFrame(typ byte, body []byte) []byte {
	m := []byte{typ, 0, 0, 0, 1}
	m = append(m, be32(len(body))...)
	return append(m, body...)
}

func wireCstr(s string) []byte { return append([]byte(s), 0) }

// wireRowDesc describes INT4 (oid 23) text columns.
func wireRowDesc(names ...string) []byte {
	b := []byte{byte(len(names) >> 8), byte(len(names))}
	for _, n := range names {
		b = append(b, wireCstr(n)...)
		b = append(b, 0, 0, 0, 23, 0, 4, 0xff, 0xff, 0xff, 0xff, 0)
	}
	return wireFrame('T', b)
}

// wireDataRow is a 'D' row of one or more non-null text values.
func wireDataRow(vals ...string) []byte {
	bm := make([]byte, (len(vals)+7)/8)
	for i := range vals {
		bm[i/8] |= 0x80 >> (i % 8)
	}
	b := bm
	for _, v := range vals {
		b = append(b, be32(len(v)+4)...)
		b = append(b, v...)
	}
	return wireFrame('D', b)
}

func wireTag(tag string) []byte     { return wireFrame('C', wireCstr(tag)) }
func wireNotice(text string) []byte { return wireFrame('N', wireCstr(text)) }
func wireError(text string) []byte  { return wireFrame('E', wireCstr(text)) }
func wirePortal() []byte            { return wireFrame('P', wireCstr("blank")) }
func wireReady() []byte             { return wireFrame('Z', nil) }
func wireEmptyQuery() []byte        { return wireFrame('I', []byte{0}) }
func wireSelect(col, v string) []byte {
	return wireJoin(wirePortal(), wireRowDesc(col), wireDataRow(v), wireTag("SELECT"))
}
func wireTagReady(tag string) []byte { return wireJoin(wireTag(tag), wireReady()) }

func wireJoin(parts ...[]byte) []byte { return bytes.Join(parts, nil) }

func scriptedConn(parts ...[]byte) (*conn, *feedConn) {
	elog.Initialize("OFF", "", "")
	fc := newFeedConn(wireJoin(parts...))
	return &conn{c: fc}, fc
}

// readAll reads every row of the current result set as strings.
func readSet(t *testing.T, r driver.Rows) []string {
	t.Helper()
	var out []string
	for {
		dest := make([]driver.Value, len(r.Columns()))
		err := r.Next(dest)
		if err == io.EOF {
			return out
		}
		if err != nil {
			t.Fatalf("Next: %v", err)
		}
		vals := make([]string, len(dest))
		for i, v := range dest {
			vals[i] = fmt.Sprint(v)
		}
		out = append(out, strings.Join(vals, ","))
	}
}

// queryOne runs q and returns the rows of its first result set.
func queryOne(t *testing.T, cn *conn, q string) []string {
	t.Helper()
	var got []string
	err := guarded(t, q, cn, func() error {
		r, err := cn.QueryContext(context.Background(), q, nil)
		if err != nil {
			return err
		}
		got = readSet(t, r)
		return r.Close()
	})
	if err != nil {
		t.Fatalf("%s: %v", q, err)
	}
	return got
}

func wantCode(t *testing.T, what string, err error, code ErrorCode) {
	t.Helper()
	var pe *Error
	if !errors.As(err, &pe) || pe.Code != code {
		t.Fatalf("%s: err = %v (%T), want SQLSTATE %s", what, err, err, code)
	}
}

// #152 item 2: comment-only SQL gets only 'Z' from the server. QueryContext
// panicked with a nil pointer at conn_go18.go:27.
func TestCommentOnlyQueryGivesEmptyRows152(t *testing.T) {
	cn, _ := scriptedConn(wireReady(), wireSelect("A", "42"), wireReady())
	var cols int
	err := guarded(t, "comment", cn, func() error {
		r, err := cn.QueryContext(context.Background(), "-- only a comment", nil)
		if err != nil {
			return err
		}
		if r == nil {
			return errors.New("nil rows")
		}
		cols = len(r.Columns())
		if e := r.Next(make([]driver.Value, cols)); e != io.EOF {
			return fmt.Errorf("Next = %v, want io.EOF", e)
		}
		return r.Close()
	})
	if err != nil || cols != 0 {
		t.Fatalf("comment-only query: err=%v cols=%d", err, cols)
	}
	if got := queryOne(t, cn, "SELECT 42"); len(got) != 1 || got[0] != "42" {
		t.Fatalf("next statement read %v, want [42]", got)
	}
}

// Class A: an empty query gets 'I' (length 1) and then 'Z'. The stream must
// stay in step for the following statements.
func TestEmptyQueryKeepsTheStreamInStep152(t *testing.T) {
	cn, _ := scriptedConn(
		wireEmptyQuery(), wireReady(),
		wireEmptyQuery(), wireReady(),
		wireSelect("A", "42"), wireReady(),
		wireSelect("A", "43"), wireReady())
	if got := queryOne(t, cn, ""); len(got) != 0 {
		t.Fatalf("empty query rows %v", got)
	}
	if err := guarded(t, "exec blank", cn, func() error { _, err := cn.Exec("   ", nil); return err }); err != nil {
		t.Fatalf("blank Exec: %v", err)
	}
	if got := queryOne(t, cn, "SELECT 42"); len(got) != 1 || got[0] != "42" {
		t.Fatalf("SELECT 42 read %v", got)
	}
	if got := queryOne(t, cn, "SELECT 43"); len(got) != 1 || got[0] != "43" {
		t.Fatalf("SELECT 43 read %v", got)
	}
}

// #152 item 3: Exec of a row-returning statement failed with "Unknown
// response for simple exec: 'P'" and killed the connection.
func TestExecOfSelectDiscardsTheRows152(t *testing.T) {
	cn, _ := scriptedConn(
		wireSelect("A", "1"), wireReady(),
		wireSelect("X", "1"), wireTag("INSERT 0 1"), wireSelect("Y", "2"), wireReady(),
		wireTagReady("INSERT 0 1"))
	// #530: RowsAffected is the total of the INSERT, UPDATE and DELETE
	// statements, so the second text gives 1 (before #530: 0, the count of
	// the last statement).
	want := map[string]int64{"SELECT 1;": 0, "SELECT 1; INSERT INTO t VALUES (1); SELECT 2": 1}
	for _, q := range []string{"SELECT 1;", "SELECT 1; INSERT INTO t VALUES (1); SELECT 2"} {
		var n int64 = -1
		err := guarded(t, q, cn, func() error {
			res, err := cn.Exec(q, nil)
			if err != nil {
				return err
			}
			n, err = res.RowsAffected()
			return err
		})
		if err != nil || cn.bad {
			t.Fatalf("Exec(%q): err=%v bad=%v", q, err, cn.bad)
		}
		if n != want[q] {
			t.Fatalf("Exec(%q): RowsAffected %d, want %d", q, n, want[q])
		}
	}
	var n int64
	if err := guarded(t, "insert", cn, func() error {
		res, err := cn.Exec("INSERT INTO t VALUES (1)", nil)
		if err == nil {
			n, err = res.RowsAffected()
		}
		return err
	}); err != nil || n != 1 {
		t.Fatalf("next Exec: n=%d err=%v", n, err)
	}
}

// #152 item 4: every result set of a multi-statement query, in order, through
// NextResultSet; a statement without rows in the middle does not hide the
// next set.
func TestMultiStatementQueryGivesEverySet152(t *testing.T) {
	cn, _ := scriptedConn(
		wireSelect("X", "1"), wireTag("INSERT 0 1"), wireSelect("Y", "2"), wireReady(),
		wireSelect("A", "44"), wireReady())
	var sets [][]string
	var cols [][]string
	err := guarded(t, "multi", cn, func() error {
		r, err := cn.Query("SELECT 1 AS x; INSERT INTO t VALUES (1); SELECT 2 AS y", nil)
		if err != nil {
			return err
		}
		rs := r.(driver.RowsNextResultSet)
		for {
			cols = append(cols, r.Columns())
			sets = append(sets, readSet(t, r))
			if !rs.HasNextResultSet() {
				break
			}
			if err := rs.NextResultSet(); err != nil {
				return err
			}
		}
		return r.Close()
	})
	if err != nil {
		t.Fatal(err)
	}
	if fmt.Sprint(cols) != "[[X] [Y]]" || fmt.Sprint(sets) != "[[1] [2]]" {
		t.Fatalf("sets: cols %v rows %v, want [[X] [Y]] and [[1] [2]]", cols, sets)
	}
	if got := queryOne(t, cn, "SELECT 44"); len(got) != 1 || got[0] != "44" {
		t.Fatalf("next statement read %v", got)
	}
}

// Class D: an error in statement 2 is raised after the rows of statement 1,
// and the connection stays in step.
func TestErrorInSecondStatementIsRaised152(t *testing.T) {
	cn, _ := scriptedConn(
		wireSelect("X", "1"), wireError("ERROR:  Divide by 0\n"), wireReady(),
		wireSelect("A", "45"), wireReady())
	var first []string
	var nextErr error
	err := guarded(t, "multi err", cn, func() error {
		r, err := cn.Query("SELECT 1; SELECT 1/0", nil)
		if err != nil {
			return err
		}
		dest := make([]driver.Value, 1)
		if err := r.Next(dest); err != nil {
			return err
		}
		first = append(first, fmt.Sprint(dest[0]))
		nextErr = r.Next(dest)
		r.Close()
		return nil
	})
	if err != nil || fmt.Sprint(first) != "[1]" {
		t.Fatalf("first set: %v err=%v", first, err)
	}
	if nextErr == nil || nextErr == io.EOF || !strings.Contains(nextErr.Error(), "Divide by 0") {
		t.Fatalf("second statement error: %v", nextErr)
	}
	if got := queryOne(t, cn, "SELECT 45"); len(got) != 1 || got[0] != "45" {
		t.Fatalf("next statement read %v", got)
	}
}

// #152 item 1 (class B): after an error in a transaction, statements are
// refused with 25P02 and send nothing; Commit sends ROLLBACK and returns
// 40000; the next transactions on the same connection are real.
func TestCommitAfterErrorRollsBack152(t *testing.T) {
	cn, fc := scriptedConn(
		wireTagReady("BEGIN"),
		wireTagReady("INSERT 0 1"),
		wireError("ERROR:  Divide by 0\n"), wireReady(),
		wireTagReady("ROLLBACK"), // the Commit
		wireTagReady("BEGIN"),
		wireTagReady("INSERT 0 1"),
		wireTagReady("COMMIT"),
		wireTagReady("BEGIN"),
		wireTagReady("ROLLBACK"))
	run := func(what string, f func() error) error {
		t.Helper()
		return guarded(t, what, cn, f)
	}
	exec := func(q string) error { _, err := cn.Exec(q, nil); return err }

	var tx driver.Tx
	if err := run("begin", func() (err error) { tx, err = cn.Begin(); return }); err != nil {
		t.Fatal(err)
	}
	if err := run("insert", func() error { return exec("INSERT INTO t VALUES (3)") }); err != nil {
		t.Fatal(err)
	}
	if err := run("1/0", func() error { return exec("SELECT 1/0") }); err == nil {
		t.Fatal("SELECT 1/0: no error")
	}
	sent := fc.written.Len()
	wantCode(t, "Exec after error", run("insert 4", func() error { return exec("INSERT INTO t VALUES (4)") }), "25P02")
	wantCode(t, "Query after error", run("select 5", func() error { _, err := cn.Query("SELECT 5", nil); return err }), "25P02")
	if fc.written.Len() != sent {
		t.Fatalf("a refused statement went to the server: %q", fc.written.Bytes()[sent:])
	}
	err := run("commit", tx.Commit)
	wantCode(t, "Commit of a failed transaction", err, "40000")
	if !errors.Is(err, ErrInFailedTransaction) {
		t.Fatalf("Commit error %v is not ErrInFailedTransaction", err)
	}
	tail := string(fc.written.Bytes()[sent:])
	if !strings.Contains(tail, "ROLLBACK") || strings.Contains(tail, "COMMIT") {
		t.Fatalf("Commit of a failed transaction sent %q, want ROLLBACK only", tail)
	}
	if cn.isInTransaction() || cn.bad {
		t.Fatalf("after Commit: in transaction=%v bad=%v", cn.isInTransaction(), cn.bad)
	}

	// A second and a third transaction on the same connection are real.
	if err := run("begin 2", func() (err error) { tx, err = cn.Begin(); return }); err != nil {
		t.Fatal(err)
	}
	if err := run("insert 2", func() error { return exec("INSERT INTO t VALUES (6)") }); err != nil {
		t.Fatal(err)
	}
	if err := run("commit 2", tx.Commit); err != nil {
		t.Fatalf("second Commit: %v", err)
	}
	if err := run("begin 3", func() (err error) { tx, err = cn.Begin(); return }); err != nil {
		t.Fatal(err)
	}
	if err := run("rollback 3", tx.Rollback); err != nil {
		t.Fatalf("third Rollback: %v", err)
	}
	if got := strings.Count(fc.written.String(), "BEGIN"); got != 3 {
		t.Fatalf("%d BEGIN sent, want 3", got)
	}
}

// Class B: a statement that the server answers with the *ABORT STATE* tag is
// an error, never a success; COMMIT as SQL text then sends ROLLBACK.
func TestAbortStateTagIsAnError152(t *testing.T) {
	cn, fc := scriptedConn(
		wireTagReady("BEGIN"),
		wireNotice("NOTICE:  current transaction is aborted, queries ignored until end of transaction block\n"),
		wireTag("*ABORT STATE*"), wireReady(),
		wireTagReady("ROLLBACK"))
	exec := func(q string) error {
		return guarded(t, q, cn, func() error { _, err := cn.Exec(q, nil); return err })
	}
	if err := exec("BEGIN"); err != nil {
		t.Fatal(err)
	}
	if !cn.isInTransaction() {
		t.Fatal("BEGIN as SQL text did not open a transaction")
	}
	wantCode(t, "*ABORT STATE*", exec("INSERT INTO t VALUES (4)"), "25P02")
	sent := fc.written.Len()
	wantCode(t, "COMMIT text", exec("COMMIT"), "40000")
	if tail := string(fc.written.Bytes()[sent:]); !strings.Contains(tail, "ROLLBACK") || strings.Contains(tail, "COMMIT") {
		t.Fatalf("COMMIT of a failed transaction sent %q", tail)
	}
	if cn.isInTransaction() {
		t.Fatal("still in a transaction after the rollback")
	}
}

// #152 item 5 (class C): notices are kept for Exec and Query, at most 100 per
// statement (the oldest go first), and go to the handler; Query has no fake
// NOTICE column any more.
func TestNoticesAreKept152(t *testing.T) {
	many := [][]byte{}
	for i := 0; i < 105; i++ {
		many = append(many, wireNotice(fmt.Sprintf("NOTICE:  n%d\n", i)))
	}
	cn, _ := scriptedConn(
		wireNotice("NOTICE:  BEGIN: already a transaction in progress\n"), wireTagReady("BEGIN"),
		wireNotice("NOTICE:  Output style is ISO, substyle is US\n"), wireTagReady("SHOW VARIABLE"),
		wireJoin(many...), wireTagReady("GROOM TABLE"),
		wireSelect("A", "46"), wireReady())
	var seen []string
	cn.noticeHandler = func(n string) { seen = append(seen, n) }
	if err := guarded(t, "begin", cn, func() error { _, err := cn.Exec("BEGIN", nil); return err }); err != nil {
		t.Fatal(err)
	}
	if got := cn.Notices(); len(got) != 1 || got[0] != "NOTICE:  BEGIN: already a transaction in progress" {
		t.Fatalf("Exec notices %q", got)
	}
	var cols []string
	var rowsGot []string
	err := guarded(t, "show", cn, func() error {
		r, err := cn.Query("SHOW DATESTYLE", nil)
		if err != nil {
			return err
		}
		cols = r.Columns()
		rowsGot = readSet(t, r)
		return r.Close()
	})
	if err != nil || len(cols) != 0 || len(rowsGot) != 0 {
		t.Fatalf("SHOW: err=%v cols=%v rows=%v (want no fake NOTICE column)", err, cols, rowsGot)
	}
	if got := cn.Notices(); len(got) != 1 || got[0] != "NOTICE:  Output style is ISO, substyle is US" {
		t.Fatalf("Query notices %q", got)
	}
	if err := guarded(t, "groom", cn, func() error { _, err := cn.Exec("GROOM TABLE t", nil); return err }); err != nil {
		t.Fatal(err)
	}
	if got := cn.Notices(); len(got) != maxNotices || got[0] != "NOTICE:  n5" || got[99] != "NOTICE:  n104" {
		t.Fatalf("capped notices: %d, first %q", len(got), got[0])
	}
	// The handler gets the notices that each statement keeps: 1 + 1 + 100.
	if len(seen) != 102 {
		t.Fatalf("handler saw %d notices, want 102", len(seen))
	}
	queryOne(t, cn, "SELECT 46")
	if got := cn.Notices(); len(got) != 0 {
		t.Fatalf("notices of the last statement leak into the next: %q", got)
	}
}

// Rule F: notices are capped by bytes too; the oldest go first.
func TestNoticesAreCappedByBytes152(t *testing.T) {
	big := strings.Repeat("x", 600<<10)
	cn, _ := scriptedConn(wireNotice("NOTICE:  a"+big), wireNotice("NOTICE:  b"+big), wireTagReady("EXPLAIN"))
	if err := guarded(t, "explain", cn, func() error { _, err := cn.Exec("EXPLAIN x", nil); return err }); err != nil {
		t.Fatal(err)
	}
	if got := cn.Notices(); len(got) != 1 || !strings.HasPrefix(got[0], "NOTICE:  b") {
		t.Fatalf("kept %d notices, want only the newest", len(got))
	}
}

// Rule G: a notice handler that always panics changes nothing: the server
// error is returned, the transaction is still failed, the next statement is
// refused and Commit reports the rollback.
func TestPanickingNoticeHandlerChangesNothing152(t *testing.T) {
	cn, fc := scriptedConn(
		wireNotice("NOTICE:  x\n"), wireTagReady("BEGIN"),
		wireNotice("NOTICE:  y\n"), wireError("ERROR:  Divide by 0\n"), wireReady(),
		wireNotice("NOTICE:  z\n"), wireTagReady("ROLLBACK"))
	cn.noticeHandler = func(string) { panic("handler failure") }
	var tx driver.Tx
	if err := guarded(t, "begin", cn, func() (err error) { tx, err = cn.Begin(); return }); err != nil {
		t.Fatalf("Begin: %v", err)
	}
	err := guarded(t, "1/0", cn, func() error { _, err := cn.Exec("SELECT 1/0", nil); return err })
	if err == nil || !strings.Contains(err.Error(), "Divide by 0") {
		t.Fatalf("SELECT 1/0: err = %v, want the server error", err)
	}
	sent := fc.written.Len()
	wantCode(t, "next statement", guarded(t, "insert", cn, func() error { _, err := cn.Exec("INSERT INTO t VALUES (1)", nil); return err }), "25P02")
	if fc.written.Len() != sent {
		t.Fatal("a refused statement went to the server")
	}
	wantCode(t, "Commit", guarded(t, "commit", cn, tx.Commit), "40000")
	if cn.isInTransaction() || cn.bad {
		t.Fatalf("after Commit: in transaction=%v bad=%v", cn.isInTransaction(), cn.bad)
	}
}

// Rule F: bad bytes in a row close the connection; the next query gets a
// clear closed error and sends nothing.
func TestBadRowBytesCloseTheConnection152(t *testing.T) {
	bad := wireFrame('D', append([]byte{0x80}, be32(1<<20)...)) // value longer than the body
	cn, fc := scriptedConn(wirePortal(), wireRowDesc("A"), bad, wireTag("SELECT"), wireReady(), wireSelect("A", "47"), wireReady())
	err := guarded(t, "bad row", cn, func() error {
		r, err := cn.Query("SELECT a", nil)
		if err != nil {
			return err
		}
		return r.Next(make([]driver.Value, 1))
	})
	wantProtocolError(t, "bad row", cn, err)
	sent := fc.written.Len()
	if _, err := cn.Query("SELECT 47", nil); err != driver.ErrBadConn {
		t.Fatalf("next query: err = %v, want driver.ErrBadConn", err)
	}
	if fc.written.Len() != sent {
		t.Fatal("a query went out on a closed connection")
	}
}

// A value that does not decode is an error for that row; the frame was read
// whole, so Close reads to 'Z' and the next query gets its own answer.
func TestDecodeErrorKeepsTheStreamInStep152(t *testing.T) {
	cn, _ := scriptedConn(wirePortal(), wireRowDesc("A"), wireDataRow("x1"), wireDataRow("2"), wireTag("SELECT"), wireReady(),
		wireSelect("A", "48"), wireReady())
	var nextErr, closeErr error
	if err := guarded(t, "decode", cn, func() error {
		r, err := cn.Query("SELECT a", nil)
		if err != nil {
			return err
		}
		nextErr = r.Next(make([]driver.Value, 1))
		closeErr = r.Close()
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	if nextErr == nil || closeErr != nil || cn.bad {
		t.Fatalf("decode error: next=%v close=%v bad=%v", nextErr, closeErr, cn.bad)
	}
	if got := queryOne(t, cn, "SELECT 48"); len(got) != 1 || got[0] != "48" {
		t.Fatalf("next statement read %v, want [48]", got)
	}
}

// Rule F: a cancel mid-row. database/sql closes the rows; the server ends
// the cancelled query with 'E' and 'Z'. The next query gets its own answer,
// not the rest of the cancelled one.
func TestCancelMidRowsNextQueryGetsItsOwnAnswer152(t *testing.T) {
	cn, _ := scriptedConn(
		wirePortal(), wireRowDesc("A"), wireDataRow("1"), wireDataRow("2"),
		wireError("ERROR:  Query was cancelled.\n"), wireReady(),
		wireSelect("A", "49"), wireReady())
	if err := guarded(t, "cancel", cn, func() error {
		r, err := cn.Query("SELECT a FROM big", nil)
		if err != nil {
			return err
		}
		if err := r.Next(make([]driver.Value, 1)); err != nil {
			return err
		}
		r.Close() // the cancel error is the answer of the cancelled query
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	if cn.bad {
		t.Fatal("the connection is bad after a drained cancel")
	}
	if got := queryOne(t, cn, "SELECT 49"); len(got) != 1 || got[0] != "49" {
		t.Fatalf("next statement read %v, want [49]", got)
	}
}
