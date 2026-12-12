package catalog

// A fake database/sql driver for the offline tests. A test gives a handler
// that answers each query; the Catalog reads through *sql.DB as it does
// with the real driver.

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"encoding/json"
	"fmt"
	"io"
	"sync"
	"testing"
)

// fakeAnswer is the answer of the fake server to one query. failAfter >= 0
// makes the read fail after that number of rows (a connection that breaks
// in the middle of an answer). closeErr fails the close of the rows.
type fakeAnswer struct {
	columns   []string
	rows      [][]driver.Value
	failAfter int
	closeErr  error
}

func answer(columns []string, rows ...[]driver.Value) *fakeAnswer {
	return &fakeAnswer{columns: columns, rows: rows, failAfter: -1}
}

type fakeHandler func(query string, args []driver.Value) (*fakeAnswer, error)

var (
	fakeMu       sync.Mutex
	fakeHandlers = map[string]fakeHandler{}
	fakeSeq      int
	fakeOnce     sync.Once
)

type fakeDriver struct{}

func (fakeDriver) Open(name string) (driver.Conn, error) {
	fakeMu.Lock()
	defer fakeMu.Unlock()
	return &fakeConn{h: fakeHandlers[name]}, nil
}

type fakeConn struct{ h fakeHandler }

func (c *fakeConn) Prepare(string) (driver.Stmt, error) { return nil, fmt.Errorf("fake: no Prepare") }
func (c *fakeConn) Close() error                        { return nil }
func (c *fakeConn) Begin() (driver.Tx, error)           { return nil, fmt.Errorf("fake: no Begin") }

func (c *fakeConn) QueryContext(_ context.Context, query string, named []driver.NamedValue) (driver.Rows, error) {
	args := make([]driver.Value, len(named))
	for i, n := range named {
		args[i] = n.Value
	}
	a, err := c.h(query, args)
	if err != nil {
		return nil, err
	}
	return &fakeRows{a: a}, nil
}

type fakeRows struct {
	a *fakeAnswer
	i int
}

func (r *fakeRows) Columns() []string { return r.a.columns }
func (r *fakeRows) Close() error      { return r.a.closeErr }
func (r *fakeRows) Next(dest []driver.Value) error {
	if r.a.failAfter >= 0 && r.i >= r.a.failAfter {
		return fmt.Errorf("fake: the connection broke after %d rows", r.i)
	}
	if r.i >= len(r.a.rows) {
		return io.EOF
	}
	copy(dest, r.a.rows[r.i])
	r.i++
	return nil
}

// fakeDB returns a *sql.DB whose queries go to h.
func fakeDB(t *testing.T, h fakeHandler) *sql.DB {
	t.Helper()
	fakeOnce.Do(func() { sql.Register("catalogfake", fakeDriver{}) })
	fakeMu.Lock()
	fakeSeq++
	name := fmt.Sprintf("h%d", fakeSeq)
	fakeHandlers[name] = h
	fakeMu.Unlock()
	db, err := sql.Open("catalogfake", name)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	return db
}

var versionColumns = []string{"VERSION"}

// withVersion answers the version query with release and gives every
// other query to h.
func withVersion(release string, h fakeHandler) fakeHandler {
	return func(query string, args []driver.Value) (*fakeAnswer, error) {
		if query == "SELECT version() AS version" {
			return answer(versionColumns, []driver.Value{"Release " + release + " [Build 1]"}), nil
		}
		return h(query, args)
	}
}

// argsKey is the text of the args of a query, the same for a recorded
// JSON value and a value of the fake driver.
func argsKey(args interface{}) string {
	b, _ := json.Marshal(args)
	return string(b)
}
