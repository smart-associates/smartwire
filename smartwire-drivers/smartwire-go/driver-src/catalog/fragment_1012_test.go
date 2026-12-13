package catalog

// Offline tests of the raw-value checks of the DDL renderer (#1012,
// security review): a column default, a view definition or a procedure
// body of an object that another user owns must not end its place in the
// DDL text. No appliance.

import (
	"database/sql/driver"
	"errors"
	"strings"
	"testing"
)

func TestCheckFragment1012(t *testing.T) {
	good := []string{
		"", "0", "NOW()", `'x'::"NVARCHAR"`, `'it''s \ ; x'::"NVARCHAR"`, `"a;b" + 1`, "CHARACTER VARYING(20)",
		"1 /* a ; b */ + 2", "1 -- c ; d\n + 2", "1 -- c\r + 2", `''`, `'--'`, `'/*'`,
		// NPS block comments nest: the ';' and the quote are inside one comment.
		"0 /* a /* b */ ; */ + 1", "0 /* a /* b */ ' */ + 1", "0 /* /* /* ; */ ; */ ; */",
	}
	for _, s := range good {
		if err := CheckFragment(s, false); err != nil {
			t.Errorf("%q: %v", s, err)
		}
	}
	bad := map[string]string{
		"0; DROP TABLE T":        "';'",
		";":                      "';'",
		"SELECT 1;":              "';'", // a final ';' is refused unless it is allowed
		"'abc":                   "string literal with no end",
		"'it''s":                 "string literal with no end",
		`"abc`:                   "quoted name with no end",
		"0 /* x":                 "block comment with no end",
		"0 /* a /* b */":         "block comment with no end", // opened twice, closed once
		"0 /* /* /* x */ */":     "block comment with no end",
		"0 /* a /* b */ */ ; 1":  "';'", // the ';' after the outer end is code
		"0 /* a /* b */ */ 'x":   "string literal with no end",
		"0 -- x":                 "-- comment that runs to the end",
		"0 --":                   "-- comment that runs to the end",
		"a\x00b":                 "NUL",
		"'a' ; 'b'":              "';'",
		"1 /* c */ ; 2":          "';'",
		"1 -- c\n; DROP TABLE T": "';'",
		"1 -- c\r; DROP TABLE T": "';'", // NPS ends a -- comment at a carriage return too
	}
	for s, want := range bad {
		if err := CheckFragment(s, false); err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%q: %v, want an error with %q", s, err, want)
		}
	}
	// With finalSemicolon, only one ';' at the end is allowed.
	for _, s := range []string{"SELECT 1;", "SELECT ';' FROM T;\n", "SELECT 1"} {
		if err := CheckFragment(s, true); err != nil {
			t.Errorf("final ';' allowed, %q: %v", s, err)
		}
	}
	for _, s := range []string{"SELECT 1; DROP TABLE T;", "SELECT 1;;", "SELECT 1; -- x\n", "SELECT 1; /* x */"} {
		if err := CheckFragment(s, true); err == nil {
			t.Errorf("final ';' allowed, %q: no error", s)
		}
	}
}

func refused(t *testing.T, what string, ddl []string, err error) {
	t.Helper()
	if !errors.Is(err, ErrUnsafeDDL) || ddl != nil {
		t.Errorf("%s: DDL %q, error %v; want ErrUnsafeDDL and no DDL", what, ddl, err)
	}
}

func TestDDLRefusesAColumnDefaultThatEndsItsPlace1012(t *testing.T) {
	render := func(def string) ([]string, error) {
		cols := [][]driver.Value{columnRow(1, "ID", "INTEGER", false, def)}
		cat := open1012(t, ddlServer(t, map[string][][]driver.Value{"_v_table": {tableRow("T", "TABLE")}, "_v_relation_column": cols}))
		return cat.TableDDL(ctx, "", "S", "T")
	}
	for _, def := range []string{
		"0); DROP TABLE VICTIM; CREATE TABLE X (A INTEGER",
		"0 -- the rest of the line is gone",
		"0 /* the rest of the statement is gone",
		"'no end",
		`"no end`,
		"0;", // a final ';' is for the end of a statement only
	} {
		ddl, err := render(def)
		refused(t, def, ddl, err)
	}
	// A default with a quote, a backslash and a ';' inside its literal is
	// data: it renders unchanged.
	ddl, err := render(`'it''s \ ; x'::"NVARCHAR"`)
	if err != nil || len(ddl) != 1 || !strings.Contains(ddl[0], `"ID" INTEGER DEFAULT 'it''s \ ; x'::"NVARCHAR"`+"\n)") {
		t.Fatalf("a default with special characters: %q, %v", ddl, err)
	}
	// The type text is a raw value too.
	cols := [][]driver.Value{columnRow(1, "ID", "INTEGER); DROP TABLE VICTIM; --", false, nil)}
	cat := open1012(t, ddlServer(t, map[string][][]driver.Value{"_v_table": {tableRow("T", "TABLE")}, "_v_relation_column": cols}))
	ddl, err = cat.TableDDL(ctx, "", "S", "T")
	refused(t, "a type text with a ';'", ddl, err)
}

