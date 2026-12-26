package catalog

// Offline tests of the name rule (contract section 5.1): a named function
// folds a plain name and a plain LIKE pattern with the identifier_case of
// the server, and keeps the case of a name in double quotes. No appliance.

import (
	"database/sql/driver"
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"reflect"
	"strings"
	"testing"
	"unicode"
	"unicode/utf8"
)

func TestFoldName(t *testing.T) {
	f, err := Shipped()
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct{ icase, name, want string }{
		{"UPPERCASE", "admin", "ADMIN"},
		{"UPPERCASE", "Admin_1", "ADMIN_1"},
		{"LOWERCASE", "ADMIN", "admin"},
		{"LOWERCASE", "Admin_1", "admin_1"},
		// NPS stores icx_straße as ICX_STRAßE: no SS.
		{"UPPERCASE", "icx_straße", "ICX_STRAßE"},
		{"UPPERCASE", "café", "CAFÉ"},
		// The dotted capital I has a lower case of two characters: it stays.
		{"LOWERCASE", "İX", "İx"},
		{"UPPERCASE", "O'Brien", "O'BRIEN"},
		{"UPPERCASE", "", ""},
		// A name in double quotes keeps its case, and needs no case.
		{"UPPERCASE", `"admin"`, "admin"},
		{"", `"Admin"`, "Admin"},
		{"nonsense", `"Admin"`, "Admin"},
		{"UPPERCASE", `"a""b"`, `a"b`},
		{"UPPERCASE", `"O'Brien"`, "O'Brien"},
		{"UPPERCASE", `"a%_b"`, "a%_b"},
	} {
		got, err := f.FoldName(c.icase, c.name)
		if err != nil || got != c.want {
			t.Errorf("%s %q: %q, %v; want %q", c.icase, c.name, got, err, c.want)
		}
	}
	for _, c := range []struct{ icase, name string }{
		{"UPPERCASE", `"`},
		{"UPPERCASE", `"abc`},
		{"UPPERCASE", `"a"b"`},
		{"UPPERCASE", `"a"x"`},
		{"UPPERCASE", `""`},     // a name with no character
		{"UPPERCASE", `"abc""`}, // the last quote is half of a doubled quote
		{"MIXED", "admin"},      // the file has no row for this case
		{"", "admin"},           // no case at all
		{"uppercase", "admin"},  // the case is exact
		{"UPPERCASE", "a\xffb"}, // not UTF-8
	} {
		if got, err := f.FoldName(c.icase, c.name); err == nil {
			t.Errorf("%s %q: %q, want an error", c.icase, c.name, got)
		}
	}
}

// The fold is data: a row of the file chooses it. A file with a changed
// row changes the result with no change of code (an INSERT or UPDATE of a
// row, not a deploy).
func TestFoldIsDataOfTheFile(t *testing.T) {
	var doc map[string]interface{}
	if err := json.Unmarshal(shippedFile, &doc); err != nil {
		t.Fatal(err)
	}
	rows := doc["identifier_folds"].(map[string]interface{})["rows"].([]interface{})
	// A new row for a case that the shipped file does not have.
	rows = append(rows, map[string]interface{}{"rule_order": 30, "is_active": true, "status": "enabled",
		"identifier_case": "SHOUTING", "fold": "upper", "source": "test", "first_seen": "2026-12-13"})
	// The shipped LOWERCASE row is switched off: the case is unknown then.
	rows[1].(map[string]interface{})["is_active"] = false
	doc["identifier_folds"].(map[string]interface{})["rows"] = rows
	b, _ := json.Marshal(doc)
	f, err := Load(b)
	if err != nil {
		t.Fatal(err)
	}
	if got, err := f.FoldName("SHOUTING", "abc"); err != nil || got != "ABC" {
		t.Errorf("a new row: %q, %v", got, err)
	}
	if got, err := f.FoldName("LOWERCASE", "ABC"); err == nil {
		t.Errorf("a row that is switched off still folds: %q", got)
	}
	// A row with an unknown fold is a broken file.
	rows[0].(map[string]interface{})["fold"] = "title"
	b, _ = json.Marshal(doc)
	if _, err := Load(b); err == nil {
		t.Error("Load accepted a fold that the driver does not have")
	}
}

// foldTestServer answers each catalog query with no row (identifier_case
// and the version come from withServer) and keeps what it saw.
func foldTestServer(t *testing.T, icase string, reads *int, seen *[]recorded) *Catalog {
	t.Helper()
	h := func(q string, args []driver.Value) (*fakeAnswer, error) {
		*seen = append(*seen, recorded{q, args})
		return answer(columnsOf(t, q)), nil
	}
	cat, err := Open(ctx, fakeDB(t, withServer("11.2.1.10", icase, reads, h)))
	if err != nil {
		t.Fatal(err)
	}
	return cat
}

