package smartwire

// Offline test for #741: a connection that dies (reset or EOF) during a
// statement must close at once. No answer can come on a dead socket, so the
// cancel and the drain of #188 only hold the pool slot for the drain timeout.

import (
	"database/sql/driver"
	"net"
	"sync/atomic"
	"testing"
	"time"
)

func TestCloseAfterResetMidQueryDoesNotDrain741(t *testing.T) {
	elog.Initialize("OFF", "", "")
	var dials atomic.Int32
	d := pipeDialer{serve: func(c net.Conn) { dials.Add(1); c.Close() }}
	cli, srv := net.Pipe()
	go func() {
		buf := make([]byte, 4096)
		srv.Read(buf)
		srv.Write(wireJoin(wirePortal(), wireRowDesc("A"), wireDataRow("1")))
		srv.Close() // the reset: the 'Z' never comes
	}()
	cn := &conn{c: cli, dialer: d, opts: values{}, processID: 7, secretKey: 8, haveCancelKey: true}
	r, err := cn.Query("CALL long_proc()", nil)
	if err != nil {
		t.Fatal(err)
	}
	dest := make([]driver.Value, 1)
	if err := r.Next(dest); err != nil {
		t.Fatal(err)
	}
	if err := r.Next(dest); err == nil {
		t.Fatal("Next after the reset: no error")
	}
	if !cn.bad {
		t.Fatal("the connection is not marked bad after the reset")
	}
	start := time.Now()
	cn.Close()
	if el := time.Since(start); el > time.Second {
		t.Fatalf("Close after the reset took %v; it waited for a drain on a dead socket", el)
	}
	if n := dials.Load(); n != 0 {
		t.Fatalf("Close sent %d cancel requests on a dead connection", n)
	}
}
