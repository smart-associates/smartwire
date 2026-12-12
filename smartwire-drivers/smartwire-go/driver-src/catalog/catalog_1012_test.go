package catalog

// Offline tests of #1012: a failed catalog read is an error and never an
// empty list, each guard refuses, and the behaviour follows the rows of the
// file. No appliance.

import (
	"context"
	"database/sql/driver"
	"encoding/json"
	"errors"
	"fmt"
	"reflect"
	"strings"
	"testing"
)

var ctx = context.Background()

var tableColumns = []string{"DATABASE", "SCHEMA", "TABLENAME", "OBJTYPE", "OWNER", "DESCRIPTION", "OBJID"}

func tableRow(name, objtype string) []driver.Value {
	return []driver.Value{"DB1", "S", name, objtype, "U", nil, "200001"}
}

// open1012 opens a Catalog on a fake NPS 11.2 whose other queries go to h.
func open1012(t *testing.T, h fakeHandler) *Catalog {
	t.Helper()
	cat, err := Open(ctx, fakeDB(t, withVersion("11.2.1.10", h)))
	if err != nil {
		t.Fatal(err)
	}
	return cat
}

func TestListReadsRows1012(t *testing.T) {
	var gotSQL string
	var gotArgs []driver.Value
	cat := open1012(t, func(q string, args []driver.Value) (*fakeAnswer, error) {
		gotSQL, gotArgs = q, args
		return answer(tableColumns, tableRow("A", "TABLE"), tableRow("B", "EXTERNAL TABLE")), nil
	})
	rows, err := cat.Tables(ctx, "DB1", "S", "")
	if err != nil {
		t.Fatal(err)
	}
	if len(rows) != 2 || rows[0].String("tablename") != "A" || rows[1].String("objtype") != "EXTERNAL TABLE" || rows[0]["description"] != nil {
		t.Fatalf("rows: %v", rows)
	}
	if n, ok := rows[0].Int64("objid"); !ok || n != 200001 {
		t.Fatalf("objid: %d, %v", n, ok)
	}
	// The values are parameters of the driver, never text in the SQL; the
	// database is a quoted identifier.
	if !strings.Contains(gotSQL, `FROM "DB1".._v_table WHERE schema LIKE ? AND tablename LIKE ?`) || strings.Contains(gotSQL, "'") {
		t.Fatalf("SQL: %s", gotSQL)
	}
	if want := []driver.Value{"S", "%", "%", int64(200000)}; !reflect.DeepEqual(gotArgs, want) {
		t.Fatalf("args: %v, want %v", gotArgs, want)
	}
}

// A failed read is an error with no rows: the query fails, the answer
// breaks in the middle, the close fails, or the answer has other columns
// than the file lists.
func TestFailedReadIsAnError1012(t *testing.T) {
	for name, h := range map[string]fakeHandler{
		"the query fails": func(string, []driver.Value) (*fakeAnswer, error) {
			return nil, errors.New("ERROR:  Permission denied")
		},
		"the answer breaks after one row": func(string, []driver.Value) (*fakeAnswer, error) {
			a := answer(tableColumns, tableRow("A", "TABLE"), tableRow("B", "TABLE"))
			a.failAfter = 1
			return a, nil
		},
		"the close fails": func(string, []driver.Value) (*fakeAnswer, error) {
			a := answer(tableColumns, tableRow("A", "TABLE"))
			a.closeErr = errors.New("fake: the close failed")
			return a, nil
		},
		"one column less": func(string, []driver.Value) (*fakeAnswer, error) {
			return answer(tableColumns[:6], tableRow("A", "TABLE")[:6]), nil
		},
		"another column name": func(string, []driver.Value) (*fakeAnswer, error) {
			cols := append([]string{}, tableColumns...)
			cols[2] = "NAME"
			return answer(cols, tableRow("A", "TABLE")), nil
		},
	} {
		cat := open1012(t, h)
		rows, err := cat.Tables(ctx, "", "", "")
		if err == nil || rows != nil {
			t.Errorf("%s: rows %v, error %v; want no rows and an error", name, rows, err)
		}
	}
}

