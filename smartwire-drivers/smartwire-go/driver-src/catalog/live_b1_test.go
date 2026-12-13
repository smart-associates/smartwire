package catalog_test

// Live test of the name rule and the render hardening on every appliance in
// SMARTWIRE_TEST_HOSTS. The objects are named ICX_GO_B1_* and the test drops
// them. Same environment as live_1111_test.go. The queries are tiny.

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

func TestLiveB1Names(t *testing.T) {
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
			// The user may not create a schema: the objects go to the
			// default schema, and the export reads only the views (other
			// tests of the shared database make and drop tables there).
			var schema string
			if err := db.QueryRowContext(ctx, "SELECT CURRENT_SCHEMA").Scan(&schema); err != nil {
				t.Fatal(err)
			}
			drops := []string{"DROP VIEW ICX_GO_B1_VN", "DROP TABLE ICX_GO_B1_D", "DROP VIEW ICX_GO_B1_VC", "DROP VIEW ICX_GO_B1_V", "DROP TABLE ICX_GO_B1_T",
				"DROP TABLE icx_go_b1_straße", `DROP TABLE "ICX_GO_B1_Mixed"`}
			dropAll := func() {
				for _, q := range drops {
					_, _ = db.ExecContext(ctx, q)
				}
			}
			dropAll()
			defer dropAll()
			for _, q := range []string{
				"CREATE TABLE ICX_GO_B1_T (ID INTEGER NOT NULL, NAME VARCHAR(20)) DISTRIBUTE ON (ID)",
				// NPS folds each character of an unquoted name: the stored name is ICX_GO_B1_STRAßE.
				"CREATE TABLE icx_go_b1_straße (ID INTEGER)",
				`CREATE TABLE "ICX_GO_B1_Mixed" (ID INTEGER)`,
				"CREATE VIEW ICX_GO_B1_V AS SELECT ID FROM ICX_GO_B1_T",
				"CREATE VIEW ICX_GO_B1_VC AS SELECT 1 AS A -- a note",
				"CREATE VIEW ICX_GO_B1_VN AS SELECT 1 AS A /* a /* b ; */ c ; */",
			} {
				if _, err := db.ExecContext(ctx, q); err != nil {
					t.Fatalf("%s: %v", q, err)
				}
			}
			cat, err := catalog.Open(ctx, db)
			if err != nil {
				t.Fatal(err)
			}
			ic, err := cat.IdentifierCase(ctx)
			if err != nil || ic != "UPPERCASE" {
				t.Fatalf("identifier_case %q, %v", ic, err)
			}
			t.Logf("NPS %s, identifier_case %s", cat.Version(), ic)
			lower := strings.ToLower(schema)

			// A plain lower case schema exports: the name folds.
			out, err := cat.ExportDDL(ctx, "", lower, []string{"view"})
			if err != nil {
				t.Fatalf("ExportDDL(%q): %v", lower, err)
			}
			text := strings.Join(out, "\n")
			if !strings.Contains(text, `"ICX_GO_B1_V"`) {
				t.Errorf("the export of %q has no ICX_GO_B1_V", lower)
			}
			// The quoted lower case form keeps its case: no such schema.
			if lower != schema {
				if _, err := cat.ExportDDL(ctx, "", `"`+lower+`"`, nil); !errors.Is(err, catalog.ErrNotFound) {
					t.Errorf("ExportDDL of the quoted name %q: %v, want ErrNotFound", lower, err)
				}
			}
			// The quoted stored name finds it, with no identifier_case read.
			if _, err := cat.ExportDDL(ctx, "", catalog.QuoteIdent(schema), []string{"view"}); err != nil {
				t.Errorf("ExportDDL of the quoted stored name: %v", err)
			}

			// A plain lower case name with a sharp s finds the upper case table.
			cols, err := cat.Columns(ctx, "", lower, "icx_go_b1_straße")
			if err != nil || len(cols) != 1 {
				t.Fatalf("Columns of the ß table: %v, %v", cols, err)
			}
			if got := cols[0].String("relation"); got != "ICX_GO_B1_STRAßE" {
				t.Errorf("the ß table is stored as %q, want ICX_GO_B1_STRAßE", got)
			}
			tables, err := cat.Tables(ctx, "", lower, `icx\_go\_b1\_stra`+"ße")
			if err != nil || len(tables) != 1 {
				t.Errorf("Tables of the pattern with ß: %v, %v", tables, err)
			}
			// A quoted mixed case name keeps its case; the plain form does not find it.
			if rows, err := cat.Columns(ctx, "", lower, `"ICX_GO_B1_Mixed"`); err != nil || len(rows) != 1 {
				t.Errorf("Columns of the quoted mixed case table: %v, %v", rows, err)
			}
			if _, err := cat.Columns(ctx, "", lower, "icx_go_b1_mixed"); !errors.Is(err, catalog.ErrNotFound) {
				t.Errorf("Columns of the plain mixed case name: %v, want ErrNotFound", err)
			}
			// The generic Query does not fold: the lower case name is not found.
			if _, err := cat.Query(ctx, "columns", catalog.Params{"schema": lower, "relation": "icx_go_b1_t"}); !errors.Is(err, catalog.ErrNotFound) {
				t.Errorf("Query with lower case names: %v, want ErrNotFound", err)
			}

			// Render hardening. NPS strips every comment from a view
			// definition and a column default, and it ends a procedure body at
			// the first END_PROC (also inside a word). So a stored value cannot
			// hold a trailing comment, a nested comment or END_PROC: the
			// refusal of those shapes is proved offline (render_944_test.go).
			// Live, we prove what a stored value can hold and what the
			// renderer refuses on a real catalog row.
			//  1. Comments in the source of a view are gone from its DDL, and
			//     the DDL renders (no refusal for a clean value).
			for _, name := range []string{"icx_go_b1_vn", "icx_go_b1_vc"} {
				ddl, err := cat.ViewDDL(ctx, "", lower, name)
				if err != nil || len(ddl) != 1 || strings.Contains(ddl[0], "--") || strings.Contains(ddl[0], "/*") {
					t.Errorf("ViewDDL(%s): %q, %v", name, ddl, err)
				}
			}
			//  2. A ';' and a '--' inside a literal of a default are data.
			if _, err := db.ExecContext(ctx, "CREATE TABLE ICX_GO_B1_D (A VARCHAR(40) DEFAULT 'a;b -- c')"); err != nil {
				t.Fatal(err)
			}
			if ddl, err := cat.TableDDL(ctx, "", lower, "icx_go_b1_d"); err != nil || len(ddl) != 1 || !strings.Contains(ddl[0], `'a;b -- c'`) {
				t.Errorf("TableDDL with a literal that holds ';' and '--': %q, %v", ddl, err)
			}
			//  3. A management, system or materialized view is in _v_view: the
			//     view rule refuses it (a guard of the file). The query reads one row.
			var vs, vn, vt string
			if err := db.QueryRowContext(ctx, "SELECT schema, viewname, objtype FROM _v_view WHERE objtype <> 'VIEW' LIMIT 1").Scan(&vs, &vn, &vt); err != nil {
				t.Logf("no view that is not a plain view: %v", err)
			} else if ddl, err := cat.ViewDDL(ctx, "", catalog.QuoteIdent(vs), catalog.QuoteIdent(vn)); err == nil || ddl != nil || !strings.Contains(err.Error(), "not rendered as CREATE VIEW") {
				t.Errorf("ViewDDL of the %s %s.%s: DDL %q, error %v; want the refusal", vt, vs, vn, ddl, err)
			} else {
				t.Logf("refused the %s: %v", vt, err)
			}
		})
	}
}
