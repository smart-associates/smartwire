package catalog

// Offline tests of the catalog extension (CATALOG-AND-LOAD.md sections 3
// to 5): the named wrappers, the external-table DDL and ExportDDL. No
// appliance.

import (
	"database/sql/driver"
	"encoding/json"
	"errors"
	"reflect"
	"strings"
	"testing"
)

// recorded is the SQL and the args of one query.
type recorded struct {
	sql  string
	args []driver.Value
}

// recording answers each query with no row and keeps what it saw.
func recording(t *testing.T, seen *[]recorded) fakeHandler {
	return func(q string, args []driver.Value) (*fakeAnswer, error) {
		*seen = append(*seen, recorded{q, args})
		return answer(columnsOf(t, q)), nil
	}
}

func TestNewWrappersBuildTheirQueries1111(t *testing.T) {
	cases := []struct {
		name string
		call func(c *Catalog) ([]Row, error)
		from string // the view that the SQL reads
		args []driver.Value
	}{
		{"TableSizes", func(c *Catalog) ([]Row, error) { return c.TableSizes(ctx, "DB1", "S%", "T_%") }, `FROM "DB1".._v_table_storage_stat`, []driver.Value{"S%", "T_%", int64(200000)}},
		{"Sessions", func(c *Catalog) ([]Row, error) { return c.Sessions(ctx, "AD%", "") }, "_v_session", []driver.Value{"AD%", "%"}},
		{"RunningQueries", func(c *Catalog) ([]Row, error) { return c.RunningQueries(ctx) }, "_v_qrystat", []driver.Value{}},
		{"QueryHistory", func(c *Catalog) ([]Row, error) { return c.QueryHistory(ctx, "", "SW%") }, "_v_qryhist", []driver.Value{"%", "SW%"}},
		{"Users", func(c *Catalog) ([]Row, error) { return c.Users(ctx, "U%") }, "_v_user", []driver.Value{"U%"}},
		{"Groups", func(c *Catalog) ([]Row, error) { return c.Groups(ctx, "") }, "_v_group", []driver.Value{"%"}},
		{"GroupMembers", func(c *Catalog) ([]Row, error) { return c.GroupMembers(ctx, "G%", "U%") }, "_v_groupusers", []driver.Value{"G%", "U%"}},
		{"Functions", func(c *Catalog) ([]Row, error) { return c.Functions(ctx, "", "S", "F%") }, "_v_function", nil},
		{"Aggregates", func(c *Catalog) ([]Row, error) { return c.Aggregates(ctx, "", "S", "A%") }, "_v_aggregate", nil},
		{"Objects", func(c *Catalog) ([]Row, error) { return c.Objects(ctx, "", "S", "O%", "VIEW") }, "_v_obj", nil},
	}
	for _, tc := range cases {
		var seen []recorded
		cat := open1012(t, recording(t, &seen))
		rows, err := tc.call(cat)
		// An empty answer is an empty list that is not nil, never an error.
		if err != nil || rows == nil || len(rows) != 0 {
			t.Errorf("%s: %v, %v; want an empty list", tc.name, rows, err)
		}
		if len(seen) != 1 || !strings.Contains(seen[0].sql, tc.from) {
			t.Errorf("%s: SQL %v, want a read of %s", tc.name, seen, tc.from)
			continue
		}
		if tc.args != nil && !reflect.DeepEqual(seen[0].args, tc.args) {
			t.Errorf("%s: args %v, want %v", tc.name, seen[0].args, tc.args)
		}
	}
}

// ExternalTable and ExternalTableDDL: no such table is ErrNotFound.
func TestExternalTableNotFound1111(t *testing.T) {
	cat := open1012(t, func(q string, _ []driver.Value) (*fakeAnswer, error) { return answer(columnsOf(t, q)), nil })
	if row, err := cat.ExternalTable(ctx, "", "S", "X"); !errors.Is(err, ErrNotFound) || row != nil {
		t.Errorf("ExternalTable: %v, %v", row, err)
	}
	if ddl, err := cat.ExternalTableDDL(ctx, "", "S", "X"); !errors.Is(err, ErrNotFound) || ddl != nil {
		t.Errorf("ExternalTableDDL: %v, %v", ddl, err)
	}
}

// The guard of the external-table rule refuses a table it cannot rebuild.
func TestExternalTableGuard1111(t *testing.T) {
	cat := open1012(t, func(q string, _ []driver.Value) (*fakeAnswer, error) {
		a := answer(columnsOf(t, q))
		row := make([]driver.Value, len(a.columns))
		for i, c := range a.columns {
			switch strings.ToLower(c) {
			case "format":
				row[i] = "FIXED"
			case "compress", "other_options", "dataobject_quote":
				row[i] = map[string]string{"compress": "FALSE", "other_options": "NONE", "dataobject_quote": "NO"}[strings.ToLower(c)]
			default:
				row[i] = "X"
			}
		}
		a.rows = [][]driver.Value{row}
		return a, nil
	})
	ddl, err := cat.ExternalTableDDL(ctx, "", "S", "X")
	if err == nil || ddl != nil || !strings.Contains(err.Error(), "fixed-length") {
		t.Fatalf("a fixed-length external table: %q, %v", ddl, err)
	}
}