func TestEmptyMeans1012(t *testing.T) {
	cat := open1012(t, func(q string, _ []driver.Value) (*fakeAnswer, error) {
		return answer(columnsOf(t, q)), nil // no row
	})
	// A list with no row is an empty list that is not nil, and no error.
	for name, list := range map[string]func() ([]Row, error){
		"tables":       func() ([]Row, error) { return cat.Tables(ctx, "", "", "") },
		"primary key":  func() ([]Row, error) { return cat.PrimaryKey(ctx, "", "S", "T") },
		"distribution": func() ([]Row, error) { return cat.DistributionColumns(ctx, "", "S", "T") },
	} {
		if rows, err := list(); err != nil || rows == nil || len(rows) != 0 {
			t.Errorf("%s: %v, %v; want an empty list", name, rows, err)
		}
	}
	// A lookup of one object with no row is ErrNotFound, never empty.
	if row, err := cat.Table(ctx, "", "S", "T"); !errors.Is(err, ErrNotFound) || row != nil {
		t.Errorf("table: %v, %v", row, err)
	}
	if rows, err := cat.Columns(ctx, "", "S", "T"); !errors.Is(err, ErrNotFound) || rows != nil {
		t.Errorf("columns: %v, %v", rows, err)
	}
	for _, object := range []string{"table", "view", "synonym"} {
		p := Params{"schema": "S"}
		p[map[string]string{"table": "relation", "view": "view", "synonym": "synonym"}[object]] = "X"
		if ddl, err := cat.DDL(ctx, object, p); !errors.Is(err, ErrNotFound) || ddl != nil {
			t.Errorf("DDL %s: %v, %v; want ErrNotFound and no DDL", object, ddl, err)
		}
	}
}

// columnsOf gives the columns that the file lists for the query whose SQL
// starts as q does (the fake server answers any catalog query).
func columnsOf(t *testing.T, q string) []string {
	t.Helper()
	f, _ := Shipped()
	head := q
	if i := strings.Index(q, " FROM "); i >= 0 {
		head = q[:i]
	}
	for _, row := range f.queries {
		if strings.HasPrefix(row.SQL, head+" FROM ") {
			return row.Columns
		}
	}
	t.Fatalf("no query of the file starts with %q", head)
	return nil
}

// The guards of build: nothing reaches the server.
func TestParameterGuards1012(t *testing.T) {
	sent := 0
	cat := open1012(t, func(q string, _ []driver.Value) (*fakeAnswer, error) {
		sent++
		return answer(columnsOf(t, q)), nil
	})
	for name, call := range map[string]func() error{
		"a NUL byte in an identifier": func() error { _, err := cat.Tables(ctx, "DB\x00; DROP", "", ""); return err },
		"a NUL byte in a value":       func() error { _, err := cat.Table(ctx, "", "S", "T\x00"); return err },
		"an empty identifier":         func() error { _, err := cat.Query(ctx, "tables", Params{"database": ""}); return err },
		"an identifier that is no string": func() error {
			_, err := cat.Query(ctx, "tables", Params{"database": 7})
			return err
		},
		"a required parameter is absent": func() error { _, err := cat.Query(ctx, "table", Params{"schema": "S"}); return err },
		"an unknown parameter":           func() error { _, err := cat.Query(ctx, "tables", Params{"tabel_pattern": "X"}); return err },
		"an int that is text":            func() error { _, err := cat.Query(ctx, "tables", Params{"min_objid": "1; DROP"}); return err },
		"an unknown key":                 func() error { _, err := cat.Query(ctx, "no_such_key", nil); return err },
		"an unknown DDL object":          func() error { _, err := cat.DDL(ctx, "index", Params{"schema": "S"}); return err },
		"an unknown DDL parameter": func() error {
			_, err := cat.DDL(ctx, "table", Params{"schema": "S", "relation": "T", "tabel": "T"})
			return err
		},
		"a value that is no string": func() error {
			_, err := cat.Query(ctx, "table", Params{"schema": 7, "relation": "T"})
			return err
		},
		"a sequence without the database": func() error {
			_, err := cat.SequenceDDL(ctx, "", "S", "SEQ")
			return err
		},
	} {
		if err := call(); err == nil {
			t.Errorf("%s: no error", name)
		}
	}
	if sent != 0 {
		t.Fatalf("%d queries reached the server; each call must fail before the send", sent)
	}
}

