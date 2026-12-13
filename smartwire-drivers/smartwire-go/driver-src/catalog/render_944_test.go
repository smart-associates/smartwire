package catalog

// Offline tests of the render hardening (#944 and #1012): every refusal of
// the renderer for text that another user owns, with a file that a test
// changes by a row (the rules are data). The cases follow the Python
// reference test catalog_944_test.py. No appliance.

import (
	"database/sql/driver"
	"encoding/json"
	"strings"
	"testing"
)

// fileWith returns the shipped file after change edited its ddl rules.
func fileWith(t *testing.T, change func(ddl map[string]interface{})) *File {
	t.Helper()
	var doc map[string]interface{}
	if err := json.Unmarshal(shippedFile, &doc); err != nil {
		t.Fatal(err)
	}
	change(doc["ddl"].(map[string]interface{}))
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

func objectRule(ddl map[string]interface{}, name string) map[string]interface{} {
	for _, o := range ddl["objects"].([]interface{}) {
		if o.(map[string]interface{})["object"] == name {
			return o.(map[string]interface{})
		}
	}
	panic("no DDL object " + name)
}

func catalogWith(t *testing.T, f *File, h fakeHandler) *Catalog {
	t.Helper()
	cat, err := OpenFile(ctx, fakeDB(t, withVersion("11.2.1.10", h)), f)
	if err != nil {
		t.Fatal(err)
	}
	return cat
}

// A NULL in a {field:literal} or {field:ident} placeholder is an error:
// never the text of a name, never an empty literal.
func TestNullInALiteralOrIdentifierIsAnError944(t *testing.T) {
	for _, c := range []struct{ spec, what string }{{":literal", "a literal"}, {":ident", "an identifier"}} {
		f := fileWith(t, func(ddl map[string]interface{}) {
			comment := objectRule(ddl, "view")["clauses"].(map[string]interface{})["comment"].(map[string]interface{})
			delete(comment, "if_set") // the clause is no longer left out for a NULL
			comment["template"] = "COMMENT ON VIEW {schema:ident} IS {description" + c.spec + "}"
		})
		// The description of the view is NULL (viewServer gives nil).
		cat := catalogWith(t, f, func(q string, _ []driver.Value) (*fakeAnswer, error) {
			return answer(columnsOf(t, q), []driver.Value{"DB1", "S", "V", "U", nil, "SELECT 1", "VIEW"}), nil
		})
		ddl, err := cat.ViewDDL(ctx, "", "S", "V")
		want := `DDL field "description" is NULL and cannot be ` + c.what
		if err == nil || !strings.Contains(err.Error(), want) || ddl != nil {
			t.Errorf("%s: DDL %q, error %v; want an error with %q", c.spec, ddl, err, want)
		}
	}
	// The shipped rule leaves the COMMENT out for a NULL description: no error.
	cat := viewServer(t, "SELECT 1")
	if ddl, err := cat.ViewDDL(ctx, "", "S", "V"); err != nil || len(ddl) != 1 {
		t.Errorf("the shipped view rule with a NULL description: %q, %v", ddl, err)
	}
}

// A rule that adds text after a definition with a final ';' would make a
// second statement: refused. Only a template that ends its statement may
// take a value that ends with ';'.
func TestFinalSemicolonOnlyAtTheEndOfAStatement944(t *testing.T) {
	f := fileWith(t, func(ddl map[string]interface{}) {
		rule := objectRule(ddl, "view")
		clauses := rule["clauses"].(map[string]interface{})
		clauses["tail"] = map[string]interface{}{"template": " WITH NO DATA"}
		rule["clause_order"] = []interface{}{"create", "tail", "comment"}
	})
	cat := catalogWith(t, f, func(q string, _ []driver.Value) (*fakeAnswer, error) {
		return answer(columnsOf(t, q), []driver.Value{"DB1", "S", "V", "U", nil, "SELECT 1;", "VIEW"}), nil
	})
	ddl, err := cat.ViewDDL(ctx, "", "S", "V")
	refused(t, "a final ';' before more template text", ddl, err)

	// The same holds for another template: a raw value that ends with ';'
	// in the middle of a statement.
	f = fileWith(t, func(ddl map[string]interface{}) {
		close := objectRule(ddl, "table")["clauses"].(map[string]interface{})["close"].(map[string]interface{})
		close["template"] = "\n)\n{description}"
	})
	row := tableRow("T", "TABLE")
	row[5] = "x;"
	cat = catalogWith(t, f, ddlServer(t, map[string][][]driver.Value{"_v_table": {row}, "_v_relation_column": {columnRow(1, "ID", "INTEGER", true, nil)}}))
	ddl, err = cat.TableDDL(ctx, "", "S", "T")
	refused(t, "a description with ';' in a raw clause", ddl, err)
}

// The other raw fields have the same rule: a RETURNS text, a NUL byte in a
// default and in a procedure body.
func TestOtherRawFieldsAreChecked944(t *testing.T) {
	proc := func(returns, body string) ([]string, error) {
		cat := open1012(t, func(q string, _ []driver.Value) (*fakeAnswer, error) {
			return answer(columnsOf(t, q), []driver.Value{"DB1", "S", "P", "P(INTEGER)", "(INTEGER)", returns, false, false, "U", nil, body}), nil
		})
		return cat.ProcedureDDL(ctx, "", "S", "P", "(INTEGER)")
	}
	ddl, err := proc("INTEGER;", "\nBEGIN RETURN 1; END;\n")
	refused(t, "RETURNS with a final ';' (not a statement end)", ddl, err)
	ddl, err = proc("INTEGER", "\nBEGIN\x00END;\n")
	if err == nil || !strings.Contains(err.Error(), "NUL") || ddl != nil {
		t.Errorf("a NUL in a body: %q, %v", ddl, err)
	}
	cols := [][]driver.Value{columnRow(1, "ID", "INTEGER", false, "0\x00")}
	cat := open1012(t, ddlServer(t, map[string][][]driver.Value{"_v_table": {tableRow("T", "TABLE")}, "_v_relation_column": cols}))
	ddl, err = cat.TableDDL(ctx, "", "S", "T")
	if err == nil || !strings.Contains(err.Error(), "NUL") || ddl != nil {
		t.Errorf("a NUL in a default: %q, %v", ddl, err)
	}
}

// A comment text with a NUL cannot go into a literal.
func TestNulInACommentLiteral944(t *testing.T) {
	row := tableRow("T", "TABLE")
	row[5] = "a\x00b"
	cat := open1012(t, ddlServer(t, map[string][][]driver.Value{"_v_table": {row}, "_v_relation_column": {columnRow(1, "ID", "INTEGER", true, nil)}}))
	if ddl, err := cat.TableDDL(ctx, "", "S", "T"); err == nil || ddl != nil {
		t.Errorf("a NUL in a comment: %q, %v", ddl, err)
	}
}

// A procedure body that holds the closing mark is refused when the mark
// stands after white space or in another letter case, and the check does
// not depend on the closing mark that follows the placeholder.
func TestBodyMarkRule944(t *testing.T) {
	f := fileWith(t, func(ddl map[string]interface{}) {
		clauses := objectRule(ddl, "procedure")["clauses"].(map[string]interface{})
		for _, c := range clauses {
			cm := c.(map[string]interface{})
			if tpl, ok := cm["template"].(string); ok && strings.Contains(tpl, "BEGIN_PROC{proceduresource}END_PROC") {
				// White space after the open mark, no close mark in the template.
				cm["template"] = strings.Replace(tpl, "BEGIN_PROC{proceduresource}END_PROC", "begin_proc \n{proceduresource}", 1)
			}
		}
	})
	cat := catalogWith(t, f, func(q string, _ []driver.Value) (*fakeAnswer, error) {
		return answer(columnsOf(t, q), []driver.Value{"DB1", "S", "P", "P(INTEGER)", "(INTEGER)", "INTEGER", false, false, "U", nil, "\nx end_proc DROP TABLE V\n"}), nil
	})
	ddl, err := cat.ProcedureDDL(ctx, "", "S", "P", "(INTEGER)")
	refused(t, "END_PROC in a body of a template with white space after the open mark", ddl, err)
}
