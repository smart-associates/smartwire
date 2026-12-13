package smartwire

// LOCAL_DATA_DIR LOGS OFF LINUX (review of jdbc #1117) and the log part of
// the CANCEL CLEANUP RULE (review of python-async #1112, #513).
//
// With localdatadir set, the server's .nzlog of a load must still be
// written where the driver has no descriptor walk (Windows, macOS, Linux
// with no /proc): the driver creates it relative to the work directory
// that it made itself. A failure to open the log is a WARNING and never
// stops the read before 'Z'.

import (
	"context"
	"database/sql"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLoadBadRowsReadBackWithLocalDataDirNoWalk_FU(t *testing.T) {
	forceNoSecureWalk(t)
	root := filepath.Join(t.TempDir(), "root")
	if err := os.Mkdir(root, 0o700); err != nil {
		t.Fatal(err)
	}
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_LDD", "TABLE", fakeDef{"I", "INTEGER"})
	c := loadConn(t, f, values{"localdatadir": root})
	_, err := LoadRows(context.Background(), c, "ICX_LDD", [][]any{{1}, {"not-a-number"}, {3}}, nil)
	var bre *BadRowsError
	if !errors.As(err, &bre) {
		t.Fatalf("err %v (%T), want a BadRowsError: the server's log was not written", err, err)
	}
	if len(bre.BadRows) != 1 || bre.BadRows[0].Row != 2 || bre.BadRows[0].Column != "I" {
		t.Fatalf("bad rows %+v, want row 2 column I", bre.BadRows)
	}
	if !strings.Contains(err.Error(), "row 2") {
		t.Fatalf("err %q does not name row 2", err)
	}
	if ents, _ := os.ReadDir(root); len(ents) != 0 {
		t.Fatalf("localdatadir holds %v after the load", ents)
	}
	if len(f.data[fakeKey{"ADMIN", "ICX_LDD"}]) != 0 {
		t.Fatalf("rows stayed: %v", f.data)
	}
}

// The work directory is gone when the server sends its log (a disk or
// permission problem). The driver gives a WARNING, reads on to 'Z',
// returns the server error and keeps the connection usable.
func TestLoadLogOpenFailureIsAWarning_FU(t *testing.T) {
	_, readLog := fsLog(t)
	defer elog.Initialize("OFF", "", "")
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_LOGF", "TABLE", fakeDef{"I", "INTEGER"})
	f.holdInsert = true
	f.onHold = func(dir string) {
		// The fake holds its lock here; release must run after the hook.
		go func() {
			if err := os.RemoveAll(dir); err != nil {
				t.Error(err)
			}
			f.release()
		}()
	}
	cn := &conn{c: f, opts: values{}}
	db := sql.OpenDB(fakeConnector{cn})
	db.SetMaxOpenConns(1)
	defer db.Close()
	c, err := db.Conn(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	_, err = LoadRows(context.Background(), c, "ICX_LOGF", [][]any{{1}, {"x"}}, nil)
	var pe *Error
	if !errors.As(err, &pe) || !strings.Contains(pe.Message, "maxerrors") {
		t.Fatalf("err %v, want the server error of MAXERRORS", err)
	}
	if !strings.Contains(readLog(), "WARNING: the server's log file") {
		t.Fatalf("no WARNING for the log file; log:\n%s", readLog())
	}
	if err := c.Raw(func(dc any) error {
		if cn := dc.(*conn); cn.bad || cn.isInTransaction() {
			t.Fatalf("bad=%v inTx=%v after the load", cn.bad, cn.isInTransaction())
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	var schema string
	if err := c.QueryRowContext(context.Background(), "SELECT CURRENT_SCHEMA").Scan(&schema); err != nil || schema != "ADMIN" {
		t.Fatalf("query on the same connection: %v %q", err, schema)
	}
}