// ddlServer answers the queries of the table DDL rule from rows by view.
func ddlServer(t *testing.T, byView map[string][][]driver.Value) fakeHandler {
	return func(q string, _ []driver.Value) (*fakeAnswer, error) {
		a := answer(columnsOf(t, q))
		for view, rows := range byView {
			if strings.Contains(q, "FROM "+view+" ") {
				a.rows = rows
			}
		}
		return a, nil
	}
}

func columnRow(n int, name, typ string, notNull bool, def interface{}) []driver.Value {
	return []driver.Value{"DB1", "S", "T", "TABLE", int64(n), name, typ, notNull, def, nil, "23", int64(4)}
}

func TestDDLGuardsAndRules1012(t *testing.T) {
	cols := [][]driver.Value{columnRow(1, "ID", "INTEGER", true, nil), columnRow(2, "N", "INTEGER", false, "0"), columnRow(3, `we"ird`, "CHARACTER VARYING(5)", false, "")}
	// A permanent table renders. DEFAULT 0 stays (if_set, not if), an
	// empty default gives no DEFAULT, and a name with a double quote is
	// doubled.
	cat := open1012(t, ddlServer(t, map[string][][]driver.Value{
		"_v_table": {tableRow("T", "TABLE")}, "_v_relation_column": cols}))
	ddl, err := cat.TableDDL(ctx, "", "S", "T")
	want := "CREATE TABLE \"S\".\"T\"\n(\n    \"ID\" INTEGER NOT NULL,\n    \"N\" INTEGER DEFAULT 0,\n    \"we\"\"ird\" CHARACTER VARYING(5)\n)\nDISTRIBUTE ON RANDOM;"
	if err != nil || len(ddl) != 1 || ddl[0] != want {
		t.Fatalf("DDL: %q, %v\nwant %q", ddl, err, want)
	}
	// The guard of the rule refuses an external table.
	cat = open1012(t, ddlServer(t, map[string][][]driver.Value{
		"_v_table": {tableRow("T", "EXTERNAL TABLE")}, "_v_relation_column": cols}))
	if ddl, err := cat.TableDDL(ctx, "", "S", "T"); err == nil || ddl != nil || !strings.Contains(err.Error(), "only a permanent table") {
		t.Fatalf("an external table: %q, %v", ddl, err)
	}
	// Two object rows never give the DDL of one of them.
	cat = open1012(t, ddlServer(t, map[string][][]driver.Value{
		"_v_table": {tableRow("T", "TABLE"), tableRow("T", "TABLE")}, "_v_relation_column": cols}))
	if ddl, err := cat.TableDDL(ctx, "", "S", "T"); err == nil || ddl != nil || !strings.Contains(err.Error(), "2 object rows") {
		t.Fatalf("two object rows: %q, %v", ddl, err)
	}
	// A table whose column read fails gives no DDL of the rest.
	cat = open1012(t, func(q string, a []driver.Value) (*fakeAnswer, error) {
		if strings.Contains(q, "_v_relation_keydata") {
			return nil, errors.New("ERROR:  Permission denied")
		}
		return ddlServer(t, map[string][][]driver.Value{"_v_table": {tableRow("T", "TABLE")}, "_v_relation_column": cols})(q, a)
	})
	if ddl, err := cat.TableDDL(ctx, "", "S", "T"); err == nil || ddl != nil || !strings.Contains(err.Error(), "Permission denied") {
		t.Fatalf("a failed key read: %q, %v", ddl, err)
	}
	// The sequence guard: a DATATYPE that the file does not know.
	seq := []driver.Value{"SEQ", nil, int64(999), int64(1), int64(1), int64(1), int64(9), false, false, int64(1), int64(1)}
	cat = open1012(t, func(q string, _ []driver.Value) (*fakeAnswer, error) { return answer(columnsOf(t, q), seq), nil })
	if ddl, err := cat.SequenceDDL(ctx, "DB1", "S", "SEQ"); err == nil || ddl != nil || !strings.Contains(err.Error(), "DATATYPE OID") {
		t.Fatalf("a sequence of an unknown type: %q, %v", ddl, err)
	}
}

