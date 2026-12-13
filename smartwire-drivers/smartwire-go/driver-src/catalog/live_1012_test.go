package catalog_test

// Live test of #1012 on every appliance in SMARTWIRE_TEST_HOSTS (NPS 7.2
// and NPS 11.2), with SMARTWIRE_TEST_DB, SMARTWIRE_TEST_USER and
// SMARTWIRE_TEST_PASSWORD. It makes the objects of
// testdata/live_objects_1012.json (names I1012_*), reads them with each
// list function, renders the DDL of each object, drops the objects, runs
// the DDL and compares the catalog rows before and after. It drops every
// object at the end. It runs only small statements.
//
// SMARTWIRE_RECORD_1012 names a folder: the test then writes there, for
// each host, the rendered statements and each query of the DDL rules with
// its answer. The offline tests of reference_1012_test.go replay such a
// record (testdata/record_1012_*.json).

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"testing"

	_ "github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12"
	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/catalog"
)

type liveObjects struct {
	Setup  []string `json:"setup"`
	Drops  []string `json:"drops"`
	Tables []string `json:"tables"`
	// Literal is the text of the default of I1012_D.V and of the column C
	// of the view I1012_VL.
	Literal string `json:"literal"`
	Plan    []struct {
		Object string            `json:"object"`
		Params map[string]string `json:"params"`
	} `json:"plan"`
}

func loadLiveObjects(t *testing.T) liveObjects {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("testdata", "live_objects_1012.json"))
	if err != nil {
		t.Fatal(err)
	}
	var o liveObjects
	if err := json.Unmarshal(b, &o); err != nil {
		t.Fatal(err)
	}
	return o
}

