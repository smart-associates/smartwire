package smartwire

// Live test for #488, #466 and #450: SET DATESTYLE is refused and a date
// stays readable; two unloads (a relative and an absolute name) give the
// rows once; tcp_keepalive=no connects. It creates only SW466_GO and drops it.

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestLive466UnloadDatestyleKeepalive(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			dir, err := os.MkdirTemp("", "go466_")
			if err != nil {
				t.Fatal(err)
			}
			defer os.RemoveAll(dir)
			db := live152OpenDSN(t, live152DSN(host)+" localdatadir="+dir+" tcp_keepalive=no unloadoverwrite=true")
			defer db.Close()
			ctx := context.Background()
			conn, err := db.Conn(ctx)
			if err != nil {
				t.Fatal(err)
			}
			defer conn.Close()
			if _, err := conn.ExecContext(ctx, "SET DATESTYLE TO 'GERMAN'"); !errors.Is(err, errSetDatestyle) {
				t.Fatalf("SET DATESTYLE: %v", err)
			}
			var d time.Time
			if err := conn.QueryRowContext(ctx, "SELECT DATE '2024-03-04'").Scan(&d); err != nil || d.Format("2006-01-02") != "2024-03-04" {
				t.Fatalf("date after the refusal: %v %v", d, err)
			}
			conn.ExecContext(ctx, "DROP TABLE SW466_GO IF EXISTS")
			if _, err := conn.ExecContext(ctx, "CREATE TABLE SW466_GO (i INTEGER, v VARCHAR(20))"); err != nil {
				t.Fatal(err)
			}
			defer conn.ExecContext(ctx, "DROP TABLE SW466_GO IF EXISTS")
			for _, r := range []string{"1,'a'", "2,NULL", "3,'c,d'"} {
				if _, err := conn.ExecContext(ctx, "INSERT INTO SW466_GO VALUES ("+r+")"); err != nil {
					t.Fatal(err)
				}
			}
			for _, name := range []string{"rel.txt", filepath.Join(dir, "abs.txt")} {
				for i := 0; i < 2; i++ {
					if _, err := conn.ExecContext(ctx, "CREATE EXTERNAL TABLE '"+name+"' USING (REMOTESOURCE 'golang' DELIMITER '|' NULLVALUE 'NULL') AS SELECT * FROM SW466_GO"); err != nil {
						t.Fatalf("unload %s: %v", name, err)
					}
				}
				b, err := os.ReadFile(filepath.Join(dir, filepath.Base(name)))
				if n := strings.Count(string(b), "\n"); err != nil || n != 3 {
					t.Fatalf("%s: lines=%d err=%v", name, n, err)
				}
			}
		})
	}
}
