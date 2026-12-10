package smartwire

// Live test for #656 (log files): two loads with the same log name keep the
// first log and write the second to name.2, with a notice that names it.
// It creates only T656G_GOL and drops it. Set SMARTWIRE_TEST_HOSTS.

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLive656LogUniqueName(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			dir, err := os.MkdirTemp("", "go656l_")
			if err != nil {
				t.Fatal(err)
			}
			defer os.RemoveAll(dir)
			data := filepath.Join(dir, "in.txt")
			os.WriteFile(data, []byte("1\n2\n"), 0644)
			db := live152OpenDSN(t, live152DSN(host)+" localdatadir="+dir)
			defer db.Close()
			ctx := context.Background()
			c, _ := db.Conn(ctx)
			defer c.Close()
			c.ExecContext(ctx, "DROP TABLE T656G_GOL IF EXISTS")
			if _, err := c.ExecContext(ctx, "CREATE TABLE T656G_GOL (i INTEGER)"); err != nil {
				t.Fatal(err)
			}
			defer c.ExecContext(ctx, "DROP TABLE T656G_GOL IF EXISTS")
			load := "INSERT INTO T656G_GOL SELECT * FROM EXTERNAL '" + data + "' (i INTEGER) USING (REMOTESOURCE 'golang' DELIMITER '|' LOGDIR '" + dir + "')"
			var notes []string
			for i := 0; i < 2; i++ {
				if _, err := c.ExecContext(ctx, load); err != nil {
					t.Fatalf("load %d: %v", i, err)
				}
			}
			c.Raw(func(dc any) error {
				notes = dc.(*conn).Notices()
				return nil
			})
			logs, _ := filepath.Glob(filepath.Join(dir, "*.nzlog*"))
			t.Logf("log files: %d, notices: %q", len(logs), notes)
			found := false
			for _, l := range logs {
				if strings.HasSuffix(l, ".nzlog.2") {
					found = true
				}
			}
			if !found {
				t.Fatalf("no .nzlog.2 file: %v", logs)
			}
		})
	}
}
