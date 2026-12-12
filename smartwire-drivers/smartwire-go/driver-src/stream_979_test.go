package smartwire

// Offline test for #979 item 4: Rows.Next streams. The driver reads one
// server message for each row and keeps no rows, so a result of any size
// reads in bounded memory. No appliance, no network.

import (
	"bytes"
	"context"
	"database/sql/driver"
	"io"
	"net"
	"runtime"
	"strings"
	"testing"
)

// genConn is a net.Conn whose server answer is made on demand: a row
// description, rows 'D' rows of width bytes, a tag and 'Z'. It counts the
// bytes that the driver read.
type genConn struct {
	net.Conn
	head, row, tail []byte
	rows            int
	sent            int // rows given so far
	cur             *bytes.Reader
	read            int64
	stage           int
}

func newGenConn(rows, width int) *genConn {
	return &genConn{
		head: wireJoin(wirePortal(), wireRowDescOid999("V", 1043 /* varchar */)),
		row:  wireDataRow(strings.Repeat("x", width)),
		tail: wireJoin(wireTag("SELECT"), wireReady()),
		rows: rows,
	}
}

func (g *genConn) Read(p []byte) (int, error) {
	for g.cur == nil || g.cur.Len() == 0 {
		switch {
		case g.stage == 0:
			g.cur, g.stage = bytes.NewReader(g.head), 1
		case g.stage == 1 && g.sent < g.rows:
			g.cur = bytes.NewReader(g.row)
			g.sent++
		case g.stage == 1:
			g.cur, g.stage = bytes.NewReader(g.tail), 2
		default:
			return 0, io.EOF
		}
	}
	n, err := g.cur.Read(p)
	g.read += int64(n)
	return n, err
}
func (g *genConn) Write(p []byte) (int, error) { return len(p), nil }
func (g *genConn) Close() error                { return nil }

func TestRowsNextStreamsInBoundedMemory979(t *testing.T) {
	elog.Initialize("OFF", "", "")
	const rows, width = 20000, 2000 // about 40 MB of rows
	g := newGenConn(rows, width)
	cn := &conn{c: g}
	var count int
	var firstRead int64
	var peak uint64
	err := guarded(t, "stream", cn, func() error {
		r, err := cn.QueryContext(context.Background(), "SELECT V FROM I979_BIG", nil)
		if err != nil {
			return err
		}
		dest := make([]driver.Value, 1)
		var ms runtime.MemStats
		for {
			err := r.Next(dest)
			if err == io.EOF {
				break
			}
			if err != nil {
				return err
			}
			count++
			if count == 1 {
				firstRead = g.read
			}
			if count%5000 == 0 {
				runtime.GC()
				runtime.ReadMemStats(&ms)
				if ms.HeapInuse > peak {
					peak = ms.HeapInuse
				}
			}
		}
		return r.Close()
	})
	if err != nil {
		t.Fatal(err)
	}
	if count != rows {
		t.Fatalf("read %d rows, want %d", count, rows)
	}
	// The first row comes after a few messages, not after the whole answer.
	if firstRead > 64*1024 {
		t.Errorf("the driver read %d bytes before it returned the first row: it reads ahead", firstRead)
	}
	if total := int64(rows) * int64(len(g.row)); peak > 16<<20 {
		t.Errorf("heap in use reached %d bytes for a %d-byte answer: the rows are kept", peak, total)
	}
}
