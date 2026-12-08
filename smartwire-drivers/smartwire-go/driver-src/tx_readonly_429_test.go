package smartwire

// Offline tests for #429: BeginTx with ReadOnly must make the transaction
// read-only with SET TRANSACTION READ ONLY after BEGIN, because NPS has no
// BEGIN READ ONLY. If the server refuses, BeginTx must fail and end the
// transaction. Scripted server bytes; no appliance.

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"strings"
	"testing"
)

func TestBeginTxReadOnlySendsSetTransaction429(t *testing.T) {
	cn, fc := scriptedConn(wireTagReady("BEGIN"), wireTagReady("SET VARIABLE"))
	err := guarded(t, "begintx", cn, func() error {
		_, err := cn.BeginTx(context.Background(), driver.TxOptions{ReadOnly: true})
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	w := fc.written.String()
	b, ro := strings.Index(w, "BEGIN"), strings.Index(w, "SET TRANSACTION READ ONLY")
	if b < 0 || ro < b {
		t.Fatalf("want BEGIN then SET TRANSACTION READ ONLY on the wire, got %q", w)
	}
	if strings.Contains(w, "BEGIN ") || strings.Contains(w, "ISOLATION") {
		t.Fatalf("BEGIN must carry no mode on NPS: %q", w)
	}
}

func TestBeginTxReadWriteSendsOnlyBegin429(t *testing.T) {
	for _, lvl := range []sql.IsolationLevel{sql.LevelDefault, sql.LevelReadCommitted, sql.LevelSerializable} {
		cn, fc := scriptedConn(wireTagReady("BEGIN"))
		err := guarded(t, "begintx", cn, func() error {
			_, err := cn.BeginTx(context.Background(), driver.TxOptions{Isolation: driver.IsolationLevel(lvl)})
			return err
		})
		if err != nil {
			t.Fatal(err)
		}
		if w := fc.written.String(); strings.Contains(w, "READ ONLY") {
			t.Fatalf("level %v: a read-write transaction sent READ ONLY: %q", lvl, w)
		}
	}
}

func TestBeginTxReadOnlyRefusedEndsTransaction429(t *testing.T) {
	cn, fc := scriptedConn(
		wireTagReady("BEGIN"),
		wireJoin(wireError("ERROR:  refused\n"), wireReady()),
		wireTagReady("ROLLBACK"))
	err := guarded(t, "begintx", cn, func() error {
		_, err := cn.BeginTx(context.Background(), driver.TxOptions{ReadOnly: true})
		return err
	})
	if err == nil {
		t.Fatal("BeginTx returned a transaction although SET TRANSACTION READ ONLY failed")
	}
	if !strings.Contains(fc.written.String(), "ROLLBACK") {
		t.Fatalf("the driver did not end the refused transaction: %q", fc.written.String())
	}
	if cn.isInTransaction() {
		t.Fatal("connection still in a transaction after the refused BeginTx")
	}
}
