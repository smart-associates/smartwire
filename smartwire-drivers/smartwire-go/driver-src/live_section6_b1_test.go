package smartwire

// Live test of the small API items (CATALOG-AND-LOAD.md section 6) on
// every appliance in SMARTWIRE_TEST_HOSTS: Transaction commit, rollback and
// a failed statement that fn swallowed, LastCommandTag, and the OnConnect
// hook. It makes one table ICX_GO_B1_TX in SMARTWIRE_TEST_DB and drops it.
// The statements are tiny: no running query is ever cut.

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
	"testing"
)

func TestLiveSection6B1(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run("appliance", func(t *testing.T) {
			ctx := context.Background()
			db := live152Open(t, host)
			defer db.Close()
			_, _ = db.ExecContext(ctx, "DROP TABLE ICX_GO_B1_TX")
			if _, err := db.ExecContext(ctx, "CREATE TABLE ICX_GO_B1_TX (A INTEGER) DISTRIBUTE ON RANDOM"); err != nil {
				t.Fatal(err)
			}
			defer func() { _, _ = db.ExecContext(ctx, "DROP TABLE ICX_GO_B1_TX") }()
			count := func() int {
				var n int
				if err := db.QueryRowContext(ctx, "SELECT COUNT(*) FROM ICX_GO_B1_TX").Scan(&n); err != nil {
					t.Fatal(err)
				}
				return n
			}

			// Commit.
			err := Transaction(ctx, db, nil, func(tx *sql.Tx) error {
				_, err := tx.ExecContext(ctx, "INSERT INTO ICX_GO_B1_TX VALUES (1)")
				return err
			})
			if err != nil || count() != 1 {
				t.Fatalf("commit: error %v, rows %d, want 1", err, count())
			}
			// An error of fn rolls back, and the error comes back as it is.
			boom := errors.New("boom")
			err = Transaction(ctx, db, nil, func(tx *sql.Tx) error {
				if _, err := tx.ExecContext(ctx, "INSERT INTO ICX_GO_B1_TX VALUES (2)"); err != nil {
					return err
				}
				return boom
			})
			if err != boom || count() != 1 {
				t.Fatalf("rollback: error %v, rows %d, want boom and 1", err, count())
			}
			// A statement fails and fn swallows the error: the end is an error.
			err = Transaction(ctx, db, nil, func(tx *sql.Tx) error {
				if _, err := tx.ExecContext(ctx, "INSERT INTO ICX_GO_B1_TX VALUES (3)"); err != nil {
					return err
				}
				if _, err := tx.ExecContext(ctx, "INSERT INTO ICX_GO_B1_TX VALUES (1/0)"); err == nil {
					t.Error("the failing statement did not fail")
				}
				return nil
			})
			if !errors.Is(err, ErrInFailedTransaction) || count() != 1 {
				t.Fatalf("swallowed failure: error %v, rows %d, want ErrInFailedTransaction and 1", err, count())
			}
			// The connection is usable after each of them (it was not marked bad).
			if err := db.PingContext(ctx); err != nil {
				t.Fatal(err)
			}

			// The command tag.
			conn, err := db.Conn(ctx)
			if err != nil {
				t.Fatal(err)
			}
			defer conn.Close()
			if _, err := conn.ExecContext(ctx, "INSERT INTO ICX_GO_B1_TX VALUES (7)"); err != nil {
				t.Fatal(err)
			}
			if tag, err := LastCommandTag(ctx, conn); err != nil || tag != "INSERT 0 1" {
				t.Fatalf("tag %q, error %v; want INSERT 0 1", tag, err)
			}
			if _, err := conn.ExecContext(ctx, "DELETE FROM ICX_GO_B1_TX WHERE A = 7"); err != nil {
				t.Fatal(err)
			}
			if tag, err := LastCommandTag(ctx, conn); err != nil || tag != "DELETE 1" {
				t.Fatalf("tag %q, error %v; want DELETE 1", tag, err)
			}
			// Transaction on a *sql.Conn that is in a transaction: refused.
			if _, err := conn.ExecContext(ctx, "BEGIN"); err != nil {
				t.Fatal(err)
			}
			if err := Transaction(ctx, conn, nil, func(*sql.Tx) error { return nil }); !errors.Is(err, ErrTransactionOpen) {
				t.Fatalf("an open transaction: %v, want ErrTransactionOpen", err)
			}
			if _, err := conn.ExecContext(ctx, "ROLLBACK"); err != nil {
				t.Fatal(err)
			}
		})
	}
}

// The OnConnect hook runs on each new connection, and its failure fails
// the connect.
func TestLiveOnConnectB1(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run("appliance", func(t *testing.T) {
			ctx := context.Background()
			c, err := NewConnector(live152DSN(host))
			if err != nil {
				t.Fatal(err)
			}
			calls := 0
			c.SetOnConnect(func(ctx context.Context, dc driver.Conn) error {
				calls++
				_, err := dc.(driver.ExecerContext).ExecContext(ctx, "SET TIMEZONE = 'UTC'", nil)
				return err
			})
			db := sql.OpenDB(c)
			db.SetMaxOpenConns(1)
			defer db.Close()
			var one int
			if err := db.QueryRowContext(ctx, "SELECT 1").Scan(&one); err != nil || one != 1 || calls != 1 {
				t.Fatalf("hook calls %d, error %v", calls, err)
			}
			// A failing hook fails the connect with its error.
			boom := errors.New("hook failed")
			c.SetOnConnect(func(context.Context, driver.Conn) error { return boom })
			db2 := sql.OpenDB(c)
			defer db2.Close()
			if err := db2.PingContext(ctx); !errors.Is(err, boom) {
				t.Fatalf("ping: %v, want the error of the hook", err)
			}
			// A hook that leaves a transaction open fails the connect.
			c.SetOnConnect(func(ctx context.Context, dc driver.Conn) error {
				_, err := dc.(driver.ExecerContext).ExecContext(ctx, "BEGIN", nil)
				return err
			})
			db3 := sql.OpenDB(c)
			defer db3.Close()
			if err := db3.PingContext(ctx); err == nil {
				t.Fatal("a hook with an open transaction did not fail the connect")
			}
		})
	}
}