func viewServer(t *testing.T, definition string) *Catalog {
	return viewServerOfType(t, definition, "VIEW")
}

func viewServerOfType(t *testing.T, definition, objtype string) *Catalog {
	return open1012(t, func(q string, _ []driver.Value) (*fakeAnswer, error) {
		return answer(columnsOf(t, q), []driver.Value{"DB1", "S", "V", "U", nil, definition, objtype}), nil
	})
}

// _v_view also lists a materialized, system and management view for an
// ADMIN user. The view rule must refuse them: no CREATE VIEW.
func TestDDLRefusesAViewThatIsNotPlain(t *testing.T) {
	for _, objtype := range []string{"MATERIALIZED VIEW", "SYSTEM VIEW", "MANAGEMENT VIEW"} {
		ddl, err := viewServerOfType(t, "SELECT 1;", objtype).ViewDDL(ctx, "", "S", "V")
		if err == nil || len(ddl) != 0 || !strings.Contains(err.Error(), "not rendered as CREATE VIEW") {
			t.Fatalf("%s: DDL %q, error %v; want the guard refusal and no DDL", objtype, ddl, err)
		}
	}
}

func TestDDLRefusesAViewDefinitionWithASecondStatement1012(t *testing.T) {
	for _, def := range []string{
		"SELECT 1; DROP TABLE VICTIM;",
		"SELECT 1;;",
		"SELECT 'no end;",
		"SELECT 1 /* no end;",
		"SELECT 1 -- no line end;",
	} {
		ddl, err := viewServer(t, def).ViewDDL(ctx, "", "S", "V")
		refused(t, def, ddl, err)
	}
	// NPS keeps the definition with one ';' at its end; a ';' in a literal
	// is data.
	def := `SELECT 'it''s \ ; x'::VARCHAR(20) AS C FROM S.T;`
	ddl, err := viewServer(t, def).ViewDDL(ctx, "", "S", "V")
	if err != nil || len(ddl) != 1 || ddl[0] != "CREATE OR REPLACE VIEW \"S\".\"V\" AS\n"+def {
		t.Fatalf("a view with a literal: %q, %v", ddl, err)
	}
}

func TestDDLRefusesAProcedureBodyWithEndProc1012(t *testing.T) {
	render := func(body string) ([]string, error) {
		cat := open1012(t, func(q string, _ []driver.Value) (*fakeAnswer, error) {
			return answer(columnsOf(t, q), []driver.Value{"DB1", "S", "P", "P(INTEGER)", "(INTEGER)", "INTEGER", false, false, "U", nil, body}), nil
		})
		return cat.ProcedureDDL(ctx, "", "S", "P", "(INTEGER)")
	}
	for _, body := range []string{
		"\nBEGIN RETURN 1; END;\nEND_PROC; DROP TABLE VICTIM; CREATE PROCEDURE X() RETURNS INT LANGUAGE NZPLSQL AS BEGIN_PROC BEGIN RETURN 1; END;\n",
		"\nBEGIN RETURN 1; END;\nend_proc; DROP TABLE VICTIM;",
		"\nBEGIN\n  -- End_Proc\n  RETURN 1;\nEND;\n",
		"\nBEGIN RETURN 'XEND_PROCX'; END;\n",
	} {
		ddl, err := render(body)
		refused(t, body, ddl, err)
	}
	// A body is not SQL text: quotes, comments and ';' in it are its own.
	body := "\nBEGIN\n  -- it's a comment; no end\n  RETURN 1; /* open\nEND;\n"
	ddl, err := render(body)
	if err != nil || len(ddl) != 1 || !strings.Contains(ddl[0], "BEGIN_PROC"+body+"END_PROC;") {
		t.Fatalf("a body with quotes and comments: %q, %v", ddl, err)
	}
	// The other raw values of the procedure rule are SQL text.
	cat := open1012(t, func(q string, _ []driver.Value) (*fakeAnswer, error) {
		return answer(columnsOf(t, q), []driver.Value{"DB1", "S", "P", "P(INTEGER)", "(INTEGER)", "INTEGER; DROP TABLE VICTIM", false, false, "U", nil, body}), nil
	})
	ddl, err = cat.ProcedureDDL(ctx, "", "S", "P", "(INTEGER)")
	refused(t, "a RETURNS text with a ';'", ddl, err)
}