// Each named function folds its plain names and patterns. The names here
// are lower case and share no word with the SQL of the file.
func TestNamedFunctionsFoldPlainNames(t *testing.T) {
	calls := map[string]func(*Catalog) error{
		"Databases":    func(c *Catalog) error { _, err := c.Databases(ctx, "zqdb%"); return err },
		"Schemas":      func(c *Catalog) error { _, err := c.Schemas(ctx, "zqdb", "zqsch%"); return err },
		"Tables":       func(c *Catalog) error { _, err := c.Tables(ctx, "zqdb", "zqsch%", "zqobj%"); return err },
		"Table":        func(c *Catalog) error { _, err := c.Table(ctx, "zqdb", "zqsch", "zqobj"); return err },
		"Views":        func(c *Catalog) error { _, err := c.Views(ctx, "zqdb", "zqsch%", "zqobj%"); return err },
		"Columns":      func(c *Catalog) error { _, err := c.Columns(ctx, "zqdb", "zqsch", "zqobj"); return err },
		"Procedures":   func(c *Catalog) error { _, err := c.Procedures(ctx, "zqdb", "zqsch%", "zqobj%"); return err },
		"Synonyms":     func(c *Catalog) error { _, err := c.Synonyms(ctx, "zqdb", "zqsch%", "zqobj%"); return err },
		"Sequences":    func(c *Catalog) error { _, err := c.Sequences(ctx, "zqdb", "zqsch%", "zqobj%"); return err },
		"PrimaryKey":   func(c *Catalog) error { _, err := c.PrimaryKey(ctx, "zqdb", "zqsch", "zqobj"); return err },
		"UniqueKeys":   func(c *Catalog) error { _, err := c.UniqueKeys(ctx, "zqdb", "zqsch", "zqobj"); return err },
		"ForeignKeys":  func(c *Catalog) error { _, err := c.ForeignKeys(ctx, "zqdb", "zqsch", "zqobj"); return err },
		"Referencing":  func(c *Catalog) error { _, err := c.ReferencingKeys(ctx, "zqdb", "zqsch", "zqobj"); return err },
		"Keys":         func(c *Catalog) error { _, err := c.Keys(ctx, "zqdb", "zqsch", "zqobj"); return err },
		"Distribution": func(c *Catalog) error { _, err := c.DistributionColumns(ctx, "zqdb", "zqsch", "zqobj"); return err },
		"Organize":     func(c *Catalog) error { _, err := c.OrganizeColumns(ctx, "zqdb", "zqsch", "zqobj"); return err },
		"TableDDL":     func(c *Catalog) error { _, err := c.TableDDL(ctx, "zqdb", "zqsch", "zqobj"); return err },
		"ViewDDL":      func(c *Catalog) error { _, err := c.ViewDDL(ctx, "zqdb", "zqsch", "zqobj"); return err },
		"ProcedureDDL": func(c *Catalog) error {
			_, err := c.ProcedureDDL(ctx, "zqdb", "zqsch", "zqobj", "(INTEGER)")
			return err
		},
		"SynonymDDL":  func(c *Catalog) error { _, err := c.SynonymDDL(ctx, "zqdb", "zqsch", "zqobj"); return err },
		"SequenceDDL": func(c *Catalog) error { _, err := c.SequenceDDL(ctx, "zqdb", "zqsch", "zqobj"); return err },
		"ExternalTable": func(c *Catalog) error {
			_, err := c.ExternalTable(ctx, "zqdb", "zqsch", "zqobj")
			return err
		},
		"ExternalTableDDL": func(c *Catalog) error { _, err := c.ExternalTableDDL(ctx, "zqdb", "zqsch", "zqobj"); return err },
		"TableSizes":       func(c *Catalog) error { _, err := c.TableSizes(ctx, "zqdb", "zqsch%", "zqobj%"); return err },
		"Sessions":         func(c *Catalog) error { _, err := c.Sessions(ctx, "zqusr%", "zqdb%"); return err },
		"QueryHistory":     func(c *Catalog) error { _, err := c.QueryHistory(ctx, "zqusr%", "zqdb%"); return err },
		"Users":            func(c *Catalog) error { _, err := c.Users(ctx, "zqusr%"); return err },
		"Groups":           func(c *Catalog) error { _, err := c.Groups(ctx, "zqgrp%"); return err },
		"GroupMembers":     func(c *Catalog) error { _, err := c.GroupMembers(ctx, "zqgrp%", "zqusr%"); return err },
		"Functions":        func(c *Catalog) error { _, err := c.Functions(ctx, "zqdb", "zqsch%", "zqobj%"); return err },
		"Aggregates":       func(c *Catalog) error { _, err := c.Aggregates(ctx, "zqdb", "zqsch%", "zqobj%"); return err },
		"Objects":          func(c *Catalog) error { _, err := c.Objects(ctx, "zqdb", "zqsch%", "zqobj%", "VIEW"); return err },
		"ExportDDL":        func(c *Catalog) error { _, err := c.ExportDDL(ctx, "zqdb", "zqsch", nil); return err },
	}
	for name, call := range calls {
		var seen []recorded
		var reads int
		cat := foldTestServer(t, "UPPERCASE", &reads, &seen)
		_ = call(cat) // a Table with no row is an error; only the queries matter here
		if len(seen) == 0 {
			t.Errorf("%s: no query reached the server", name)
			continue
		}
		var sent strings.Builder
		for _, r := range seen {
			fmt.Fprintf(&sent, "%s %v\n", r.sql, r.args)
		}
		text := sent.String()
		if strings.Contains(text, "zq") {
			t.Errorf("%s: a plain name went to the server unfolded:\n%s", name, text)
		}
		if !strings.Contains(text, "ZQ") {
			t.Errorf("%s: no folded name in the queries:\n%s", name, text)
		}
		if reads != 1 {
			t.Errorf("%s: %d reads of identifier_case, want 1", name, reads)
		}
	}
}

