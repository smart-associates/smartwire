package smartwire

// Offline tests of the small API items (CATALOG-AND-LOAD.md section 6):
// Transaction, CommandTagReader and Connector.SetOnConnect. database/sql
// runs over a scripted server: each answer is the bytes that NPS sends.
// No appliance.

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
	"strings"
	"testing"
)

// scriptedConnector hands out one scripted connection.
type scriptedConnector struct{ cn *conn }

func (s scriptedConnector) Connect(context.Context) (driver.Conn, error) { return s.cn, nil }
func (scriptedConnector) Driver() driver.Driver                          { return &Driver{} }

func scriptedDB(t *testing.T, parts ...[]byte) (*sql.DB, *feedConn) {
	t.Helper()
	cn, fc := scriptedConn(parts...)
	db := sql.OpenDB(scriptedConnector{cn})
	db.SetMaxOpenConns(1)
	t.Cleanup(func() { db.Close() })
	return db, fc
}

// sent returns the SQL text of the 'Q' messages that the driver wrote.
func sent(fc *feedConn) string { return fc.written.String() }

func TestTransactionCommitsWhenFnReturnsNil(t *testing.T) {
	db, fc := scriptedDB(t, wireTagReady("BEGIN"), wireTagReady("INSERT 0 1"), wireTagReady("COMMIT"))
	err := Transaction(context.Background(), db, nil, func(tx *sql.Tx) error {
		_, err := tx.Exec("INSERT INTO t VALUES (1)")
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	w := sent(fc)
	if !strings.Contains(w, "BEGIN") || !strings.Contains(w, "INSERT INTO t VALUES (1)") || !strings.Contains(w, "COMMIT") || strings.Contains(w, "ROLLBACK") {
		t.Fatalf("sent %q: want BEGIN, the INSERT and COMMIT, and no ROLLBACK", w)
	}
}

func TestTransactionRollsBackAndReturnsTheErrorOfFn(t *testing.T) {
	db, fc := scriptedDB(t, wireTagReady("BEGIN"), wireTagReady("ROLLBACK"))
	boom := errors.New("boom")
	err := Transaction(context.Background(), db, nil, func(*sql.Tx) error { return boom })
	if err != boom {
		t.Fatalf("error %v, want the error of fn", err)
	}
	if w := sent(fc); !strings.Contains(w, "ROLLBACK") || strings.Contains(w, "COMMIT") {
		t.Fatalf("sent %q: want ROLLBACK and no COMMIT", w)
	}
}

func TestTransactionRollsBackOnAPanicAndPanicsAgain(t *testing.T) {
	db, fc := scriptedDB(t, wireTagReady("BEGIN"), wireTagReady("ROLLBACK"))
	func() {
		defer func() {
			if r := recover(); r != "kaboom" {
				t.Fatalf("recovered %v, want the panic of fn", r)
			}
		}()
		_ = Transaction(context.Background(), db, nil, func(*sql.Tx) error { panic("kaboom") })
		t.Fatal("Transaction returned after a panic")
	}()
	if w := sent(fc); !strings.Contains(w, "ROLLBACK") || strings.Contains(w, "COMMIT") {
		t.Fatalf("sent %q: want ROLLBACK and no COMMIT", w)
	}
}

// A statement fails, fn catches the error and returns nil: NPS has rolled
// the transaction back. The end must be an error, never a commit.
func TestTransactionFailedStatementThatFnSwallowedIsAnError(t *testing.T) {
	db, fc := scriptedDB(t, wireTagReady("BEGIN"),
		wireError("ERROR:  Divide by 0\n"), wireReady(), // the failed statement
		wireTagReady("ROLLBACK"))
	err := Transaction(context.Background(), db, nil, func(tx *sql.Tx) error {
		if _, err := tx.Exec("INSERT INTO t VALUES (1/0)"); err == nil {
			t.Error("the statement did not fail")
		}
		return nil // the caller swallows the error
	})
	if err == nil || !errors.Is(err, ErrInFailedTransaction) {
		t.Fatalf("error %v, want ErrInFailedTransaction", err)
	}
	if w := sent(fc); strings.Contains(w, "COMMIT") {
		t.Fatalf("sent %q: a COMMIT of a failed transaction must not go to the server", w)
	}
}

// When the ROLLBACK after an error fails, the error of fn is still the
// result (the failed ROLLBACK goes to the log).
func TestTransactionFailedRollbackKeepsTheErrorOfFn(t *testing.T) {
	db, _ := scriptedDB(t, wireTagReady("BEGIN"), wireError("ERROR:  rollback failed\n"), wireReady())
	boom := errors.New("boom")
	if err := Transaction(context.Background(), db, nil, func(*sql.Tx) error { return boom }); err != boom {
		t.Fatalf("error %v, want the error of fn", err)
	}
}

// A connection that is in a transaction (BEGIN as SQL text) is refused
// before anything is sent.
func TestTransactionRefusesAConnectionInATransaction(t *testing.T) {
	db, fc := scriptedDB(t, wireTagReady("BEGIN"))
	ctx := context.Background()
	c, err := db.Conn(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if _, err := c.ExecContext(ctx, "BEGIN"); err != nil {
		t.Fatal(err)
	}
	before := fc.written.Len()
	called := false
	err = Transaction(ctx, c, nil, func(*sql.Tx) error { called = true; return nil })
	if !errors.Is(err, ErrTransactionOpen) || called {
		t.Fatalf("error %v, fn called %v; want ErrTransactionOpen and no call", err, called)
	}
	if fc.written.Len() != before {
		t.Fatalf("the driver sent %q after the refusal", fc.written.Bytes()[before:])
	}
}

func TestTransactionRefusesNilArguments(t *testing.T) {
	db, fc := scriptedDB(t)
	if err := Transaction(context.Background(), db, nil, nil); err == nil {
		t.Error("a nil function was accepted")
	}
	if err := Transaction(context.Background(), nil, nil, func(*sql.Tx) error { return nil }); err == nil {
		t.Error("a nil database was accepted")
	}
	if fc.written.Len() != 0 {
		t.Fatalf("sent %q", fc.written.Bytes())
	}
}

// A COMMIT as SQL text inside fn is refused before the send (port rule
// 10); the block then rolls back, and no COMMIT reaches the server.
func TestTransactionCommitSQLInsideFnIsAnError(t *testing.T) {
	db, fc := scriptedDB(t, wireTagReady("BEGIN"), wireTagReady("ROLLBACK"))
	err := Transaction(context.Background(), db, nil, func(tx *sql.Tx) error {
		_, err := tx.Exec("COMMIT")
		return err
	})
	if !errors.Is(err, ErrTransactionControl) {
		t.Fatalf("error %v, want ErrTransactionControl", err)
	}
	if w := sent(fc); strings.Contains(w, "COMMIT") {
		t.Fatalf("sent %q", w)
	}
}

func TestCommandTag(t *testing.T) {
	cn, _ := scriptedConn(
		wireTagReady("INSERT 0 5"),
		wireSelect("A", "1"), wireReady(),
		wireError("ERROR:  Divide by 0\n"), wireReady(), // the first statement fails
		wireTag("CREATE TABLE"), wireTag("INSERT 0 2"), wireError("ERROR:  boom\n"), wireReady())
	if cn.CommandTag() != "" {
		t.Fatalf("tag before any statement: %q", cn.CommandTag())
	}
	var _ CommandTagReader = cn
	if _, err := cn.ExecContext(context.Background(), "INSERT INTO t SELECT * FROM s", nil); err != nil {
		t.Fatal(err)
	}
	if got := cn.CommandTag(); got != "INSERT 0 5" {
		t.Fatalf("tag %q, want INSERT 0 5", got)
	}
	queryOne(t, cn, "SELECT 1")
	if got := cn.CommandTag(); got != "SELECT" {
		t.Fatalf("tag %q, want SELECT", got)
	}
	// A first statement that fails leaves no tag from the earlier call.
	if _, err := cn.ExecContext(context.Background(), "SELECT 1/0", nil); err == nil {
		t.Fatal("no error")
	}
	if got := cn.CommandTag(); got != "" {
		t.Fatalf("tag %q after a failed first statement, want none", got)
	}
	// A later statement fails: the tag of the last one that completed stays.
	if _, err := cn.ExecContext(context.Background(), "CREATE TABLE t (a int); INSERT INTO t VALUES (1),(2); SELECT 1/0", nil); err == nil {
		t.Fatal("no error")
	}
	if got := cn.CommandTag(); got != "INSERT 0 2" {
		t.Fatalf("tag %q, want INSERT 0 2", got)
	}
}

func TestLastCommandTagThroughSQLConn(t *testing.T) {
	db, _ := scriptedDB(t, wireTagReady("DELETE 3"))
	ctx := context.Background()
	c, err := db.Conn(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if _, err := c.ExecContext(ctx, "DELETE FROM t"); err != nil {
		t.Fatal(err)
	}
	if tag, err := LastCommandTag(ctx, c); err != nil || tag != "DELETE 3" {
		t.Fatalf("tag %q, error %v", tag, err)
	}
}

// trackConn is a scripted connection that notes its Close.
type trackConn struct {
	*feedConn
	closed bool
}

func (t *trackConn) Close() error { t.closed = true; return nil }

func trackedConn(parts ...[]byte) (*conn, *trackConn) {
	elog.Initialize("OFF", "", "")
	tc := &trackConn{feedConn: newFeedConn(wireJoin(parts...))}
	return &conn{c: tc}, tc
}

// OnConnect: the hook runs on the new connection; a failure closes the
// connection; a transaction that it leaves open is an error and closes the
// connection too.
func TestOnConnectHookRules(t *testing.T) {
	run := func(script [][]byte, fn func(ctx context.Context, c driver.Conn) error) (*conn, *trackConn, error) {
		cn, tc := trackedConn(script...)
		err := cn.runOnConnect(context.Background(), fn)
		return cn, tc, err
	}
	// The hook runs a statement on the connection and succeeds: the
	// connection stays open.
	cn, tc, err := run([][]byte{wireTagReady("SET")}, func(ctx context.Context, c driver.Conn) error {
		_, err := c.(driver.ExecerContext).ExecContext(ctx, "SET TIMEZONE = 'UTC'", nil)
		return err
	})
	if err != nil || cn.bad || tc.closed || !strings.Contains(tc.written.String(), "SET TIMEZONE") {
		t.Fatalf("a good hook: error %v, bad %v, closed %v, sent %q", err, cn.bad, tc.closed, tc.written.String())
	}
	// A failing hook: the connection closes and the error goes back.
	boom := errors.New("boom")
	_, tc, err = run(nil, func(context.Context, driver.Conn) error { return boom })
	if err != boom || !tc.closed {
		t.Fatalf("a failing hook: error %v, closed %v", err, tc.closed)
	}
	// A hook that leaves a transaction open.
	_, tc, err = run([][]byte{wireTagReady("BEGIN")}, func(ctx context.Context, c driver.Conn) error {
		_, err := c.(driver.ExecerContext).ExecContext(ctx, "BEGIN", nil)
		return err
	})
	if err == nil || !strings.Contains(err.Error(), "transaction open") || !tc.closed {
		t.Fatalf("a hook with an open transaction: error %v, closed %v", err, tc.closed)
	}
	// A panic closes the connection and goes on.
	cn, tc = trackedConn()
	func() {
		defer func() {
			if r := recover(); r != "kaboom" {
				t.Fatalf("recovered %v", r)
			}
		}()
		_ = cn.runOnConnect(context.Background(), func(context.Context, driver.Conn) error { panic("kaboom") })
	}()
	if !tc.closed {
		t.Fatal("a panic in the hook left the connection open")
	}
}

func TestSetOnConnectStoresAndClearsTheHook(t *testing.T) {
	c := &Connector{}
	c.SetOnConnect(func(context.Context, driver.Conn) error { return nil })
	if c.onConnect == nil {
		t.Fatal("the hook was not kept")
	}
	c.SetOnConnect(nil)
	if c.onConnect != nil {
		t.Fatal("a nil function did not remove the hook")
	}
}
