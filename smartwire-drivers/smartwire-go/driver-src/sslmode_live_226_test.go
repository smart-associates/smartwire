package smartwire

// Live tests for #226 and #250 on every appliance in SMARTWIRE_TEST_HOSTS
// (see tx_live_152_test.go). They create only SW226_* objects and drop them.

import (
	"context"
	"crypto/tls"
	"database/sql/driver"
	"net"
	"strings"
	"testing"
	"time"
)

// #226: sslmode=require with no securityLevel gives a TLS session (before
// the fix: cleartext); sslmode=disable stays cleartext; a wrong key or value
// fails before the dial.
func TestLive226SslmodeRequireIsTLS(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			for _, tc := range []struct {
				mode    string
				wantTLS bool
			}{{"sslmode=require", true}, {"sslmode=disable", false}} {
				dsn := strings.Replace(live152DSN(host), "sslmode=disable", tc.mode, 1)
				dc, err := DialOpen(defaultDialer{}, dsn)
				if err != nil {
					t.Fatalf("%s: connect: %v", tc.mode, err)
				}
				cn := dc.(*conn)
				_, isTLS := cn.c.(*tls.Conn)
				if isTLS != tc.wantTLS {
					cn.Close()
					t.Fatalf("%s: TLS=%v, want %v", tc.mode, isTLS, tc.wantTLS)
				}
				r, err := cn.Query("SELECT 1", nil)
				if err != nil {
					cn.Close()
					t.Fatalf("%s: SELECT 1: %v", tc.mode, err)
				}
				dest := make([]driver.Value, 1)
				if err := r.Next(dest); err != nil {
					cn.Close()
					t.Fatalf("%s: SELECT 1: %v", tc.mode, err)
				}
				r.Close()
				cn.Close()
				t.Logf("%s: TLS=%v, SELECT 1 = %v", tc.mode, isTLS, dest[0])
			}
			for _, bad := range []string{"sslmode=bogus", "sslmod=verify-full", "securitylevel=3", "securityLevel=9"} {
				dsn := strings.Replace(live152DSN(host), "sslmode=disable", bad, 1)
				dials := 0
				if _, err := DialOpen(countDialer2{n: &dials}, dsn); err == nil || dials != 0 {
					t.Fatalf("%s: err=%v dials=%d; want an error and no dial", bad, err, dials)
				}
			}
		})
	}
}

type countDialer2 struct{ n *int }

func (c countDialer2) Dial(nw, a string) (net.Conn, error) {
	*c.n++
	return defaultDialer{}.Dial(nw, a)
}
func (c countDialer2) DialTimeout(nw, a string, d time.Duration) (net.Conn, error) {
	*c.n++
	return defaultDialer{}.DialTimeout(nw, a, d)
}

// #250 live: COMMIT and END of a transaction with a failed statement, through
// database/sql. Both give SQLSTATE 40000, the row is not committed, and the
// connection works after it. A probe on NPS 7.2 and 11.2 (2026-12-08) showed
// that both answer the COMMIT of a failed transaction with the tag COMMIT,
// not ROLLBACK, and roll back. So no short query produces the ROLLBACK tag
// live: the offline tests in commit_250_test.go cover it. This test covers
// the path that NPS does produce, where the driver must see the failure.
func TestLive250CommitOfRolledBackTx(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			db := live152Open(t, host)
			defer db.Close()
			ctx := context.Background()
			const tbl = "SW226_T250"
			db.ExecContext(ctx, "DROP TABLE "+tbl+" IF EXISTS")
			if _, err := db.ExecContext(ctx, "CREATE TABLE "+tbl+" (A INT)"); err != nil {
				t.Fatal(err)
			}
			defer db.ExecContext(ctx, "DROP TABLE "+tbl+" IF EXISTS")
			for _, end := range []string{"Tx.Commit", "COMMIT", "END"} {
				c, err := db.Conn(ctx)
				if err != nil {
					t.Fatal(err)
				}
				var cerr error
				if end == "Tx.Commit" {
					tx, err := c.BeginTx(ctx, nil)
					if err != nil {
						t.Fatal(err)
					}
					tx.ExecContext(ctx, "INSERT INTO "+tbl+" VALUES (1)")
					tx.ExecContext(ctx, "SELECT 1/0")
					cerr = tx.Commit()
				} else {
					c.ExecContext(ctx, "BEGIN")
					c.ExecContext(ctx, "INSERT INTO "+tbl+" VALUES (1)")
					c.ExecContext(ctx, "SELECT 1/0")
					_, cerr = c.ExecContext(ctx, end)
				}
				wantCode(t, end, cerr, "40000")
				var one int
				if err := c.QueryRowContext(ctx, "SELECT 1").Scan(&one); err != nil || one != 1 {
					t.Fatalf("%s: SELECT 1 after the rollback: %v", end, err)
				}
				c.Close()
				t.Logf("%s: %v", end, cerr)
			}
			if n := otherSession(t, host, tbl); n != "[]" {
				t.Fatalf("rows committed: %s, want none", n)
			}
		})
	}
}

// #282 live: the driver must catch a server-side abort that it did not see.
// The test hides the failure from the driver (it resets the transaction
// state after SELECT 1/0), so COMMIT reaches the server. NPS answers with
// the tag COMMIT and the notice "... COMMIT ignored ...": the driver must
// return 40000 with the notice text, and no row is committed.
func TestLive282CommitIgnoredNotice(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			dc, err := DialOpen(defaultDialer{}, live152DSN(host))
			if err != nil {
				t.Fatal(err)
			}
			cn := dc.(*conn)
			defer cn.Close()
			const tbl = "SW226_T282"
			cn.Exec("DROP TABLE "+tbl+" IF EXISTS", nil)
			if _, err := cn.Exec("CREATE TABLE "+tbl+" (A INT)", nil); err != nil {
				t.Fatal(err)
			}
			defer cn.Exec("DROP TABLE "+tbl+" IF EXISTS", nil)
			for _, end := range []string{"Tx.Commit", "COMMIT"} {
				tx, err := cn.Begin()
				if err != nil {
					t.Fatal(err)
				}
				cn.Exec("INSERT INTO "+tbl+" VALUES (1)", nil)
				if _, err := cn.Exec("SELECT 1/0", nil); err == nil {
					t.Fatal("SELECT 1/0: no error")
				}
				cn.txnStatus = txnStatusIdleInTransaction // hide the failure
				if end == "Tx.Commit" {
					err = tx.Commit()
				} else {
					_, err = cn.Exec("COMMIT", nil)
				}
				wantRolledBack250(t, end, err)
				if !strings.Contains(strings.ToLower(err.Error()), "commit ignored") {
					t.Fatalf("%s: the error %q does not keep the notice", end, err)
				}
				t.Logf("%s: %v", end, err)
			}
			if n := otherSession(t, host, tbl); n != "[]" {
				t.Fatalf("rows committed: %s, want none", n)
			}
		})
	}
}
