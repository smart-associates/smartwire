package smartwire

// Contract 7.5 rules 14, 16 and 19: the drain after an error reads the log
// frame 'e' and the abort frame 'x' with their real layouts, to 'Z', and the
// connection stays usable.

import (
	"bytes"
	"os"
	"testing"
)

func logFrameFU() []byte {
	var e bytes.Buffer
	e.WriteByte('e')
	e.Write(make([]byte, 4))
	e.Write(be32(5))
	e.WriteString("/tmp\x00")
	e.WriteString("f\x00")
	e.Write(be32(0))
	e.Write(be32(0))
	return e.Bytes()
}

func TestDrainAfterErrorReadsLogAndAbortFramesFU(t *testing.T) {
	elog.Initialize("OFF", "", "")
	abort := []byte{'x', 0, 0, 0, 1, 0, 0, 0, 0}
	for name, frames := range map[string][][]byte{
		"E e Z": {wireError("boom"), logFrameFU(), wireReady()},
		"E x Z": {wireError("boom"), abort, wireReady()},
		"e x Z": {logFrameFU(), abort, wireError("boom"), wireReady()},
	} {
		t.Run(name, func(t *testing.T) {
			script := append([][]byte{wirePortal()}, frames...)
			script = append(script, wirePortal(), wireRowDesc("A"), wireDataRow("1"), wireTag("SELECT"), wireReady())
			cn, _ := scriptedConn(script...)
			if _, _, err := cn.simpleExec("select 1"); err == nil {
				t.Fatal("the error was lost")
			}
			if cn.bad {
				t.Fatal("the connection is bad after the drain")
			}
			if _, _, err := cn.simpleExec("select 1"); err != nil {
				t.Fatalf("the next statement failed: %v", err)
			}
		})
	}
}

// Rule 19: a late 'l' after a cancel gets the error frame, not the file.
func TestLateFileRequestAfterCancelGetsErrorFrameFU(t *testing.T) {
	elog.Initialize("OFF", "", "")
	file := t.TempDir() + "/late.dat"
	if err := os.WriteFile(file, []byte("1\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	cn, fc := scriptedConn(wirePortal(), loadRequest(file), serverAfterFailedLoad())
	// The cancel goes out while the statement waits for its answer.
	cn.c = &cancelOnRead{feedConn: fc, cn: cn}
	if _, _, err := cn.simpleExec("select 1"); err == nil {
		t.Fatal("the error was lost")
	}
	if cn.bad {
		t.Fatal("the connection is bad")
	}
	w := fc.written.Bytes()
	if !bytes.Contains(w, extabErrorFrame) {
		t.Fatalf("no error frame sent: % x", w)
	}
	if bytes.Contains(w, []byte("1\n")) {
		t.Fatalf("the file was sent after the cancel: % x", w)
	}
}

type cancelOnRead struct {
	*feedConn
	cn *conn
}

func (c *cancelOnRead) Read(p []byte) (int, error) {
	c.cn.cancelMu.Lock()
	c.cn.cancelSent = true
	c.cn.cancelMu.Unlock()
	return c.feedConn.Read(p)
}
