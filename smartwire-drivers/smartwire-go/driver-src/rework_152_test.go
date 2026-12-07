package smartwire

// Offline tests for the review findings on PR #170 (GH #152). No appliance.

import (
	"context"
	"database/sql/driver"
	"errors"
	"io"
	"net"
	"os"
	"strings"
	"testing"
	"time"
)

// HIGH 1: Commit and Rollback of failed and healthy transactions return with
// a cancellable BeginTx context. Commit of a failed transaction ran the
// watchCancel finish twice, and the second call blocked forever.
func TestTxEndWithCancellableContextReturns152(t *testing.T) {
	for _, tc := range []struct {
		name   string
		failed bool
		commit bool
		script [][]byte
	}{
		{"failed commit", true, true, [][]byte{wireError("ERROR:  Divide by 0\n"), wireReady(), wireTagReady("ROLLBACK")}},
		{"failed rollback", true, false, [][]byte{wireError("ERROR:  Divide by 0\n"), wireReady(), wireTagReady("ROLLBACK")}},
		{"healthy commit", false, true, [][]byte{wireTagReady("INSERT 0 1"), wireTagReady("COMMIT")}},
		{"healthy rollback", false, false, [][]byte{wireTagReady("INSERT 0 1"), wireTagReady("ROLLBACK")}},
	} {
		for _, kind := range []string{"WithCancel", "WithTimeout"} {
			t.Run(tc.name+" "+kind, func(t *testing.T) {
				parts := append([][]byte{wireTagReady("BEGIN")}, tc.script...)
				cn, _ := scriptedConn(parts...)
				cn.dialer, cn.opts = refuseDialer{}, values{}
				var ctx context.Context
				var cancel context.CancelFunc
				if kind == "WithCancel" {
					ctx, cancel = context.WithCancel(context.Background())
				} else {
					ctx, cancel = context.WithTimeout(context.Background(), time.Minute)
				}
				defer cancel()
				var tx driver.Tx
				if err := guarded(t, "begin", cn, func() (err error) { tx, err = cn.BeginTx(ctx, driver.TxOptions{}); return }); err != nil {
					t.Fatal(err)
				}
				q := "INSERT INTO t VALUES (1)"
				if tc.failed {
					q = "SELECT 1/0"
				}
				guarded(t, "stmt", cn, func() error { _, err := cn.ExecContext(ctx, q, nil); return err })
				var err error
				if tc.commit {
					err = guarded(t, "commit", cn, tx.Commit)
				} else {
					err = guarded(t, "rollback", cn, tx.Rollback)
				}
				switch {
				case tc.failed && tc.commit:
					wantCode(t, "Commit", err, "40000")
				case err != nil:
					t.Fatalf("end: %v", err)
				}
				if cn.isInTransaction() || cn.bad {
					t.Fatalf("after the end: in transaction=%v bad=%v", cn.isInTransaction(), cn.bad)
				}
				if cn.txnFinish != nil {
					t.Fatal("txnFinish not cleared")
				}
			})
		}
	}
}

// MEDIUM 2: a statement while rows are open is refused before anything is
// sent; the open rows stay readable.
func TestStatementWhileRowsOpenIsRefused152(t *testing.T) {
	cn, fc := scriptedConn(wirePortal(), wireRowDesc("A"), wireDataRow("1"), wireDataRow("2"), wireTag("SELECT"), wireReady(),
		wireSelect("A", "3"), wireReady())
	var rows driver.Rows
	if err := guarded(t, "query", cn, func() (err error) { rows, err = cn.Query("SELECT a", nil); return }); err != nil {
		t.Fatal(err)
	}
	dest := make([]driver.Value, 1)
	if err := rows.Next(dest); err != nil {
		t.Fatal(err)
	}
	sent := fc.written.Len()
	err := guarded(t, "exec", cn, func() error { _, err := cn.Exec("SELECT 9", nil); return err })
	if err == nil || !strings.Contains(err.Error(), "busy") {
		t.Fatalf("statement with open rows: err = %v, want a busy error", err)
	}
	if fc.written.Len() != sent {
		t.Fatal("the refused statement was sent")
	}
	if err := rows.Next(dest); err != nil || dest[0] != int64(2) {
		t.Fatalf("open rows after the refusal: %v %v", dest[0], err)
	}
	if err := rows.Next(dest); err != io.EOF {
		t.Fatalf("end of rows: %v", err)
	}
	rows.Close()
	if got := queryOne(t, cn, "SELECT 3"); len(got) != 1 || got[0] != "3" {
		t.Fatalf("after Close: %v", got)
	}
}

// LOW 3: Begin on a connection that is already in a transaction (BEGIN as
// SQL text) returns the error, not a Tx on a bad connection.
func TestBeginInsideSQLTransactionIsAnError152(t *testing.T) {
	cn, _ := scriptedConn(wireTagReady("BEGIN"), wireNotice("NOTICE:  BEGIN: already a transaction in progress\n"), wireTagReady("BEGIN"))
	if err := guarded(t, "begin text", cn, func() error { _, err := cn.Exec("BEGIN", nil); return err }); err != nil {
		t.Fatal(err)
	}
	var tx driver.Tx
	err := guarded(t, "Begin", cn, func() (err error) { tx, err = cn.Begin(); return })
	if err == nil || tx != nil {
		t.Fatalf("Begin inside a transaction: tx=%v err=%v, want an error", tx, err)
	}
}

