package smartwire

// Offline tests for #292: a failed local-file load sends the fixed 12-byte
// EXTAB_ERROR frame, reads the rest of the answer ('x', 'e', 'E', 'Z'), keeps
// the connection, and reports the local reason with the server text.

import (
	"bytes"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

// serverAfterFailedLoad is what NPS sends after the 12-byte frame: 'x' with
// its 4 bytes, the log-file exchange 'e', 'E' and 'Z'.
func serverAfterFailedLoad() []byte {
	var e bytes.Buffer
	e.WriteByte('e')
	e.Write(make([]byte, 4)) // marker
	e.Write(be32(5))         // log directory length, with the NUL
	e.WriteString("/tmp\x00")
	e.WriteString("f\x00") // the file name ends with a NUL
	e.Write(be32(0))       // log type: unknown, so the stream is drained
	e.Write(be32(0))       // the end of the log stream
	return wireJoin(
		[]byte{'x', 0, 0, 0, 1, 0, 0, 0, 0},
		e.Bytes(),
		wireError("Transaction rolled back by client"),
		wireReady())
}

func loadRequest(name string) []byte {
	return append([]byte{'l', 0, 0, 0, 1}, loadScript(name).Bytes()...)
}

func TestFailedLoadKeepsTheConnection292(t *testing.T) {
	elog.Initialize("OFF", "", "")
	missing := filepath.Join(t.TempDir(), "missing.dat")
	cn, fc := scriptedConn(
		wirePortal(),
		loadRequest(missing),
		serverAfterFailedLoad(),
		wirePortal(), wireRowDesc("A"), wireDataRow("1"), wireTag("SELECT"), wireReady(),
	)
	_, _, err := cn.simpleExec("insert into t select * from external 'x'")
	if err == nil {
		t.Fatal("a failed load gave no error")
	}
	for _, want := range []string{"no such file", missing, "Transaction rolled back by client"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("error %q lacks %q", err, want)
		}
	}
	if cn.bad {
		t.Fatal("the connection is bad: a failed load must keep it")
	}
	// The frame holds no path and no errno text (#51).
	want := append([]byte{0, 0, 0, 1}, extabErrorFrame...)
	if w := fc.written.Bytes(); !bytes.Contains(w, want) || bytes.Contains(w, []byte(missing)) {
		t.Fatalf("wrote % x", w)
	}
	// A kept connection never reports an old load reason.
	if _, _, err := cn.simpleExec("select 1"); err != nil {
		t.Fatalf("the next statement failed with the old load reason: %v", err)
	}
}

// 'x' without 'E' is still an error, never a success.
func TestAbortWithoutErrorIsAnError292(t *testing.T) {
	cn, _ := scriptedConn(wirePortal(), []byte{'x', 0, 0, 0, 1, 0, 0, 0, 0}, wireReady())
	if _, _, err := cn.simpleExec("select 1"); err == nil {
		t.Fatal("an 'x' abort followed by 'Z' reported success")
	}
	if cn.bad {
		t.Fatal("the connection is bad after an abort")
	}
}

// A read error in the middle of the file fails the load: before, it ended
// the load like the end of the file and the server stored a part of the data.
func TestReadErrorFailsTheLoad292(t *testing.T) {
	elog.Initialize("OFF", "", "")
	dir := t.TempDir() // a directory opens, and its read fails with EISDIR
	cn, fc := scriptedConn(wirePortal(), loadRequest(dir), serverAfterFailedLoad())
	_, _, err := cn.simpleExec("select 1")
	if err == nil || !strings.Contains(err.Error(), "reading") {
		t.Fatalf("error %v", err)
	}
	if bytes.Contains(fc.written.Bytes(), []byte{0, 0, 0, EXTAB_SOCK_DONE}) {
		t.Fatalf("DONE sent for a failed read: % x", fc.written.Bytes())
	}
}

