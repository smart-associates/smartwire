package smartwire

// Port rule 10 (CATALOG-AND-LOAD.md section 6): inside Transaction only the
// end of fn commits or rolls back. A statement whose SQL text holds COMMIT,
// END, ROLLBACK or ABORT as a statement is refused, and nothing is sent.

import (
	"context"
	"database/sql"
	"errors"
	"strings"
	"testing"
)

func TestTransactionRefusesTransactionControlSQL_B2(t *testing.T) {
	for _, q := range []string{
		"COMMIT",
		"commit work",
		"END",
		"END TRANSACTION",
		"ROLLBACK",
		"abort",
		"INSERT INTO t VALUES (1); COMMIT",
		"INSERT INTO t VALUES (1);COMMIT;",
		"/* a /* b */ c */ ROLLBACK",
		"-- a note\nCOMMIT",
		// NPS ends a '--' comment at CR: the ';' and the COMMIT are code.
		"SELECT 1 --c\r; COMMIT",
		"SELECT 'x'; END",
		// An unterminated literal: any of the words counts.
		"SELECT 1; COMMIT; SELECT 'x",
	} {
		db, fc := scriptedDB(t, wireTagReady("BEGIN"), wireTagReady("ROLLBACK"))
		err := Transaction(context.Background(), db, nil, func(tx *sql.Tx) error {
			_, err := tx.Exec(q)
			return err
		})
		if !errors.Is(err, ErrTransactionControl) {
			t.Errorf("%q: error %v, want ErrTransactionControl", q, err)
			continue
		}
		// Only BEGIN and the block's own ROLLBACK went out.
		w := sent(fc)
		if strings.Contains(w, "COMMIT") || strings.Contains(w, "INSERT") || strings.Count(w, "ROLLBACK") != 1 {
			t.Errorf("%q: sent %q", q, w)
		}
	}
}

func TestTransactionAllowsTheseWordsOutsideAStatementStart_B2(t *testing.T) {
	for _, q := range []string{
		"SELECT 'COMMIT'",
		`SELECT 1 AS "END"`,
		"-- COMMIT\nSELECT 1",
		"/* ROLLBACK; */ SELECT 1",
		"SELECT committed FROM t",
		"SELECT 1 --; COMMIT\n",
		"CREATE PROCEDURE p() RETURNS INT4 LANGUAGE NZPLSQL AS BEGIN_PROC BEGIN RETURN 1; END; END_PROC",
	} {
		db, fc := scriptedDB(t, wireTagReady("BEGIN"), wireTagReady("SELECT"), wireTagReady("COMMIT"))
		err := Transaction(context.Background(), db, nil, func(tx *sql.Tx) error {
			_, err := tx.Exec(q)
			return err
		})
		if err != nil {
			t.Errorf("%q: %v", q, err)
			continue
		}
		if w := sent(fc); !strings.Contains(w, q) {
			t.Errorf("%q: sent %q", q, w)
		}
	}
	// A procedure body does not hide a COMMIT after END_PROC.
	db, _ := scriptedDB(t, wireTagReady("BEGIN"), wireTagReady("ROLLBACK"))
	err := Transaction(context.Background(), db, nil, func(tx *sql.Tx) error {
		_, err := tx.Exec("CREATE PROCEDURE p() RETURNS INT4 LANGUAGE NZPLSQL AS BEGIN_PROC BEGIN RETURN 1; END; END_PROC; COMMIT")
		return err
	})
	if !errors.Is(err, ErrTransactionControl) {
		t.Fatalf("COMMIT after END_PROC: %v", err)
	}
}

// The mark lives only while fn runs: outside Transaction, and after it,
// COMMIT as SQL text goes to the server as before.
func TestTransactionMarkEndsWithTheBlock_B2(t *testing.T) {
	db, fc := scriptedDB(t, wireTagReady("BEGIN"), wireTagReady("COMMIT"), wireTagReady("COMMIT"))
	if err := Transaction(context.Background(), db, nil, func(*sql.Tx) error { return nil }); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec("COMMIT"); err != nil {
		t.Fatalf("COMMIT after the block: %v", err)
	}
	if w := sent(fc); strings.Count(w, "COMMIT") != 2 {
		t.Fatalf("sent %q", w)
	}
}