// exportServer answers the export queries from rows by view. schemas
// holds the rows of the schema check. Each query is kept.
func exportServer(t *testing.T, seen *[]recorded, schemas [][]driver.Value, byView map[string][][]driver.Value) fakeHandler {
	return func(q string, args []driver.Value) (*fakeAnswer, error) {
		*seen = append(*seen, recorded{q, args})
		a := answer(columnsOf(t, q))
		if strings.Contains(q, "FROM _v_schema ") || strings.Contains(q, ".._v_schema ") {
			a.rows = schemas
			return a, nil
		}
		for view, rows := range byView {
			if strings.Contains(q, "FROM "+view+" ") || strings.Contains(q, ".."+view+" ") {
				a.rows = rows
				if view == "_v_table" {
					// The read of one table has its name in the args.
					var one [][]driver.Value
					for _, r := range rows {
						for _, arg := range args {
							if arg == r[2] {
								one = append(one, r)
							}
						}
					}
					if one != nil {
						a.rows = one
					}
				}
			}
		}
		return a, nil
	}
}

var oneSchema = [][]driver.Value{{"DB1", "S", "U", int64(200001)}}

func viewsOf(seen []recorded) []string {
	var out []string
	for _, r := range seen {
		if i := strings.Index(r.sql, "FROM "); i >= 0 {
			v := strings.Fields(r.sql[i+5:])[0]
			if j := strings.Index(v, ".."); j >= 0 {
				v = v[j+2:]
			}
			out = append(out, v)
		}
	}
	return out
}

// The order of the kinds comes from the rows of the file: swap two
// rule_order values and the export reads the views in the other order.
func TestExportOrderComesFromTheFile1111(t *testing.T) {
	read := func(f *File) []string {
		var seen []recorded
		cat, err := OpenFile(ctx, fakeDB(t, withVersion("11.2.1.10", exportServer(t, &seen, oneSchema, nil))), f)
		if err != nil {
			t.Fatal(err)
		}
		seen = nil
		out, err := cat.ExportDDL(ctx, "", "S", nil)
		if err != nil || len(out) != 0 {
			t.Fatalf("an empty schema: %q, %v", out, err)
		}
		return viewsOf(seen)
	}
	shipped, _ := Shipped()
	got := read(shipped)
	want := []string{"_v_schema", "_v_sequence", "_v_table", "_v_table", "_v_view", "_v_procedure", "_v_synonym"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("order %v, want %v", got, want)
	}
	swapped := changedFile(t, func(doc map[string]interface{}) {
		for _, r := range doc["ddl"].(map[string]interface{})["export"].(map[string]interface{})["order"].([]interface{}) {
			row := r.(map[string]interface{})
			switch row["object"] {
			case "synonym":
				row["rule_order"] = 5
			}
		}
	})
	if got := read(swapped); got[1] != "_v_synonym" {
		t.Fatalf("a changed rule_order must change the order: %v", got)
	}
}

// A schema that does not exist is an error and no list query runs. A
// schema name with '_' is escaped, so that MY_S does not match MYXS.
func TestExportChecksTheSchema1111(t *testing.T) {
	var seen []recorded
	cat := open1012(t, exportServer(t, &seen, nil, nil))
	seen = nil
	out, err := cat.ExportDDL(ctx, "", "MY_S", nil)
	if !errors.Is(err, ErrNotFound) || out != nil || !strings.Contains(err.Error(), "MY_S") {
		t.Fatalf("no such schema: %q, %v", out, err)
	}
	if len(seen) != 1 || !reflect.DeepEqual(seen[0].args, []driver.Value{`MY\_S`, int64(0)}) {
		t.Fatalf("queries %v: want one read of the schema with the escaped name", seen)
	}
}

