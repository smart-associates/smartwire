package smartwire

// Live test for #333: with localdatadir set to a folder that is NOT /tmp, a
// good load must commit. The server's log files go inside localdatadir. It
// creates only SW333_T and drops it.

import (
	"context"
	"os"
	"path/filepath"
	"testing"
)

func TestLive333GoodLoadWithLocalDataDir(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			dir, err := os.MkdirTemp("", "go333_")
			if err != nil {
				t.Fatal(err)
			}
			defer os.RemoveAll(dir)
			db := live152OpenDSN(t, live152DSN(host)+" localdatadir="+dir)
			defer db.Close()
			ctx := context.Background()
			conn, err := db.Conn(ctx)
			if err != nil {
				t.Fatal(err)
			}
			defer conn.Close()
			if _, err := conn.ExecContext(ctx, "DROP TABLE SW333_T IF EXISTS"); err != nil {
				t.Fatal(err)
			}
			if _, err := conn.ExecContext(ctx, "CREATE TABLE SW333_T (a INTEGER, b VARCHAR(10))"); err != nil {
				t.Fatal(err)
			}
			defer conn.ExecContext(ctx, "DROP TABLE SW333_T IF EXISTS")
			good := filepath.Join(dir, "good.dat")
			if err := os.WriteFile(good, []byte("1|one\n2|two\n"), 0600); err != nil {
				t.Fatal(err)
			}
			if _, err := conn.ExecContext(ctx, "INSERT INTO SW333_T SELECT * FROM EXTERNAL '"+good+"' (a INTEGER, b VARCHAR(10)) USING (REMOTESOURCE 'golang' DELIMITER '|')"); err != nil {
				t.Fatalf("a good load failed: %v", err)
			}
			var n int
			if err := conn.QueryRowContext(ctx, "SELECT COUNT(*) FROM SW333_T").Scan(&n); err != nil || n != 2 {
				t.Fatalf("rows=%d err=%v", n, err)
			}
		})
	}
}
