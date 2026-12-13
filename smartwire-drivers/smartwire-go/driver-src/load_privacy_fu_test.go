package smartwire

// LOG PRIVACY and EXCEPTION PRIVACY (review of jdbc #1117): no field value
// in a WARNING or INFO line or in an error message. A bad row names the
// row, the column, the type and the error class; the full server reason
// (it quotes the field) goes only to BadRows and to the DEBUG log.

import (
	"context"
	"database/sql"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// levelLog sends the driver log at level to a new directory and returns a
// reader of it.
func levelLog(t *testing.T, level string) func() string {
	t.Helper()
	dir := t.TempDir() + string(os.PathSeparator)
	if err := elog.Initialize(level, dir, ""); err != nil {
		t.Fatal(err)
	}
	return func() string {
		files, _ := filepath.Glob(filepath.Join(dir, "smartwire_go_*.log"))
		var b strings.Builder
		for _, f := range files {
			data, _ := os.ReadFile(f)
			b.Write(data)
		}
		return b.String()
	}
}

// connOnFake gives a *sql.Conn on cn without a change of the log level.
func connOnFake(t *testing.T, cn *conn) *sql.Conn {
	t.Helper()
	db := sql.OpenDB(fakeConnector{cn})
	db.SetMaxOpenConns(1)
	c, err := db.Conn(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close(); db.Close() })
	return c
}

const privacySecret = "SECRET-4111-1111"

func TestLoadBadRowKeepsTheFieldOutOfErrorsAndWarnings_FU(t *testing.T) {
	readLog := levelLog(t, "INFO")
	defer elog.Initialize("OFF", "", "")
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_PRIV", "TABLE", fakeDef{"I", "INTEGER"})
	cn := &conn{c: f, opts: values{}}
	c := connOnFake(t, cn)

	// MaxErrors 0: the load fails. The error names the row, the column
	// and the error class, never the field.
	_, err := LoadRows(context.Background(), c, "ICX_PRIV", [][]any{{1}, {privacySecret}}, nil)
	var bre *BadRowsError
	if !errors.As(err, &bre) {
		t.Fatalf("err %v, want a BadRowsError", err)
	}
	if strings.Contains(err.Error(), privacySecret) {
		t.Fatalf("the error message holds the field: %q", err)
	}
	if !strings.Contains(err.Error(), "row 2 (column I, INTEGER): bad integer") {
		t.Fatalf("the error %q does not name the row, the column and the error class", err)
	}
	if len(bre.BadRows) != 1 || !strings.Contains(bre.BadRows[0].Reason, privacySecret) {
		t.Fatalf("BadRows %+v: the full reason must stay in BadRows", bre.BadRows)
	}

	// MaxErrors 1: the load commits and logs a WARNING for the rejected
	// row. The WARNING holds no field; the DEBUG log holds the reason.
	_, err = LoadRows(context.Background(), c, "ICX_PRIV", [][]any{{1}, {privacySecret}, {3}}, &LoadOptions{MaxErrors: 1})
	if err != nil {
		t.Fatalf("MaxErrors 1: %v", err)
	}
	log := readLog()
	if !strings.Contains(log, "WARNING: LoadRows") || !strings.Contains(log, "rows rejected") {
		t.Fatalf("no WARNING for the rejected row; log:\n%s", log)
	}
	if strings.Contains(log, privacySecret) {
		t.Fatalf("an INFO or WARNING line holds the field:\n%s", log)
	}

	// At DEBUG, the full reason is in the log.
	debugLog := levelLog(t, "DEBUG")
	_, _ = LoadRows(context.Background(), c, "ICX_PRIV", [][]any{{privacySecret}}, nil)
	if !strings.Contains(debugLog(), privacySecret) {
		t.Fatal("the DEBUG log does not hold the full bad-row reason")
	}
}

// Values that the client refuses before the send: the message names the
// row, the column and the problem, never the value.
func TestLoadValueErrorsKeepTheValueOut_FU(t *testing.T) {
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_PRIV2", "TABLE", fakeDef{"V", "VARCHAR(40)"}, fakeDef{"D", "DATE"}, fakeDef{"N", "NUMERIC(10,2)"})
	c := loadConn(t, f, nil)
	for name, row := range map[string][]any{
		"latin9":  {"SECRET€中", nil, nil},
		"decimal": {nil, nil, Decimal("SECRET")},
		"date":    {nil, Date{2023, 2, 31}, nil},
	} {
		_, err := LoadRows(context.Background(), c, "ICX_PRIV2", [][]any{row}, nil)
		if !errors.Is(err, ErrLoadValue) {
			t.Fatalf("%s: err %v, want ErrLoadValue", name, err)
		}
		for _, leak := range []string{"SECRET", "中", "2023-02-31"} {
			if strings.Contains(err.Error(), leak) {
				t.Errorf("%s: the error %q holds the value", name, err)
			}
		}
		if !strings.Contains(err.Error(), "row 1, column") {
			t.Errorf("%s: the error %q does not name the row and the column", name, err)
		}
	}
	if len(f.inserts) != 0 {
		t.Fatalf("a statement was sent: %v", f.inserts)
	}
}
