package smartwire

// Offline tests for #250: a COMMIT that the server answers with the tag
// ROLLBACK is an error with SQLSTATE 40000, for Tx.Commit and for COMMIT,
// COMMIT WORK and END as SQL text. A connection lost during COMMIT gives the
// I/O error, never "rolled back". Scripted server bytes; no appliance.

import (
	"context"
	"database/sql/driver"
	"errors"
	"io"
	"strings"
	"testing"
)

func wantRolledBack250(t *testing.T, what string, err error) {
	t.Helper()
	wantCode(t, what, err, "40000")
	if !strings.Contains(err.Error(), "rolled back, not committed") {
		t.Fatalf("%s: error %q does not say \"rolled back, not committed\"", what, err)
	}
}

// Tx.Commit answered with ROLLBACK: before the fix, a generic "unexpected
// command tag" error that marked the connection bad.
func TestCommitAnsweredWithRollback250(t *testing.T) {
	cn, _ := scriptedConn(
		wireTagReady("BEGIN"),
		wireTagReady("ROLLBACK"), // the answer to Commit
		wireSelect("A", "1"), wireReady())
	var tx driver.Tx
	if err := guarded(t, "begin", cn, func() (err error) { tx, err = cn.Begin(); return }); err != nil {
		t.Fatal(err)
	}
	wantRolledBack250(t, "Tx.Commit", guarded(t, "commit", cn, tx.Commit))
	if cn.isInTransaction() || cn.bad {
		t.Fatalf("after the refused commit: in transaction=%v bad=%v", cn.isInTransaction(), cn.bad)
	}
	// The connection stays usable: the server is idle.
	if got := queryOne(t, cn, "SELECT 1"); len(got) != 1 || got[0] != "1" {
		t.Fatalf("SELECT 1 after the commit: %v", got)
	}
}

// COMMIT, COMMIT WORK and END as SQL text, with Exec and with Query. Before
// the fix, the driver returned success: the application believed that the
// transaction committed.
func TestCommitTextAnsweredWithRollback250(t *testing.T) {
	for _, q := range []string{"COMMIT", "commit work", "  END", "end transaction;", "/* c */ COMMIT"} {
		for _, api := range []string{"Exec", "Query"} {
			cn, _ := scriptedConn(
				wireTagReady("BEGIN"),
				wireTagReady("ROLLBACK"),
				wireTagReady("BEGIN"),
				wireTagReady("COMMIT"))
			run := func(sql string) error {
				return guarded(t, sql, cn, func() error {
					if api == "Exec" {
						_, err := cn.Exec(sql, nil)
						return err
					}
					r, err := cn.QueryContext(context.Background(), sql, nil)
					if err != nil {
						return err
					}
					for {
						if e := r.Next(make([]driver.Value, len(r.Columns()))); e == io.EOF {
							break
						} else if e != nil {
							return e
						}
					}
					return r.Close()
				})
			}
			if err := run("BEGIN"); err != nil {
				t.Fatal(err)
			}
			wantRolledBack250(t, api+" "+q, run(q))
			if cn.isInTransaction() || cn.bad {
				t.Fatalf("%s %q: in transaction=%v bad=%v", api, q, cn.isInTransaction(), cn.bad)
			}
			// A COMMIT answered with COMMIT is a success.
			if err := run("BEGIN"); err != nil {
				t.Fatal(err)
			}
			if err := run(q); err != nil {
				t.Fatalf("%s %q answered with COMMIT: %v", api, q, err)
			}
		}
	}
}

// Only the answer to the COMMIT counts: COMMIT; ROLLBACK in one text, and a
// plain ROLLBACK, are no error.
func TestRollbackTagOfOtherStatementsIsNoError250(t *testing.T) {
	cn, _ := scriptedConn(
		wireTag("COMMIT"), wireTag("ROLLBACK"), wireReady(),
		wireTagReady("ROLLBACK"))
	for _, q := range []string{"COMMIT; ROLLBACK", "ROLLBACK"} {
		if err := guarded(t, q, cn, func() error { _, err := cn.Exec(q, nil); return err }); err != nil {
			t.Fatalf("%s: %v", q, err)
		}
	}
}

// END in a transaction that the driver knows failed is a COMMIT: the driver
// sends ROLLBACK and returns 40000, as for COMMIT (#152). Before the fix it
// returned 25P02 and left the transaction open.
func TestEndInFailedTransaction250(t *testing.T) {
	cn, fc := scriptedConn(
		wireTagReady("BEGIN"),
		wireError("ERROR:  Divide by 0\n"), wireReady(),
		wireTagReady("ROLLBACK"))
	exec := func(q string) error {
		return guarded(t, q, cn, func() error { _, err := cn.Exec(q, nil); return err })
	}
	if err := exec("BEGIN"); err != nil {
		t.Fatal(err)
	}
	if err := exec("SELECT 1/0"); err == nil {
		t.Fatal("SELECT 1/0: no error")
	}
	sent := fc.written.Len()
	wantCode(t, "END", exec("END"), "40000")
	if tail := string(fc.written.Bytes()[sent:]); !strings.Contains(tail, "ROLLBACK") || strings.Contains(tail, "END") {
		t.Fatalf("END of a failed transaction sent %q", tail)
	}
	if cn.isInTransaction() {
		t.Fatal("still in a transaction after END")
	}
}

// The server closes the socket after it reads COMMIT. The outcome is not
// known, so the error must not claim "rolled back" or SQLSTATE 40000, and
// the connection is bad. (The behaviour was correct before #250; this test
// keeps it.)
func TestCommitLostConnectionIsNotRolledBack250(t *testing.T) {
	for _, api := range []string{"Tx.Commit", "Exec COMMIT"} {
		cn, _ := scriptedConn(wireTagReady("BEGIN")) // then EOF
		var tx driver.Tx
		if err := guarded(t, "begin", cn, func() (err error) { tx, err = cn.Begin(); return }); err != nil {
			t.Fatal(err)
		}
		err := guarded(t, api, cn, func() error {
			if api == "Tx.Commit" {
				return tx.Commit()
			}
			_, err := cn.Exec("COMMIT", nil)
			return err
		})
		if err == nil {
			t.Fatalf("%s on a lost connection: no error", api)
		}
		var pe *Error
		if strings.Contains(strings.ToLower(err.Error()), "rolled back") || (errors.As(err, &pe) && pe.Code == "40000") {
			t.Fatalf("%s on a lost connection claims a rollback: %v", api, err)
		}
		if !cn.bad {
			t.Fatalf("%s on a lost connection: the connection is not bad (err %v)", api, err)
		}
	}
}