// A server that never answers: the guard sends a cancel at half and one at
// the full drain deadline, then closes. The error names the local reason.
func TestLoadGuardCancelsTwiceThenCloses292(t *testing.T) {
	elog.Initialize("OFF", "", "")
	saved := cancelDrainTimeout
	cancelDrainTimeout = 600 * time.Millisecond
	defer func() { cancelDrainTimeout = saved }()
	var mu sync.Mutex
	cancels := 0
	d := pipeDialer{serve: func(c net.Conn) {
		defer c.Close()
		io.ReadFull(c, make([]byte, 16))
		mu.Lock()
		cancels++
		mu.Unlock()
	}}
	missing := filepath.Join(t.TempDir(), "missing.dat")
	cli, srv := net.Pipe()
	go func() {
		srv.Read(make([]byte, 4096)) // the query
		// The client writes while the server still writes: write apart.
		go func() { srv.Write(wirePortal()); srv.Write(loadRequest(missing)) }()
		io.ReadFull(srv, make([]byte, 4+12)) // version, then the frame
		io.Copy(io.Discard, srv)             // then silence until the close
	}()
	cn := &conn{c: cli, dialer: d, opts: values{}, haveCancelKey: true}
	_, _, err := cn.simpleExec("select 1")
	if err == nil || !strings.Contains(err.Error(), "no such file") || !strings.Contains(err.Error(), "two cancels") {
		t.Fatalf("error %v", err)
	}
	if !cn.bad {
		t.Fatal("the connection stays open after the guard closed it")
	}
	mu.Lock()
	defer mu.Unlock()
	if cancels != 2 {
		t.Fatalf("%d cancel requests, want 2", cancels)
	}
}

// The guard ends at 'Z': no cancel goes out after the answer.
func TestLoadGuardStopsAtZ292(t *testing.T) {
	elog.Initialize("OFF", "", "")
	saved := cancelDrainTimeout
	cancelDrainTimeout = 300 * time.Millisecond
	defer func() { cancelDrainTimeout = saved }()
	var mu sync.Mutex
	cancels := 0
	d := pipeDialer{serve: func(c net.Conn) {
		defer c.Close()
		io.ReadFull(c, make([]byte, 16))
		mu.Lock()
		cancels++
		mu.Unlock()
	}}
	missing := filepath.Join(t.TempDir(), "missing.dat")
	cn, _ := scriptedConn(wirePortal(), loadRequest(missing), serverAfterFailedLoad())
	cn.dialer, cn.haveCancelKey = d, true
	if _, _, err := cn.simpleExec("select 1"); err == nil {
		t.Fatal("no error")
	}
	time.Sleep(500 * time.Millisecond)
	mu.Lock()
	defer mu.Unlock()
	if cancels != 0 || cn.bad {
		t.Fatalf("cancels=%d bad=%v after 'Z'", cancels, cn.bad)
	}
	_ = os.DevNull
}

// An 'x' abort with no 'E' inside a transaction fails the transaction: the
// next statement is refused (25P02) and Commit gives 40000, never success.
func TestAbortWithoutErrorFailsTheTransaction292(t *testing.T) {
	cn, _ := scriptedConn(
		wireTagReady("BEGIN"),
		wirePortal(), []byte{'x', 0, 0, 0, 1, 0, 0, 0, 0}, wireReady(),
		wireTagReady("ROLLBACK"))
	tx, err := cn.Begin()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := cn.Exec("insert into t select * from external 'x'", nil); err == nil {
		t.Fatal("the aborted load reported success")
	}
	if _, err := cn.Exec("select 1", nil); !errors.Is(err, ErrInFailedTransaction) {
		t.Fatalf("next statement: %v, want ErrInFailedTransaction", err)
	}
	err = tx.Commit()
	if !errors.Is(err, ErrInFailedTransaction) {
		t.Fatalf("Commit gave %v, want 40000 (ErrInFailedTransaction)", err)
	}
}
