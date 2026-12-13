package smartwire

// Review 2 of PR #1113: the CANCEL CLEANUP RULE with a real ctx cancel.
// The ctx ends while the server runs the INSERT of a load. The driver
// sends the cancel request; the server then sends the log frame of a bad
// row, the error 57014 and 'Z'. The driver must read on to 'Z', write the
// log into the work directory (it must still be there), keep the
// connection usable, and remove the work directory only after the drain.

import (
	"context"
	"database/sql"
	"errors"
	"io"
	"net"
	"os"
	"strings"
	"testing"
	"time"
)

func TestLoadCtxCancelMidInsertDrainsThenCleansUp_B2R2(t *testing.T) {
	elog.Initialize("OFF", "", "")
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_CAN", "TABLE", fakeDef{"I", "INTEGER"})
	f.failAfterLog = "Query was cancelled."
	f.holdInsert = true

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	workDir := ""
	dirAtCancel := make(chan bool, 1)
	f.onHold = func(logDir string) {
		workDir = logDir
		cancel() // the ctx ends while the server runs the INSERT
	}
	cancelReq := make(chan []byte, 1)
	cn := &conn{c: f, opts: values{}, haveCancelKey: true, processID: 7, secretKey: 9}
	cn.dialer = pipeDialer{serve: func(c net.Conn) {
		defer c.Close()
		b := make([]byte, 16)
		if _, err := io.ReadFull(c, b); err != nil {
			b = nil
		}
		cancelReq <- b
		// The server applies the cancel: the work directory must still
		// be there when the answer comes.
		_, err := os.Stat(workDir)
		dirAtCancel <- err == nil
		f.release()
	}}
	db := sql.OpenDB(fakeConnector{cn})
	db.SetMaxOpenConns(1)
	defer db.Close()
	c, err := db.Conn(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()

	done := make(chan error, 1)
	go func() {
		_, err := LoadRows(ctx, c, "ICX_CAN", [][]any{{1}, {"x"}, {3}}, &LoadOptions{MaxErrors: 5})
		done <- err
	}()
	select {
	case err = <-done:
	case <-time.After(20 * time.Second):
		t.Fatal("the load did not end within 20 s after the cancel")
	}

	select {
	case b := <-cancelReq:
		if len(b) != 16 {
			t.Fatalf("cancel request %x", b)
		}
	default:
		t.Fatal("no cancel request reached the server")
	}
	if ok := <-dirAtCancel; !ok {
		t.Fatal("the work directory was gone before the server answered the cancel")
	}
	// The server error keeps its SQLSTATE, and the bad row of the log
	// that came during the drain is named.
	var pe *Error
	if !errors.As(err, &pe) || pe.SQLState() != "57014" {
		t.Fatalf("err %v, want SQLSTATE 57014", err)
	}
	if !strings.Contains(err.Error(), "row 2") {
		t.Fatalf("err %v does not name the logged bad row: the log was not written into the work directory", err)
	}
	if workDir == "" {
		t.Fatal("the fake saw no log directory")
	}
	if _, serr := os.Stat(workDir); !os.IsNotExist(serr) {
		t.Fatalf("the work directory %q is left after the load: %v", workDir, serr)
	}
	// The connection stays good: the drain reached 'Z', and the load's own
	// transaction was rolled back.
	var bad, inTx bool
	if err := c.Raw(func(dc any) error {
		bad, inTx = dc.(*conn).bad, dc.(*conn).isInTransaction()
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	if bad || inTx {
		t.Fatalf("after the cancel: bad=%v inTx=%v", bad, inTx)
	}
	var schema string
	if err := c.QueryRowContext(context.Background(), "SELECT CURRENT_SCHEMA").Scan(&schema); err != nil || schema != "ADMIN" {
		t.Fatalf("query on the same connection: %v %q", err, schema)
	}
	if w := f.sentWords(); w[len(w)-2] != "rollback" {
		t.Fatalf("sent %v: want the load's ROLLBACK after the INSERT", w)
	}
}