func liveEnv(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

// volatile1012 holds the columns that a new CREATE changes. NPS keeps the
// name in PROCEDURESIGNATURE as the CREATE wrote it, and the rendered DDL
// quotes the name.
var volatile1012 = map[string]bool{"objid": true, "createdate": true, "schemaid": true, "proceduresignature": true}

func TestLive1012CatalogAndDDL(t *testing.T) {
	var hosts []string
	for _, h := range strings.Split(os.Getenv("SMARTWIRE_TEST_HOSTS"), ",") {
		if h = strings.TrimSpace(h); h != "" {
			hosts = append(hosts, h)
		}
	}
	if len(hosts) == 0 {
		t.Skip("no appliance configured: set SMARTWIRE_TEST_HOSTS (see TESTS.md)")
	}
	objects := loadLiveObjects(t)
	database := liveEnv("SMARTWIRE_TEST_DB", "DEVELOPMENT")
	for i, host := range hosts {
		t.Run(host, func(t *testing.T) {
			dsn := fmt.Sprintf("host=%s port=5480 dbname=%s user=%s password=%s sslmode=disable logLevel=OFF",
				host, database, liveEnv("SMARTWIRE_TEST_USER", "admin"), liveEnv("SMARTWIRE_TEST_PASSWORD", "password"))
			db, err := sql.Open("smartwire", dsn)
			if err != nil {
				t.Fatal(err)
			}
			defer db.Close()
			db.SetMaxOpenConns(1)
			ctx := context.Background()
			dropAll := func() {
				for _, q := range objects.Drops {
					_, _ = db.ExecContext(ctx, q) // the object is not there: nothing to drop
				}
			}
			dropAll()
			defer func() {
				dropAll()
				cat, err := catalog.Open(ctx, db)
				if err != nil {
					t.Errorf("open after the drop: %v", err)
					return
				}
				for _, list := range []func() ([]catalog.Row, error){
					func() ([]catalog.Row, error) { return cat.Tables(ctx, "", "", "I1012%") },
					func() ([]catalog.Row, error) { return cat.Views(ctx, "", "", "I1012%") },
					func() ([]catalog.Row, error) { return cat.Procedures(ctx, "", "", "I1012%") },
					func() ([]catalog.Row, error) { return cat.Synonyms(ctx, "", "", "I1012%") },
					func() ([]catalog.Row, error) { return cat.Sequences(ctx, "", "", "I1012%") },
				} {
					if left, err := list(); err != nil || len(left) != 0 {
						t.Errorf("test objects left after the drop: %v, %v", left, err)
					}
				}
			}()
			for _, q := range objects.Setup {
				if _, err := db.ExecContext(ctx, q); err != nil {
					t.Fatalf("setup %q: %v", q, err)
				}
			}
			var schema string
			if err := db.QueryRowContext(ctx, "SELECT current_schema").Scan(&schema); err != nil {
				t.Fatal(err)
			}
			cat, err := catalog.Open(ctx, db)
			if err != nil {
				t.Fatal(err)
			}
			t.Logf("NPS %s, schema %s", cat.Version(), schema)

			liveLists(t, ctx, cat, database, schema, objects)

			// The DDL round trip. The recorder keeps each query of the DDL
			// rules and its answer.
			rec := &recorder{db: db}
			recCat, err := catalog.Open(ctx, rec)
			if err != nil {
				t.Fatal(err)
			}
			type rendered struct {
				Object     string         `json:"object"`
				Params     catalog.Params `json:"params"`
				Statements []string       `json:"statements"`
			}
			var scripts []rendered
			for _, p := range objects.Plan {
				params := catalog.Params{"database": database, "schema": schema}
				for k, v := range p.Params {
					params[k] = v
				}
				// The names are as the server stores them (a mixed case name
				// among them): DDL folds a plain name, so each one goes in
				// quotes. The record keeps the stored names.
				quoted := catalog.Params{}
				for k, v := range params {
					if s, ok := v.(string); ok && k != "arguments" {
						v = catalog.QuoteIdent(s)
					}
					quoted[k] = v
				}
				stmts, err := recCat.DDL(ctx, p.Object, quoted)
				if err != nil {
					t.Fatalf("DDL %s %v: %v", p.Object, p.Params, err)
				}
				scripts = append(scripts, rendered{Object: p.Object, Params: params, Statements: stmts})
			}
			if rec.err != nil {
				t.Fatalf("the recorder: %v", rec.err)
			}
			for _, s := range scripts {
				t.Logf("%s\n%s", s.Object, strings.Join(s.Statements, "\n"))
			}
			before := liveSnapshot(t, ctx, cat, database, schema, objects)
			if dir := os.Getenv("SMARTWIRE_RECORD_1012"); dir != "" {
				b, _ := json.MarshalIndent(map[string]interface{}{"version": cat.Version().String(), "queries": rec.calls, "rendered": scripts}, "", " ")
				if err := os.WriteFile(filepath.Join(dir, fmt.Sprintf("record_1012_host%d.json", i)), b, 0o600); err != nil {
					t.Fatal(err)
				}
			}
			for _, q := range objects.Drops {
				if _, err := db.ExecContext(ctx, q); err != nil {
					t.Fatalf("%s: %v", q, err)
				}
			}
			for _, s := range scripts {
				for _, st := range s.Statements {
					if _, err := db.ExecContext(ctx, st); err != nil {
						t.Fatalf("the rendered DDL of the %s %v does not run: %v\n%s", s.Object, s.Params, err, st)
					}
				}
			}
			after := liveSnapshot(t, ctx, cat, database, schema, objects)
			keys := make([]string, 0, len(before))
			for k := range before {
				keys = append(keys, k)
			}
			sort.Strings(keys)
			for _, k := range keys {
				if !reflect.DeepEqual(before[k], after[k]) {
					t.Errorf("round trip %s:\nbefore %v\nafter  %v", k, before[k], after[k])
				}
			}
			t.Logf("round trip: %d catalog reads are equal before and after", len(keys))
			// The default and the view literal with ', \ and ; are data
			// after the round trip: no part of them ran as SQL.
			if _, err := db.ExecContext(ctx, "INSERT INTO I1012_R VALUES (1)"); err != nil {
				t.Fatal(err)
			}
			if _, err := db.ExecContext(ctx, "INSERT INTO I1012_D (ID) VALUES (1)"); err != nil {
				t.Fatal(err)
			}
			var fromDefault, fromView string
			if err := db.QueryRowContext(ctx, "SELECT V FROM I1012_D").Scan(&fromDefault); err != nil {
				t.Fatal(err)
			}
			if err := db.QueryRowContext(ctx, "SELECT C FROM I1012_VL").Scan(&fromView); err != nil {
				t.Fatal(err)
			}
			if fromDefault != objects.Literal || fromView != objects.Literal {
				t.Errorf("after the round trip the default gives %q and the view gives %q, want %q", fromDefault, fromView, objects.Literal)
			}
			t.Logf("after the round trip: default %q, view literal %q", fromDefault, fromView)
		})
	}
}

// liveSnapshot reads the catalog rows of every test object, without the
// values that a new CREATE changes.
func liveSnapshot(t *testing.T, ctx context.Context, cat *catalog.Catalog, database, schema string, o liveObjects) map[string][]catalog.Row {
	t.Helper()
	out := map[string][]catalog.Row{}
	read := func(key, pname, name string, extra catalog.Params) {
		p := catalog.Params{"database": database, "schema": schema, pname: name}
		for k, v := range extra {
			p[k] = v
		}
		rows, err := cat.Query(ctx, key, p)
		if err != nil {
			t.Fatalf("%s %s: %v", key, name, err)
		}
		for _, r := range rows {
			for c := range volatile1012 {
				delete(r, c)
			}
		}
		out[key+" "+name] = rows
	}
	for _, n := range o.Tables {
		for _, key := range []string{"table", "columns", "distribution_columns", "organize_columns", "primary_key", "unique_keys", "foreign_keys", "referencing_keys"} {
			read(key, "relation", n, nil)
		}
	}
	for _, p := range o.Plan {
		switch p.Object {
		case "view":
			read("columns", "relation", p.Params["view"], nil)
			read("view", "view", p.Params["view"], nil)
		case "synonym":
			read("synonym", "synonym", p.Params["synonym"], nil)
		case "procedure":
			read("procedure_definition", "procedure", p.Params["procedure"], catalog.Params{"arguments": p.Params["arguments"]})
		case "sequence":
			read("sequence_attributes", "sequence", p.Params["sequence"], nil)
		}
	}
	return out
}

func names(rows []catalog.Row, column string) []string {
	var out []string
	for _, r := range rows {
		out = append(out, r.String(column))
	}
	sort.Strings(out)
	return out
}

// liveLists checks each list function against the test objects.
func liveLists(t *testing.T, ctx context.Context, cat *catalog.Catalog, database, schema string, o liveObjects) {
	t.Helper()
	must := func(what string) func(rows []catalog.Row, err error) []catalog.Row {
		return func(rows []catalog.Row, err error) []catalog.Row {
			t.Helper()
			if err != nil {
				t.Fatalf("%s: %v", what, err)
			}
			return rows
		}
	}
	has := func(what string, got []string, want ...string) {
		t.Helper()
		set := map[string]bool{}
		for _, g := range got {
			set[g] = true
		}
		for _, w := range want {
			if !set[w] {
				t.Errorf("%s: %q is not in %v", what, w, got)
			}
		}
	}
	rows := must("databases")(cat.Databases(ctx, ""))
	has("databases", names(rows, "database"), database)
	if one := must("databases")(cat.Databases(ctx, catalog.EscapeLike(database))); len(one) != 1 {
		t.Errorf("databases with the exact pattern: %d rows", len(one))
	}
	rows = must("schemas")(cat.Schemas(ctx, database, ""))
	has("schemas", names(rows, "schema"), schema)

	wantTables := append([]string(nil), o.Tables...)
	sort.Strings(wantTables)
	for _, db := range []string{"", database} {
		rows = must("tables")(cat.Tables(ctx, db, catalog.EscapeLike(schema), "I1012%"))
		if got := names(rows, "tablename"); !reflect.DeepEqual(got, wantTables) {
			t.Errorf("tables (database %q): %v, want %v", db, got, wantTables)
		}
		rows = must("views")(cat.Views(ctx, db, "", "I1012%"))
		if got := names(rows, "viewname"); !reflect.DeepEqual(got, []string{"I1012_V", "I1012_VL", "I1012_vMixed"}) {
			t.Errorf("views (database %q): %v", db, got)
		}
		rows = must("procedures")(cat.Procedures(ctx, db, "", "I1012%"))
		if len(rows) != 1 || rows[0].String("procedure") != "I1012_P" || rows[0].String("arguments") != "(INTEGER, CHARACTER VARYING(20))" {
			t.Errorf("procedures (database %q): %v", db, rows)
		}
		rows = must("synonyms")(cat.Synonyms(ctx, db, "", "I1012%"))
		if len(rows) != 1 || rows[0].String("synonym_name") != "I1012_S" || rows[0].String("refobjname") != "I1012_T" {
			t.Errorf("synonyms (database %q): %v", db, rows)
		}
		rows = must("sequences")(cat.Sequences(ctx, db, "", "I1012%"))
		if got := names(rows, "seqname"); !reflect.DeepEqual(got, []string{"I1012_SEQ"}) {
			t.Errorf("sequences (database %q): %v", db, got)
		}
	}
	// '_' in a pattern matches one character; the escaped pattern matches
	// only the name.
	rows = must("tables")(cat.Tables(ctx, "", "", catalog.EscapeLike("I1012_T")))
	if got := names(rows, "tablename"); !reflect.DeepEqual(got, []string{"I1012_T"}) {
		t.Errorf("tables with an escaped pattern: %v", got)
	}

	cols := must("columns")(cat.Columns(ctx, database, schema, "I1012_T"))
	var colText []string
	for _, c := range cols {
		colText = append(colText, fmt.Sprintf("%s %s notnull=%v default=%q", c.String("attname"), c.String("format_type"), c.Bool("attnotnull"), c.String("coldefault")))
	}
	t.Logf("columns of I1012_T:\n  %s", strings.Join(colText, "\n  "))
	if len(cols) != 6 || cols[0].String("attname") != "ID" || !cols[0].Bool("attnotnull") ||
		cols[1].String("format_type") != "CHARACTER VARYING(20)" || cols[4].Bool("attnotnull") ||
		cols[5].String("format_type") != "NATIONAL CHARACTER VARYING(30)" || cols[1].String("description") != "customer's name" {
		t.Errorf("columns of I1012_T are wrong: %v", cols)
	}
	keys, err := cat.Keys(ctx, database, schema, "I1012_T")
	if err != nil {
		t.Fatalf("keys: %v", err)
	}
	if got := fmt.Sprint(keyCols(keys.Primary), keyCols(keys.Unique), keyCols(keys.Foreign), keyCols(keys.Referencing)); got !=
		"[I1012_T_PK.ID I1012_T_PK.CUST] [I1012_T_UQ.AMT I1012_T_UQ.CREATED] [I1012_T_FK.PID] [i1012_mixed_fk.select i1012_mixed_fk.Col Q-x]" {
		t.Errorf("keys of I1012_T: %s", got)
	}
	if fk := keys.Foreign[0]; fk.String("pkrelation") != "I1012_PARENT" || fk.String("pkattname") != "ID" || fk.String("del_type") != "CASCADE" {
		t.Errorf("foreign key of I1012_T: %v", fk)
	}
	dist := must("distribution")(cat.DistributionColumns(ctx, "", schema, "I1012_T"))
	org := must("organize")(cat.OrganizeColumns(ctx, "", schema, "I1012_T"))
	if fmt.Sprint(plain(dist, "attname"), plain(org, "attname")) != "[CUST ID] [CREATED AMT]" {
		t.Errorf("distribution %v, organize %v", dist, org)
	}
	if random := must("distribution")(cat.DistributionColumns(ctx, "", schema, "I1012_R")); random == nil || len(random) != 0 {
		t.Errorf("a RANDOM table: %v, want an empty list that is not nil", random)
	}
	tab, err := cat.Table(ctx, "", schema, "I1012_T")
	if err != nil || tab.String("objtype") != "TABLE" || tab.String("description") != "issue 1012 table" {
		t.Errorf("table: %v, %v", tab, err)
	}

	// An object that does not exist is an error, never an empty answer.
	if _, err := cat.Table(ctx, "", schema, "I1012_NO_SUCH"); !errors.Is(err, catalog.ErrNotFound) {
		t.Errorf("a table that does not exist: %v, want ErrNotFound", err)
	}
	if rows, err := cat.Columns(ctx, "", schema, "I1012_NO_SUCH"); !errors.Is(err, catalog.ErrNotFound) || rows != nil {
		t.Errorf("columns of a table that does not exist: %v, %v", rows, err)
	}
	if ddl, err := cat.TableDDL(ctx, "", schema, "I1012_NO_SUCH"); !errors.Is(err, catalog.ErrNotFound) || ddl != nil {
		t.Errorf("DDL of a table that does not exist: %v, %v", ddl, err)
	}
	// A failed read is an error: a database that does not exist.
	if rows, err := cat.Tables(ctx, "I1012_NO_SUCH_DB", "", ""); err == nil || rows != nil {
		t.Errorf("tables of a database that does not exist: %v, %v, want an error", rows, err)
	} else {
		t.Logf("tables of a database that does not exist: %v", err)
	}
	// Every database: the cross-database view, or each database in turn.
	all, err := cat.QueryAllDatabases(ctx, "tables", catalog.Params{"table_pattern": "I1012%"})
	if err != nil {
		t.Logf("tables of every database: %v", err)
	} else if got := names(all, "tablename"); !reflect.DeepEqual(got, wantTables) {
		t.Errorf("tables of every database: %v, want %v", got, wantTables)
	}
}

func keyCols(rows []catalog.Row) []string {
	var out []string
	for _, r := range rows {
		out = append(out, r.String("constraintname")+"."+r.String("attname"))
	}
	return out
}

func plain(rows []catalog.Row, column string) []string {
	var out []string
	for _, r := range rows {
		out = append(out, r.String(column))
	}
	return out
}

// recordedCall is one query and its answer.
type recordedCall struct {
	SQL     string          `json:"sql"`
	Args    []interface{}   `json:"args"`
	Columns []string        `json:"columns"`
	Rows    [][]interface{} `json:"rows"`
}

// recorder is a Querier that keeps each query and its answer. It runs the
// query one time more for its own read; a catalog read changes nothing.
type recorder struct {
	db    *sql.DB
	calls []recordedCall
	err   error
}

func (r *recorder) QueryContext(ctx context.Context, query string, args ...interface{}) (*sql.Rows, error) {
	call := recordedCall{SQL: query, Args: append([]interface{}{}, args...), Rows: [][]interface{}{}}
	rows, err := r.db.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	call.Columns, _ = rows.Columns()
	for rows.Next() {
		vals := make([]interface{}, len(call.Columns))
		ptrs := make([]interface{}, len(vals))
		for i := range vals {
			ptrs[i] = &vals[i]
		}
		if err := rows.Scan(ptrs...); err != nil && r.err == nil {
			r.err = err
		}
		for i, v := range vals {
			if b, ok := v.([]byte); ok {
				vals[i] = string(b)
			}
		}
		call.Rows = append(call.Rows, vals)
	}
	if err := rows.Err(); err != nil && r.err == nil {
		r.err = err
	}
	rows.Close()
	r.calls = append(r.calls, call)
	return r.db.QueryContext(ctx, query, args...)
}