// ProcedureDDL passes the arguments text as it is. The procedure source
// of the call is the first query that has it.
func TestProcedureArgumentsAreNotFolded(t *testing.T) {
	var seen []recorded
	cat := foldTestServer(t, "UPPERCASE", nil, &seen)
	_, _ = cat.ProcedureDDL(ctx, "", "s", "p", "(integer, character varying(20))")
	found := false
	for _, r := range seen {
		for _, a := range r.args {
			if a == "(integer, character varying(20))" {
				found = true
			}
			if a == "(INTEGER, CHARACTER VARYING(20))" {
				t.Errorf("the arguments were folded: %v", r.args)
			}
		}
	}
	if !found {
		t.Errorf("the arguments did not reach the server as they are: %v", seen)
	}
}

// A name in double quotes keeps its case, and a call with only quoted
// names sends no identifier_case query.
func TestQuotedNamesKeepTheirCaseAndNeedNoCase(t *testing.T) {
	var seen []recorded
	var reads int
	cat := foldTestServer(t, "UPPERCASE", &reads, &seen)
	_, _ = cat.Columns(ctx, `"MyDb"`, `"my_sch"`, `"We""ird"`)
	if reads != 0 {
		t.Fatalf("%d identifier_case reads for a call of quoted names, want 0", reads)
	}
	if len(seen) != 1 || !strings.Contains(seen[0].sql, `FROM "MyDb".._v_relation_column`) ||
		!reflect.DeepEqual(seen[0].args, []driver.Value{"my_sch", `We"ird`}) {
		t.Fatalf("queries: %v", seen)
	}
	// A plain name in a later call reads it, once.
	_, _ = cat.Columns(ctx, "", `"my_sch"`, "plain")
	_, _ = cat.Columns(ctx, "", "plain", "plain")
	if reads != 1 {
		t.Fatalf("%d identifier_case reads, want 1 for one Catalog", reads)
	}
}

// On a LOWERCASE server a plain name folds to lower case.
func TestLowercaseServerFoldsToLower(t *testing.T) {
	var seen []recorded
	cat := foldTestServer(t, "LOWERCASE", nil, &seen)
	_, _ = cat.Columns(ctx, "", "Sch", "TAB")
	if len(seen) != 1 || !reflect.DeepEqual(seen[0].args, []driver.Value{"sch", "tab"}) {
		t.Fatalf("queries: %v", seen)
	}
}

// An identifier_case that the file has no row for is an error before any
// catalog query of the call, never a guess.
func TestUnknownIdentifierCaseIsAnError(t *testing.T) {
	var seen []recorded
	cat := foldTestServer(t, "MIXED", nil, &seen)
	_, err := cat.Columns(ctx, "", "sch", "tab")
	if err == nil || !strings.Contains(err.Error(), "identifier_case") || len(seen) != 0 {
		t.Fatalf("error %v, queries %v", err, seen)
	}
	// A fully quoted call needs no case: it still works.
	if _, err := cat.Columns(ctx, "", `"sch"`, `"tab"`); err == nil || len(seen) != 1 {
		// the fake gives no row, so ErrNotFound is the right error
		t.Fatalf("a quoted call: error %v, queries %v", err, seen)
	} else if !errors.Is(err, ErrNotFound) {
		t.Fatalf("a quoted call: %v", err)
	}
}

