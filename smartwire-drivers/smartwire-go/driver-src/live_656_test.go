package smartwire

// Live test for #656: an unload refuses to replace an existing client file,
// the session survives the refusal, and unloadoverwrite=true replaces the
// file. It creates only T656G_GO and drops it. Set SMARTWIRE_TEST_HOSTS.

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLive656UnloadExclusive(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			dir, err := os.MkdirTemp("", "go656_")
			if err != nil {
				t.Fatal(err)
			}
			defer os.RemoveAll(dir)
			for _, root := range []string{"", " localdatadir=" + dir} {
				db := live152OpenDSN(t, live152DSN(host)+root)
				ctx := context.Background()
				db.ExecContext(ctx, "DROP TABLE T656G_GO IF EXISTS")
				if _, err := db.ExecContext(ctx, "CREATE TABLE T656G_GO (i INTEGER)"); err != nil {
					t.Fatal(err)
				}
				db.ExecContext(ctx, "INSERT INTO T656G_GO VALUES (1)")
				db.ExecContext(ctx, "INSERT INTO T656G_GO VALUES (2)")
				target := filepath.Join(dir, "t656.txt")
				os.Remove(target)
				unload := "CREATE EXTERNAL TABLE '" + target + "' USING (REMOTESOURCE 'golang' DELIMITER '|') AS SELECT * FROM T656G_GO"
				if _, err := db.ExecContext(ctx, unload); err != nil {
					t.Fatalf("root=%q first unload: %v", root, err)
				}
				os.WriteFile(target, []byte("KEEP-ME\n"), 0644)
				_, err := db.ExecContext(ctx, unload)
				if err == nil || !strings.Contains(err.Error(), "unloadoverwrite") {
					t.Fatalf("root=%q second unload not refused: %v", root, err)
				}
				if b, _ := os.ReadFile(target); string(b) != "KEEP-ME\n" {
					t.Fatalf("root=%q file changed: %q", root, b)
				}
				var one int
				if err := db.QueryRowContext(ctx, "SELECT 1").Scan(&one); err != nil || one != 1 {
					t.Fatalf("root=%q session after the refusal: %v", root, err)
				}
				db.ExecContext(ctx, "DROP TABLE T656G_GO IF EXISTS")
				db.Close()
				t.Logf("root=%v: refusal ok, file kept", root != "")
			}
			db := live152OpenDSN(t, live152DSN(host)+" unloadoverwrite=true")
			defer db.Close()
			ctx := context.Background()
			db.ExecContext(ctx, "DROP TABLE T656G_GO IF EXISTS")
			defer db.ExecContext(ctx, "DROP TABLE T656G_GO IF EXISTS")
			db.ExecContext(ctx, "CREATE TABLE T656G_GO (i INTEGER)")
			db.ExecContext(ctx, "INSERT INTO T656G_GO VALUES (7)")
			target := filepath.Join(dir, "t656.txt")
			if _, err := db.ExecContext(ctx, "CREATE EXTERNAL TABLE '"+target+"' USING (REMOTESOURCE 'golang' DELIMITER '|') AS SELECT * FROM T656G_GO"); err != nil {
				t.Fatalf("overwrite unload: %v", err)
			}
			if b, _ := os.ReadFile(target); string(b) != "7\n" {
				t.Fatalf("overwrite wrote %q", b)
			}
		})
	}
}
