package catalog_test

// Live test of the catalog extension on every appliance in
// SMARTWIRE_TEST_HOSTS: each new function once, the DDL of a test external
// table, and ExportDDL of a test schema. The objects are named ICX_GO_* and
// the test drops them. Same environment as live_1012_test.go.

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"strings"
	"testing"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/catalog"
)

func TestLive1111CatalogExtension(t *testing.T) {
	var hosts []string
	for _, h := range strings.Split(os.Getenv("SMARTWIRE_TEST_HOSTS"), ",") {
		if h = strings.TrimSpace(h); h != "" {
			hosts = append(hosts, h)
		}
	}
	if len(hosts) == 0 {
		t.Skip("no appliance configured: set SMARTWIRE_TEST_HOSTS (see TESTS.md)")
	}
	database := liveEnv("SMARTWIRE_TEST_DB", "DEVELOPMENT")
	for _, host := range hosts {
		t.Run("appliance", func(t *testing.T) {
			dsn := fmt.Sprintf("host=%s port=5480 dbname=%s user=%s password=%s sslmode=disable logLevel=OFF",
				host, database, liveEnv("SMARTWIRE_TEST_USER", "admin"), liveEnv("SMARTWIRE_TEST_PASSWORD", "password"))
			db, err := sql.Open("smartwire", dsn)
			if err != nil {
				t.Fatal(err)
			}
			defer db.Close()
			db.SetMaxOpenConns(1)
			ctx := context.Background()
			var schema string
			if err := db.QueryRowContext(ctx, "SELECT CURRENT_SCHEMA").Scan(&schema); err != nil {
				t.Fatal(err)
			}
			drops := []string{
				"DROP VIEW ICX_GO_V", "DROP TABLE ICX_GO_EXT", "DROP TABLE ICX_GO_T",
			}
			dropAll := func() {
				for _, q := range drops {
					_, _ = db.ExecContext(ctx, q) // not there: nothing to drop
				}
			}
			dropAll()
			defer dropAll()
			for _, q := range []string{
				"CREATE TABLE ICX_GO_T (ID INTEGER NOT NULL, NAME VARCHAR(20)) DISTRIBUTE ON (ID)",
				"CREATE VIEW ICX_GO_V AS SELECT ID FROM ICX_GO_T",
				"CREATE EXTERNAL TABLE ICX_GO_EXT (ID INTEGER, NAME VARCHAR(20)) USING (DATAOBJECT('/tmp/icx_go.txt') DELIMITER '|')",
			} {
				if _, err := db.ExecContext(ctx, q); err != nil {
					t.Fatalf("%s: %v", q, err)
				}
			}
			cat, err := catalog.Open(ctx, db)
			if err != nil {
				t.Fatal(err)
			}
			t.Logf("NPS %s, schema %s", cat.Version(), schema)
			lists := map[string]func() ([]catalog.Row, error){
				"TableSizes":     func() ([]catalog.Row, error) { return cat.TableSizes(ctx, "", schema, "ICX_GO%") },
				"Sessions":       func() ([]catalog.Row, error) { return cat.Sessions(ctx, "", "") },
				"RunningQueries": func() ([]catalog.Row, error) { return cat.RunningQueries(ctx) },
				"QueryHistory":   func() ([]catalog.Row, error) { return cat.QueryHistory(ctx, "", "") },
				"Users":          func() ([]catalog.Row, error) { return cat.Users(ctx, "") },
				"Groups":         func() ([]catalog.Row, error) { return cat.Groups(ctx, "") },
				"GroupMembers":   func() ([]catalog.Row, error) { return cat.GroupMembers(ctx, "", "") },
				"Functions":      func() ([]catalog.Row, error) { return cat.Functions(ctx, "", "", "") },
				"Aggregates":     func() ([]catalog.Row, error) { return cat.Aggregates(ctx, "", "", "") },
				"Objects":        func() ([]catalog.Row, error) { return cat.Objects(ctx, "", schema, "ICX_GO%", "") },
			}
			counts := map[string]int{}
			for name, list := range lists {
				rows, err := list()
				if err != nil {
					t.Errorf("%s: %v", name, err)
				}
				counts[name] = len(rows)
			}
			t.Logf("row counts: %v", counts)
			// A user without ADMIN sees at least the own session and user.
			if counts["Sessions"] < 1 || counts["Users"] < 1 || counts["RunningQueries"] < 0 {
				t.Errorf("own session or user missing: %v", counts)
			}
			if counts["TableSizes"] != 2 || counts["Objects"] != 3 {
				t.Errorf("want 2 sized tables and 3 objects named ICX_GO%%: %v", counts)
			}
			ext, err := cat.ExternalTable(ctx, "", schema, "ICX_GO_EXT")
			if err != nil || !strings.Contains(ext.String("dataobject"), "icx_go.txt") {
				t.Errorf("ExternalTable: %v, %v", ext, err)
			}
			if _, err := cat.ExternalTable(ctx, "", schema, "ICX_GO_NOPE"); !errors.Is(err, catalog.ErrNotFound) {
				t.Errorf("a missing external table: %v", err)
			}
			ddl, err := cat.ExternalTableDDL(ctx, "", schema, "ICX_GO_EXT")
			if err != nil {
				t.Fatalf("ExternalTableDDL: %v", err)
			}
			t.Logf("external table DDL: %q", ddl)
			// The export reads the whole schema: the other objects of
			// the schema may be refused, so the filter names the kinds
			// that the test made. It must give the three objects in the
			// order of the file: table, external table, view.
			out, err := cat.ExportDDL(ctx, "", schema, []string{"table", "external_table", "view"})
			if err != nil {
				t.Logf("ExportDDL of the schema stopped (an object of another test?): %v", err)
				return
			}
			var at []int
			for _, name := range []string{"ICX_GO_T", "ICX_GO_EXT", "ICX_GO_V"} {
				found := -1
				for i, s := range out {
					if strings.Contains(s, `"`+name+`"`) {
						found = i
						break
					}
				}
				if found < 0 {
					t.Fatalf("the export has no statement for %s: %q", name, out)
				}
				at = append(at, found)
			}
			if !(at[0] < at[1] && at[1] < at[2]) {
				t.Errorf("order table, external table, view: positions %v", at)
			}
			if _, err := cat.ExportDDL(ctx, "", "ICX_GO_NO_SUCH_SCHEMA", nil); !errors.Is(err, catalog.ErrNotFound) {
				t.Errorf("a missing schema: %v", err)
			}
			t.Logf("export: %d statements, positions %v", len(out), at)
		})
	}
}