// changedFile returns the shipped file after change edited its JSON tree.
func changedFile(t *testing.T, change func(doc map[string]interface{})) *File {
	t.Helper()
	var doc map[string]interface{}
	if err := json.Unmarshal(shippedFile, &doc); err != nil {
		t.Fatal(err)
	}
	change(doc)
	b, err := json.Marshal(doc)
	if err != nil {
		t.Fatal(err)
	}
	f, err := Load(b)
	if err != nil {
		t.Fatal(err)
	}
	return f
}

// The file is the authority: a new row changes the behaviour with no
// change of code.
func TestRowsOfTheFileDecide1012(t *testing.T) {
	newRow := func(order int, min, max interface{}, active bool) map[string]interface{} {
		return map[string]interface{}{"key": "tables", "rule_order": order, "is_active": active, "status": "enabled",
			"min_nps": min, "max_nps": max, "view": "_v_new_table", "xdb_view": nil, "empty_means": "empty",
			"sql": "SELECT tablename FROM {FROM} WHERE tablename LIKE :table_pattern", "columns": []interface{}{"tablename"},
			"params": []interface{}{map[string]interface{}{"name": "table_pattern", "kind": "like", "required": false, "default": "%"}}}
	}
	run := func(f *File, release string) string {
		var sql string
		cat, err := OpenFile(ctx, fakeDB(t, withVersion(release, func(q string, _ []driver.Value) (*fakeAnswer, error) {
			sql = q
			if strings.Contains(q, "_v_new_table") {
				return answer([]string{"TABLENAME"}), nil
			}
			return answer(tableColumns), nil
		})), f)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := cat.Tables(ctx, "", "", ""); err != nil {
			t.Fatal(err)
		}
		return sql
	}
	add := func(row map[string]interface{}) *File {
		return changedFile(t, func(doc map[string]interface{}) {
			doc["queries"] = append(doc["queries"].([]interface{}), row)
		})
	}
	// A row for NPS 12 and later, before the shipped row in rule_order.
	f := add(newRow(5, "12", nil, true))
	if sql := run(f, "12.0.1"); !strings.Contains(sql, "_v_new_table") {
		t.Errorf("NPS 12 did not take the new row: %s", sql)
	}
	if sql := run(f, "11.2.1.10"); strings.Contains(sql, "_v_new_table") {
		t.Errorf("NPS 11.2 took the row for NPS 12: %s", sql)
	}
	// max_nps "7.2" holds 7.2.1.11.
	f = add(newRow(5, "7.2", "7.2", true))
	if sql := run(f, "7.2.1.11"); !strings.Contains(sql, "_v_new_table") {
		t.Errorf("NPS 7.2.1.11 did not take the row with max_nps 7.2: %s", sql)
	}
	if sql := run(f, "11.2.1.10"); strings.Contains(sql, "_v_new_table") {
		t.Errorf("NPS 11.2 took the row with max_nps 7.2: %s", sql)
	}
	// A row that is not active is never used; a later rule_order loses.
	inactive := newRow(5, "7.2", nil, false)
	inactive["reason_excluded"] = "test"
	if sql := run(add(inactive), "11.2.1.10"); strings.Contains(sql, "_v_new_table") {
		t.Errorf("a row that is not active was used: %s", sql)
	}
	if sql := run(add(newRow(20, "7.2", nil, true)), "11.2.1.10"); strings.Contains(sql, "_v_new_table") {
		t.Errorf("the row with the later rule_order won: %s", sql)
	}
	// A new DDL object type is a row too.
	f = changedFile(t, func(doc map[string]interface{}) {
		ddl := doc["ddl"].(map[string]interface{})
		ddl["objects"] = append(ddl["objects"].([]interface{}), map[string]interface{}{
			"object": "table_drop", "rule_order": 10, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": nil,
			"params":  []interface{}{map[string]interface{}{"name": "schema", "kind": "value", "required": true}, map[string]interface{}{"name": "relation", "kind": "value", "required": true}},
			"sources": map[string]interface{}{"table": "table"}, "object_source": "table", "guards": []interface{}{},
			"clause_order": []interface{}{"drop"},
			"clauses":      map[string]interface{}{"drop": map[string]interface{}{"new_statement": true, "template": "DROP TABLE {schema:ident}.{tablename:ident}"}}})
	})
	cat, err := OpenFile(ctx, fakeDB(t, withVersion("11.2.1.10", func(string, []driver.Value) (*fakeAnswer, error) {
		return answer(tableColumns, tableRow("T", "TABLE")), nil
	})), f)
	if err != nil {
		t.Fatal(err)
	}
	if ddl, err := cat.DDL(ctx, "table_drop", Params{"schema": "S", "relation": "T"}); err != nil || fmt.Sprint(ddl) != `[DROP TABLE "S"."T";]` {
		t.Fatalf("the new DDL object: %v, %v", ddl, err)
	}
	// No row for the server version is an error.
	f = changedFile(t, func(doc map[string]interface{}) {
		for _, q := range doc["queries"].([]interface{}) {
			if row := q.(map[string]interface{}); row["key"] == "tables" {
				row["max_nps"] = "11.2"
			}
		}
	})
	cat, err = OpenFile(ctx, fakeDB(t, withVersion("12.0", func(string, []driver.Value) (*fakeAnswer, error) {
		t.Error("a query reached the server")
		return answer(tableColumns), nil
	})), f)
	if err != nil {
		t.Fatal(err)
	}
	if rows, err := cat.Tables(ctx, "", "", ""); err == nil || rows != nil || !strings.Contains(err.Error(), "no active row") {
		t.Fatalf("no row for NPS 12: %v, %v", rows, err)
	}
}

