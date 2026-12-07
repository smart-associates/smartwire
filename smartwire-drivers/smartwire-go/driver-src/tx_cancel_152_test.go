package smartwire

import (
	"context"
	"database/sql/driver"
	"errors"
	"net"
	"testing"
	"time"
)

type refuseDialer struct{}

func (refuseDialer) Dial(string, string) (net.Conn, error) { return nil, errors.New("no dial offline") }
func (refuseDialer) DialTimeout(string, string, time.Duration) (net.Conn, error) {
	return nil, errors.New("no dial offline")
}

// GH #152, coordinator rule F: a context cancel while the server still
// streams rows. The server here never ends the answer, as NPS when the cancel
// request does not reach it. Close must return at once, the connection must
// be closed with no transaction state, and the next query must get a clear
// closed error, never the rest of this answer.
func TestContextCancelMidRowsClosesTheConnection152(t *testing.T) {
	elog.Initialize("OFF", "", "")
	saved := cancelDrainTimeout
	cancelDrainTimeout = 100 * time.Millisecond // rule F2: bounded drain, then close
	defer func() { cancelDrainTimeout = saved }()
	cli, srv := net.Pipe()
	defer srv.Close()
	go func() {
		buf := make([]byte, 4096)
		srv.Read(buf) // the query
		srv.Write(wireJoin(wirePortal(), wireRowDesc("A"), wireDataRow("1"), wireDataRow("2")))
		for { // the rest of the answer never comes
			if _, err := srv.Read(buf); err != nil {
				return
			}
		}
	}()
	cn := &conn{c: cli, dialer: refuseDialer{}, opts: values{}, txnStatus: txnStatusIdleInTransaction}
	ctx, cancel := context.WithCancel(context.Background())
	r, err := cn.QueryContext(ctx, "SELECT a FROM big", nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := r.Next(make([]driver.Value, 1)); err != nil {
		t.Fatal(err)
	}
	cancel()
	done := make(chan error, 1)
	go func() {
		r.Next(make([]driver.Value, 1)) // a row that is already on the wire may arrive
		done <- r.Close()
	}()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("rows.Close hung after the cancel")
	}
	if !cn.bad || cn.isInTransaction() {
		t.Fatalf("after the cancel: bad=%v in transaction=%v", cn.bad, cn.isInTransaction())
	}
	if _, err := cn.Query("SELECT 2", nil); err != driver.ErrBadConn {
		t.Fatalf("next query: %v, want driver.ErrBadConn", err)
	}
}