// A broken identifier_case answer is an error, not a default.
func TestBrokenIdentifierCaseAnswer(t *testing.T) {
	for name, rows := range map[string][][]driver.Value{"no row": nil, "two rows": {{"UPPERCASE"}, {"UPPERCASE"}}, "NULL": {{nil}}} {
		h := func(q string, args []driver.Value) (*fakeAnswer, error) {
			switch q {
			case "SELECT version() AS version":
				return answer(versionColumns, []driver.Value{"Release 11.2.1.10 [Build 1]"}), nil
			case "SELECT identifier_case":
				return answer([]string{"IDENTIFIER_CASE"}, rows...), nil
			}
			t.Fatalf("%s: the catalog query %q went to the server", name, q)
			return nil, nil
		}
		cat, err := Open(ctx, fakeDB(t, h))
		if err != nil {
			t.Fatal(err)
		}
		if _, err := cat.Columns(ctx, "", "sch", "tab"); err == nil {
			t.Errorf("%s: no error", name)
		}
	}
}

// Query is the generic entry: it does not fold and does not read the
// identifier_case.
func TestGenericQueryDoesNotFold(t *testing.T) {
	var seen []recorded
	var reads int
	cat := foldTestServer(t, "UPPERCASE", &reads, &seen)
	_, _ = cat.Query(ctx, "columns", Params{"schema": "sch", "relation": "tab"})
	if reads != 0 || len(seen) != 1 || !reflect.DeepEqual(seen[0].args, []driver.Value{"sch", "tab"}) {
		t.Fatalf("reads %d, queries %v", reads, seen)
	}
}

// A name that is not text is an error, not the text of a number.
func TestNamedFunctionRefusesANameThatIsNotText(t *testing.T) {
	var seen []recorded
	cat := foldTestServer(t, "UPPERCASE", nil, &seen)
	if _, err := cat.DDL(ctx, "table", Params{"schema": 7, "relation": "T"}); err == nil || len(seen) != 0 {
		t.Fatalf("error %v, queries %v", err, seen)
	}
}

// The export folds the schema once. The objects that it lists carry the
// names as the server stores them: a stored mixed case name is not folded
// again when its DDL is read.
func TestExportDoesNotFoldListedNames(t *testing.T) {
	cols := [][]driver.Value{columnRow(1, "ID", "INTEGER", true, nil)}
	var seen []recorded
	cat := open1012(t, exportServer(t, &seen, oneSchema, map[string][][]driver.Value{
		"_v_table": {tableRow("mixed_Tab", "TABLE")}, "_v_relation_column": cols}))
	seen = nil
	if _, err := cat.ExportDDL(ctx, "", "s", []string{"table"}); err != nil {
		t.Fatal(err)
	}
	stored, folded := 0, 0
	for _, r := range seen {
		for _, a := range r.args {
			switch a {
			case "mixed_Tab":
				stored++
			case "MIXED_TAB":
				folded++
			}
		}
	}
	if stored == 0 || folded != 0 {
		t.Fatalf("stored name sent %d times, folded name %d times; queries %v", stored, folded, seen)
	}
	if seen[0].args[len(seen[0].args)-1] == nil || !strings.Contains(seen[0].sql, "_v_schema") {
		t.Fatalf("the first query must be the check of the schema: %v", seen[0])
	}
	if seen[0].args[0] != "S" {
		t.Fatalf("the schema s must fold to S: %v", seen[0].args)
	}
}

// A schema that is not found is an error that says how the name is read.
// The check wants the exact name: a LIKE match of another name does not
// count (the check list query matches with LIKE).
func TestExportSchemaCheckWantsTheExactName(t *testing.T) {
	h := func(q string, args []driver.Value) (*fakeAnswer, error) {
		a := answer(columnsOf(t, q))
		if strings.Contains(q, "_v_schema ") {
			a.rows = [][]driver.Value{{"DB1", "OTHER", "U", int64(1)}}
		}
		return a, nil
	}
	cat, err := Open(ctx, fakeDB(t, withVersion("11.2.1.10", h)))
	if err != nil {
		t.Fatal(err)
	}
	_, err = cat.ExportDDL(ctx, "", "admin", nil)
	if err == nil || !errors.Is(err, ErrNotFound) || !strings.Contains(err.Error(), `"ADMIN"`) {
		t.Fatalf("error %v, want ErrNotFound that names ADMIN", err)
	}
	// "admin" in quotes is the lower case name: also not found.
	_, err = cat.ExportDDL(ctx, "", `"admin"`, nil)
	if err == nil || !errors.Is(err, ErrNotFound) || !strings.Contains(err.Error(), `"admin"`) {
		t.Fatalf("error %v, want ErrNotFound that names admin", err)
	}
}

