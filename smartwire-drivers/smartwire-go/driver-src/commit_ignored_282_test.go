package smartwire

// Offline tests for #282: NPS answers the COMMIT of a transaction that it
// aborted with the tag COMMIT and the notice "transaction is aborted, COMMIT
// ignored; now accepting queries" (live, NPS 7.2 and 11.2). The server rolled
// back, so the driver must return 40000 "rolled back, not committed".

import (
	"context"
	"database/sql/driver"
	"io"
	"strings"
	"testing"
)

const commitIgnored282 = "transaction is aborted, COMMIT ignored; now accepting queries"

func wantCommitIgnored282(t *testing.T, what string, err error, notice string) {
	t.Helper()
	wantRolledBack250(t, what, err)
	if !strings.Contains(err.Error(), notice) {
		t.Fatalf("%s: error %q does not keep the notice text %q", what, err, notice)
	}
}

func TestTxCommitWithCommitIgnoredNotice282(t *testing.T) {
	for _, notice := range []string{commitIgnored282, "NOTICE:  " + commitIgnored282, "notice: transaction is aborted, commit IGNORED"} {
		cn, _ := scriptedConn(
			wireTagReady("BEGIN"),
			wireNotice(notice+"\n"), wireTag("COMMIT"), wireReady(),
			wireSelect("A", "1"), wireReady())
		var tx driver.Tx
		if err := guarded(t, "begin", cn, func() (err error) { tx, err = cn.Begin(); return }); err != nil {
			t.Fatal(err)
		}
		wantCommitIgnored282(t, "Tx.Commit", guarded(t, "commit", cn, tx.Commit), notice)
		if cn.isInTransaction() || cn.bad {
			t.Fatalf("after the refused commit: in transaction=%v bad=%v", cn.isInTransaction(), cn.bad)
		}
		// The notice stays available to the caller.
		if n := cn.Notices(); len(n) != 1 || n[0] != notice {
			t.Fatalf("notices = %q, want the server notice", n)
		}
		if got := queryOne(t, cn, "SELECT 1"); len(got) != 1 || got[0] != "1" {
			t.Fatalf("SELECT 1 after the commit: %v", got)
		}
	}
}

func TestCommitTextWithCommitIgnoredNotice282(t *testing.T) {
	for _, q := range []string{"COMMIT", "commit work", "END"} {
		for _, api := range []string{"Exec", "Query"} {
			cn, _ := scriptedConn(
				wireTagReady("BEGIN"),
				wireNotice(commitIgnored282), wireTag("COMMIT"), wireReady())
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
			wantCommitIgnored282(t, api+" "+q, run(q), commitIgnored282)
			if cn.isInTransaction() || cn.bad {
				t.Fatalf("%s %q: in transaction=%v bad=%v", api, q, cn.isInTransaction(), cn.bad)
			}
		}
	}
}

// Multi-statement text: each COMMIT gets its own check, with the notices of
// its own statement only.
func TestCommitIgnoredPerStatement282(t *testing.T) {
	// The second COMMIT carries the notice: an error.
	cn, _ := scriptedConn(
		wireTag("COMMIT"), wireTag("BEGIN"), wireTag("INSERT 0 1"),
		wireNotice(commitIgnored282), wireTag("COMMIT"), wireReady())
	err := guarded(t, "multi", cn, func() error {
		_, err := cn.Exec("COMMIT; BEGIN; INSERT INTO t VALUES (1); COMMIT", nil)
		return err
	})
	wantCommitIgnored282(t, "the second COMMIT", err, commitIgnored282)

	// The notice belongs to a statement that is not a COMMIT, and a COMMIT
	// with another notice: no error.
	cn, _ = scriptedConn(
		wireNotice(commitIgnored282), wireTag("SELECT"),
		wireNotice("NOTICE:  something else"), wireTag("COMMIT"), wireReady())
	if err := guarded(t, "other", cn, func() error {
		_, err := cn.Exec("SELECT 1; COMMIT", nil)
		return err
	}); err != nil {
		t.Fatalf("a notice of another statement made the COMMIT fail: %v", err)
	}
}