func TestLoadRefusesABrokenFile1012(t *testing.T) {
	if _, err := Load([]byte("{")); err == nil {
		t.Error("broken JSON: no error")
	}
	if _, err := Load([]byte(`{"queries": []}`)); err == nil {
		t.Error("no queries: no error")
	}
	for name, change := range map[string]func(q map[string]interface{}){
		"an unknown param kind": func(q map[string]interface{}) {
			q["params"] = []interface{}{map[string]interface{}{"name": "x", "kind": "raw"}}
		},
		"no rule_order":       func(q map[string]interface{}) { delete(q, "rule_order") },
		"no is_active":        func(q map[string]interface{}) { delete(q, "is_active") },
		"a wrong version":     func(q map[string]interface{}) { q["min_nps"] = "seven" },
		"a wrong empty_means": func(q map[string]interface{}) { q["empty_means"] = "maybe" },
		"no columns":          func(q map[string]interface{}) { q["columns"] = []interface{}{} },
		"a param listed twice": func(q map[string]interface{}) {
			q["params"] = append(q["params"].([]interface{}), q["params"].([]interface{})[0])
		},
	} {
		var doc map[string]interface{}
		if err := json.Unmarshal(shippedFile, &doc); err != nil {
			t.Fatal(err)
		}
		change(doc["queries"].([]interface{})[2].(map[string]interface{})) // the "schemas" row
		b, _ := json.Marshal(doc)
		if _, err := Load(b); err == nil {
			t.Errorf("%s: no error", name)
		}
	}
}