// The tables of multiCharForm are the full case mapping of Unicode that
// Python uses. The test asks python3 for every character whose upper or
// lower form is not one character, and for the fold of every character
// that has a case. A difference is a defect of the table or of the fold.
// goAssigned reports whether the Unicode tables of this Go (unicode.Version)
// assign the code point. unicode.C also holds unassigned code points, so
// the test names its assigned parts Cc, Cf, Co and Cs one by one.
func goAssigned(r rune) bool {
	return unicode.In(r, unicode.L, unicode.M, unicode.N, unicode.P,
		unicode.S, unicode.Z, unicode.Cc, unicode.Cf, unicode.Co, unicode.Cs)
}

// allGoAssigned reports whether Go assigns every code point of the forms.
// A newer Unicode can give an old letter a new case partner (U+019B and
// U+A7DC in Unicode 16): the Go tables cannot know that mapping either.
func allGoAssigned(forms []string) bool {
	for _, f := range forms {
		for _, r := range f {
			if !goAssigned(r) {
				return false
			}
		}
	}
	return true
}

func TestFoldTableMatchesPython(t *testing.T) {
	python, err := exec.LookPath("python3")
	if err != nil {
		t.Skip("no python3 on this machine")
	}
	script := `
import json, sys
out = {"multi_upper": [], "multi_lower": [], "cased": {}}
for c in range(0x110000):
    if 0xD800 <= c <= 0xDFFF:
        continue
    ch = chr(c)
    u, l = ch.upper(), ch.lower()
    if len(u) != 1:
        out["multi_upper"].append(c)
    if len(l) != 1:
        out["multi_lower"].append(c)
    if len(u) == 1 and u != ch or len(l) == 1 and l != ch:
        out["cased"][c] = [u if len(u) == 1 else ch, l if len(l) == 1 else ch]
json.dump(out, sys.stdout)
`
	raw, err := exec.Command(python, "-I", "-c", script).Output()
	if err != nil {
		t.Skipf("python3 did not run: %v", err)
	}
	var generic struct {
		MultiUpper []int               `json:"multi_upper"`
		MultiLower []int               `json:"multi_lower"`
		Cased      map[string][]string `json:"cased"`
	}
	if err := json.Unmarshal(raw, &generic); err != nil {
		t.Fatal(err)
	}
	// The Unicode version of this python3 can differ from the one of the Go
	// tables. A character that python3 does not know as multi-character
	// but the table holds is a difference to report; so is the reverse.
	// A code point that Go does not assign (a python3 with a newer Unicode
	// than unicode.Version) is not compared: the Go tables cannot know it.
	have := func(set map[rune]bool, l []int) (missing, extra []rune) {
		want := map[rune]bool{}
		for _, c := range l {
			if !goAssigned(rune(c)) {
				continue
			}
			want[rune(c)] = true
			if !set[rune(c)] {
				missing = append(missing, rune(c))
			}
		}
		for r := range set {
			if !want[r] {
				extra = append(extra, r)
			}
		}
		return
	}
	if m, e := have(multiUpper, generic.MultiUpper); len(m)+len(e) > 0 {
		t.Errorf("multiUpper: python3 has %U more, the table has %U more", m, e)
	}
	if m, e := have(multiLower, generic.MultiLower); len(m)+len(e) > 0 {
		t.Errorf("multiLower: python3 has %U more, the table has %U more", m, e)
	}
	f, _ := Shipped()
	n := 0
	for key, forms := range generic.Cased {
		var c int
		fmt.Sscanf(key, "%d", &c)
		r := rune(c)
		if !utf8.ValidRune(r) || !goAssigned(r) || !allGoAssigned(forms) {
			continue
		}
		up, err1 := f.FoldName("UPPERCASE", string(r))
		lo, err2 := f.FoldName("LOWERCASE", string(r))
		if err1 != nil || err2 != nil {
			t.Fatal(err1, err2)
		}
		if up != forms[0] || lo != forms[1] {
			t.Errorf("%U: Go folds to %q and %q, python3 gives %q and %q", r, up, lo, forms[0], forms[1])
			if n++; n > 20 {
				t.Fatal("too many differences")
			}
		}
	}
}
