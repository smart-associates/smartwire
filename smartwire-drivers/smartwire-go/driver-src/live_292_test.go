package smartwire

// Live test for #292 on every appliance in SMARTWIRE_TEST_HOSTS: a load from
// a missing client file, and a load that localdatadir refuses, fail with the
// local reason and the server text, and the SAME session runs the next
// statement. A good file still loads. It creates only SW292_GO_T and drops it.

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLive292FailedLoadKeepsTheSession(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			// localdatadir is /tmp: the server also sends its log files
			// (nzlog, nzbad) there, and a log path outside localdatadir fails
			// the statement (see the side note of the #292 report).
			dir, err := os.MkdirTemp("/tmp", "go292_")
			if err != nil {
				t.Fatal(err)
			}
			defer os.RemoveAll(dir)
			dsn := live152DSN(host) + " localdatadir=/tmp"
			db := live152OpenDSN(t, dsn)
			defer db.Close()
			ctx := context.Background()
			conn, err := db.Conn(ctx)
			if err != nil {
				t.Fatal(err)
			}
			defer conn.Close()
			sid := func() string {
				var s string
				if err := conn.QueryRowContext(ctx, "SELECT current_sid").Scan(&s); err != nil {
					t.Fatalf("SELECT current_sid: %v", err)
				}
				return s
			}
			if _, err := conn.ExecContext(ctx, "DROP TABLE SW292_GO_T IF EXISTS"); err != nil {
				t.Fatal(err)
			}
			if _, err := conn.ExecContext(ctx, "CREATE TABLE SW292_GO_T (a INTEGER, b VARCHAR(10))"); err != nil {
				t.Fatal(err)
			}
			defer conn.ExecContext(ctx, "DROP TABLE SW292_GO_T IF EXISTS")
			before := sid()
			load := func(path string) error {
				_, err := conn.ExecContext(ctx, "INSERT INTO SW292_GO_T SELECT * FROM EXTERNAL '"+path+"' (a INTEGER, b VARCHAR(10)) USING (REMOTESOURCE 'golang' DELIMITER '|')")
				return err
			}
			count := func() int {
				var n int
				if err := conn.QueryRowContext(ctx, "SELECT COUNT(*) FROM SW292_GO_T").Scan(&n); err != nil {
					t.Fatal(err)
				}
				return n
			}
			// A missing file inside the allowed directory.
			missing := filepath.Join(dir, "missing.dat")
			err = load(missing)
			if err == nil || !strings.Contains(err.Error(), "no such file") || !strings.Contains(err.Error(), "server:") {
				t.Fatalf("missing file: error %v", err)
			}
			t.Logf("missing file: %v", err)
			if got := sid(); got != before {
				t.Fatalf("the session changed after the failed load: %s then %s", before, got)
			}
			// A file outside localdatadir: refused, no file read.
			outside := filepath.Join("/var/tmp", "sw292_go_outside.dat")
			if err := os.WriteFile(outside, []byte("1|OUTSIDE\n"), 0600); err != nil {
				t.Fatal(err)
			}
			defer os.Remove(outside)
			err = load(outside)
			if err == nil || !strings.Contains(err.Error(), "localdatadir") {
				t.Fatalf("refusal: error %v", err)
			}
			t.Logf("refusal: %v", err)
			if n := count(); n != 0 {
				t.Fatalf("%d rows stored by a refused load", n)
			}
			if got := sid(); got != before {
				t.Fatalf("the session changed after the refusal: %s then %s", before, got)
			}
			// The old reason does not come back; a good file loads.
			good := filepath.Join(dir, "good.dat")
			if err := os.WriteFile(good, []byte("1|one\n2|two\n"), 0600); err != nil {
				t.Fatal(err)
			}
			if err := load(good); err != nil {
				t.Fatalf("good load after failures: %v", err)
			}
			if n := count(); n != 2 {
				t.Fatalf("%d rows after a good load, want 2", n)
			}
			if got := sid(); got != before {
				t.Fatalf("the session changed: %s then %s", before, got)
			}
		})
	}
}