func TestVersion1012(t *testing.T) {
	for text, want := range map[string]string{
		"Release 7.2.1.11-P2 [Build 7]": "7.2.1.11",
		"Release 11.2.1.10 [Build 300]": "11.2.1.10",
		"11.2":                          "11.2",
	} {
		if v, err := ParseVersion(text); err != nil || v.String() != want {
			t.Errorf("%q: %v, %v", text, v, err)
		}
	}
	if _, err := ParseVersion("no version here"); err == nil {
		t.Error("a text with no version: no error")
	}
	// A server that gives no version fails Open.
	_, err := Open(ctx, fakeDB(t, func(string, []driver.Value) (*fakeAnswer, error) {
		return answer(versionColumns, []driver.Value{"NPS"}), nil
	}))
	if err == nil {
		t.Error("Open with no version in the answer: no error")
	}
	_, err = Open(ctx, fakeDB(t, func(string, []driver.Value) (*fakeAnswer, error) { return answer(versionColumns), nil }))
	if !errors.Is(err, ErrNotFound) {
		t.Errorf("Open with no version row: %v", err)
	}
}

func TestAllDatabases1012(t *testing.T) {
	dbColumns := []string{"DATABASE", "OWNER", "OBJID", "DEFSCHEMA", "ENCODING"}
	dbs := answer(dbColumns, []driver.Value{"A", "U", "1", "S", "LATIN9"}, []driver.Value{"B", "U", "2", "S", "LATIN9"})
	// The cross-database view answers.
	cat := open1012(t, func(q string, _ []driver.Value) (*fakeAnswer, error) {
		if !strings.Contains(q, "FROM _v_table_xdb ") {
			return nil, fmt.Errorf("unexpected query %s", q)
		}
		return answer(tableColumns, tableRow("T1", "TABLE")), nil
	})
	if rows, err := cat.QueryAllDatabases(ctx, "tables", nil); err != nil || len(rows) != 1 {
		t.Fatalf("xdb: %v, %v", rows, err)
	}
	// NPS refuses the cross-database view: each database in turn.
	var asked []string
	refuse := func(failB bool) fakeHandler {
		return func(q string, _ []driver.Value) (*fakeAnswer, error) {
			switch {
			case strings.Contains(q, "_v_table_xdb"):
				return nil, errors.New("ERROR:  Permission denied on \"_V_TABLE_XDB\"")
			case strings.Contains(q, "FROM _v_database"):
				return dbs, nil
			case strings.Contains(q, `FROM "A".._v_table `):
				asked = append(asked, "A")
				return answer(tableColumns, tableRow("TA", "TABLE")), nil
			case strings.Contains(q, `FROM "B".._v_table `):
				asked = append(asked, "B")
				if failB {
					return nil, errors.New("ERROR:  permission denied for database B")
				}
				return answer(tableColumns, tableRow("TB", "TABLE")), nil
			}
			return nil, fmt.Errorf("unexpected query %s", q)
		}
	}
	rows, err := open1012(t, refuse(false)).QueryAllDatabases(ctx, "tables", nil)
	if err != nil || len(rows) != 2 || rows[0].String("tablename") != "TA" || rows[1].String("tablename") != "TB" {
		t.Fatalf("each database in turn: %v, %v (asked %v)", rows, err, asked)
	}
	// One database refuses: the whole call fails. A part is never the answer.
	rows, err = open1012(t, refuse(true)).QueryAllDatabases(ctx, "tables", nil)
	if err == nil || rows != nil || !strings.Contains(err.Error(), `"B"`) {
		t.Fatalf("one database refuses: %v, %v", rows, err)
	}
	// A query with no cross-database view, and a database parameter.
	if _, err := cat.QueryAllDatabases(ctx, "table", Params{"schema": "S", "relation": "T"}); err == nil {
		t.Error("a query with no xdb_view: no error")
	}
	if _, err := cat.QueryAllDatabases(ctx, "tables", Params{"database": "A"}); err == nil {
		t.Error("a database parameter: no error")
	}
}

func TestQuoteAndEscape1012(t *testing.T) {
	if got := QuoteIdent(`a"b`); got != `"a""b"` {
		t.Errorf("QuoteIdent: %s", got)
	}
	if got := QuoteLiteral(`it's`); got != `'it''s'` {
		t.Errorf("QuoteLiteral: %s", got)
	}
	if got := EscapeLike(`A_B%C\D`); got != `A\_B\%C\\D` {
		t.Errorf("EscapeLike: %s", got)
	}
}