func TestExportRefusesBadArguments1111(t *testing.T) {
	var seen []recorded
	cat := open1012(t, exportServer(t, &seen, oneSchema, nil))
	seen = nil
	for name, tc := range map[string]struct {
		schema  string
		objects []string
		want    string
	}{
		"no schema":     {"", nil, "needs a schema"},
		"empty filter":  {"S", []string{}, "filter is empty"},
		"unknown kind":  {"S", []string{"table", "function"}, "no active row for function"},
		"unknown, case": {"S", []string{"MATERIALIZED_VIEW"}, "no active row for materialized_view"},
	} {
		out, err := cat.ExportDDL(ctx, "", tc.schema, tc.objects)
		if err == nil || out != nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("%s: %q, %v; want an error with %q", name, out, err, tc.want)
		}
	}
	if len(seen) != 0 {
		t.Errorf("a refused call must not read the server: %v", seen)
	}
	// A kind is matched without case.
	if out, err := cat.ExportDDL(ctx, "", "S", []string{"TABLE", "View"}); err != nil || len(out) != 0 {
		t.Errorf("TABLE and View: %q, %v", out, err)
	}
}

// With a filter, only those kinds are read, in the order of the file.
func TestExportFilter1111(t *testing.T) {
	var seen []recorded
	cat := open1012(t, exportServer(t, &seen, oneSchema, nil))
	seen = nil
	if _, err := cat.ExportDDL(ctx, "", "S", []string{"view", "sequence"}); err != nil {
		t.Fatal(err)
	}
	if got, want := viewsOf(seen), []string{"_v_schema", "_v_sequence", "_v_view"}; !reflect.DeepEqual(got, want) {
		t.Fatalf("read %v, want %v", got, want)
	}
}

// A guard that refuses an object stops the export with an error that
// names the object. The export never skips it.
func TestExportGuardNamesTheObject1111(t *testing.T) {
	var seen []recorded
	cat := open1012(t, exportServer(t, &seen, oneSchema, map[string][][]driver.Value{
		"_v_table": {tableRow("EXT1", "EXTERNAL TABLE")}, "_v_relation_column": {columnRow(1, "ID", "INTEGER", true, nil)}}))
	out, err := cat.ExportDDL(ctx, "", "S", []string{"table"})
	if err == nil || out != nil || !strings.Contains(err.Error(), "EXT1") || !strings.Contains(err.Error(), "only a permanent table") {
		t.Fatalf("a refused object: %q, %v", out, err)
	}
}

// The tables go in the order of objid (a table may read another), and a
// failed read gives an error, not a short export.
func TestExportSortsByObjid1111(t *testing.T) {
	cols := [][]driver.Value{columnRow(1, "ID", "INTEGER", true, nil)}
	row := func(name string, id int64) []driver.Value {
		r := tableRow(name, "TABLE")
		r[6] = id
		return r
	}
	var seen []recorded
	cat := open1012(t, exportServer(t, &seen, oneSchema, map[string][][]driver.Value{
		"_v_table": {row("B", 30), row("A", 9), row("C", 100)}, "_v_relation_column": cols}))
	seen = nil
	if _, err := cat.ExportDDL(ctx, "", "S", []string{"table"}); err != nil {
		t.Fatal(err)
	}
	var order []string
	for _, r := range seen {
		if strings.Contains(r.sql, "_v_relation_column ") {
			order = append(order, r.args[len(r.args)-1].(string))
		}
	}
	if want := []string{"A", "B", "C"}; !reflect.DeepEqual(order, want) {
		t.Fatalf("columns read for %v, want %v (by objid, as numbers)", order, want)
	}
}

// The schema goes to a LIKE parameter of each list query: it is escaped,
// so that MY_S does not also list the objects of MYXS.
func TestExportEscapesTheSchemaInLists1111(t *testing.T) {
	var seen []recorded
	cat := open1012(t, exportServer(t, &seen, [][]driver.Value{{"DB1", "MY_S", "U", int64(1)}}, nil))
	seen = nil
	if _, err := cat.ExportDDL(ctx, "", "MY_S", []string{"view"}); err != nil {
		t.Fatal(err)
	}
	if len(seen) != 2 || seen[1].args[0] != `MY\_S` {
		t.Fatalf("queries %v: the list of the views must get the escaped schema", seen)
	}
}

// Load refuses an export row that names a query or an object the file
// does not have.
func TestLoadRefusesABrokenExportRow1111(t *testing.T) {
	for name, change := range map[string]func(row map[string]interface{}){
		"unknown query":  func(r map[string]interface{}) { r["list_query"] = "nope" },
		"unknown object": func(r map[string]interface{}) { r["object"] = "nope" },
		"unknown arg":    func(r map[string]interface{}) { r["list_args"] = map[string]interface{}{"schema_pattern": "owner"} },
	} {
		var doc map[string]interface{}
		if err := json.Unmarshal(shippedFile, &doc); err != nil {
			t.Fatal(err)
		}
		order := doc["ddl"].(map[string]interface{})["export"].(map[string]interface{})["order"].([]interface{})
		change(order[0].(map[string]interface{}))
		b, _ := json.Marshal(doc)
		if _, err := Load(b); err == nil {
			t.Errorf("%s: Load accepted the file", name)
		}
	}
}