// LOW 4: in a failed transaction, COMMIT followed by more SQL sends ROLLBACK
// only and says that the rest was not run.
func TestCommitWithMoreSQLInFailedTxSaysTheRestDidNotRun152(t *testing.T) {
	cn, fc := scriptedConn(wireTagReady("BEGIN"), wireError("ERROR:  Divide by 0\n"), wireReady(), wireTagReady("ROLLBACK"))
	exec := func(q string) error {
		return guarded(t, q, cn, func() error { _, err := cn.Exec(q, nil); return err })
	}
	exec("BEGIN")
	exec("SELECT 1/0")
	sent := fc.written.Len()
	err := exec("COMMIT; INSERT INTO t VALUES (1)")
	wantCode(t, "COMMIT; INSERT", err, "40000")
	if !strings.Contains(err.Error(), "not run") {
		t.Fatalf("error %q does not say that the rest was not run", err)
	}
	if tail := fc.written.String()[sent:]; strings.Contains(tail, "INSERT") || !strings.Contains(tail, "ROLLBACK") {
		t.Fatalf("sent %q", tail)
	}
	if firstKeyword("COMMIT WORK ; -- done\n") != "COMMIT" || hasMoreSQLAfterCommit("COMMIT WORK ; -- done\n") {
		t.Fatal("a plain COMMIT WORK reads as more SQL")
	}
}

// LOW 5: an error after a cancelled context wraps the context error.
func TestCancelledContextErrorWrapsCtxErr152(t *testing.T) {
	elog.Initialize("OFF", "", "")
	saved := cancelDrainTimeout
	cancelDrainTimeout = 50 * time.Millisecond
	defer func() { cancelDrainTimeout = saved }()
	cli, srv := net.Pipe()
	defer srv.Close()
	go func() {
		buf := make([]byte, 4096)
		for {
			if _, err := srv.Read(buf); err != nil {
				return
			}
		}
	}()
	cn := &conn{c: cli, dialer: refuseDialer{}, opts: values{}}
	ctx, cancel := context.WithCancel(context.Background())
	go func() { time.Sleep(50 * time.Millisecond); cancel() }()
	_, err := cn.ExecContext(ctx, "SELECT long_running()", nil)
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("Exec after cancel: err = %v, want it to wrap context.Canceled", err)
	}
	if !cn.bad {
		t.Fatal("connection not closed after the interrupted statement")
	}
}

// LOW 6: an unknown EXTAB status during an unload is an error that marks the
// connection bad, not a nil return.
func TestUnloadUnknownStatusIsAnError152(t *testing.T) {
	elog.Initialize("OFF", "", "")
	f, err := openTempSink(t)
	if err != nil {
		t.Fatal(err)
	}
	var in []byte
	in = append(in, 0, 0, 0, 0) // pad
	in = append(in, be32(99)...)
	cn := &conn{c: newFeedConn(in)}
	err = guarded(t, "unknown status", cn, func() error { return cn.receiveAndWriteDatatoExternal("", f) })
	if err == nil || !cn.bad {
		t.Fatalf("unknown EXTAB status: err=%v bad=%v", err, cn.bad)
	}
}

// LOW 7: each guard fires.

// An 'x' (external-table parser abort) closes the connection.
func TestParserAbortClosesTheConnection152(t *testing.T) {
	cn, _ := scriptedConn([]byte{'x', 0, 0, 0, 1, 0, 0, 0, 0})
	err := guarded(t, "x", cn, func() error { _, err := cn.Exec("SELECT * FROM EXTERNAL 'f'", nil); return err })
	if err == nil || !cn.bad {
		t.Fatalf("'x' abort: err=%v bad=%v", err, cn.bad)
	}
}

// startStatement: when the drain of an earlier response breaks the
// connection, the new statement is not sent.
func TestNoSendAfterAFailedDrain152(t *testing.T) {
	cn, fc := scriptedConn([]byte{'Q', 0, 0, 0, 1}) // an unknown message
	cn.respOpen = true
	err := guarded(t, "exec", cn, func() error { _, err := cn.Exec("SELECT 1", nil); return err })
	if err == nil || fc.written.Len() != 0 {
		t.Fatalf("after a failed drain: err=%v sent %q", err, fc.written.String())
	}
}

// watchCancel: a context that ends while a statement's answer is not read
// to 'Z' closes the connection, even when no read failed.
func TestCancelFinishMarksTheConnectionBad152(t *testing.T) {
	elog.Initialize("OFF", "", "")
	cli, srv := net.Pipe()
	defer srv.Close()
	// A statement is running: its answer is not read to 'Z'.
	cn := &conn{c: cli, dialer: refuseDialer{}, opts: values{}, txnStatus: txnStatusIdleInTransaction, respOpen: true}
	ctx, cancel := context.WithCancel(context.Background())
	finish := cn.watchCancel(ctx)
	cancel()
	time.Sleep(200 * time.Millisecond) // the watcher fires
	finish()
	if !cn.bad || cn.isInTransaction() {
		t.Fatalf("after the cancel: bad=%v in transaction=%v", cn.bad, cn.isInTransaction())
	}
}

// Ping in a failed transaction reports a live connection and sends nothing.
func TestPingInFailedTransaction152(t *testing.T) {
	elog.Initialize("OFF", "", "")
	rc := &recordConn{}
	cn := &conn{c: rc, txnStatus: txnStatusInFailedTransaction}
	if err := cn.Ping(context.Background()); err != nil {
		t.Fatalf("Ping: %v", err)
	}
	if rc.written.Len() != 0 {
		t.Fatalf("Ping sent %q", rc.written.String())
	}
}

func openTempSink(t *testing.T) (*os.File, error) {
	t.Helper()
	return os.CreateTemp(t.TempDir(), "unload")
}
