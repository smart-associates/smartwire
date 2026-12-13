package smartwire

// Offline tests of the bulk load (CATALOG-AND-LOAD.md section 7), ported
// from the Python tests bulk_load_test.py and load_review_1110_test.py.
// They use the scripted NPS session of load_fake_b2_test.go.

import (
	"context"
	"encoding/json"
	"errors"
	"math"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/catalog"
)

var bctx = context.Background()

// leftovers lists the temporary directories of the load.
func leftovers(t *testing.T) []string {
	t.Helper()
	m, _ := filepath.Glob(filepath.Join(os.TempDir(), "smartwire-load-*"))
	return m
}

func TestLoadRowsNewTableEveryKind_B2(t *testing.T) {
	before := leftovers(t)
	f := newLoadFake()
	c := loadConn(t, f, nil)
	rows := [][]any{
		{1, 1.5, Decimal("12.345"), true, Date{2024, 1, 2}, time.Date(2024, 1, 2, 3, 4, 5, 6000, time.UTC), TimeOfDay{3, 4, 5, 0}, "a|b\\N\n", []byte("\x01|\\\n\xff")},
		{int64(-9000000000), 1e-07, Decimal("-0.5"), false, Date{1, 1, 1}, time.Date(1999, 12, 31, 23, 59, 59, 0, time.UTC), TimeOfDay{}, "€你", []byte{}},
		{nil, nil, nil, nil, nil, nil, nil, nil, nil},
	}
	var cols []LoadColumn
	for _, n := range []string{"I", "F", "D", "B", "DT", "TS", "TM", "T", "BY"} {
		cols = append(cols, LoadColumn{Name: n})
	}
	res, err := LoadRows(bctx, c, "ICX_NEW", rows, &LoadOptions{Columns: cols})
	if err != nil {
		t.Fatal(err)
	}
	if res.Sent != 3 || res.Inserted != 3 || res.Rejected != 0 || !res.Created || res.Table != `"ADMIN"."ICX_NEW"` {
		t.Fatalf("result %+v", res)
	}
	want := `CREATE TABLE "ADMIN"."ICX_NEW" ("I" BIGINT, "F" DOUBLE PRECISION, "D" NUMERIC(5,3), "B" BOOLEAN, "DT" DATE, "TS" TIMESTAMP, "TM" TIME, "T" NVARCHAR(6), "BY" VARBINARY(5)) DISTRIBUTE ON RANDOM`
	if !reflect.DeepEqual(f.created, []string{want}) {
		t.Fatalf("created %q", f.created)
	}
	got := f.data[fakeKey{"ADMIN", "ICX_NEW"}]
	if got[0][0] != "1" || got[0][1] != 1.5 || got[0][2] != "12.345" || got[0][3] != true || got[0][4] != "2024-01-02" ||
		got[0][5] != "2024-01-02 03:04:05.000006" || got[0][6] != "03:04:05" {
		t.Errorf("row 1: %#v", got[0])
	}
	if got[0][7] != "a|b\\N\n" || string(got[0][8].([]byte)) != "\x01|\\\n\xff" {
		t.Errorf("row 1 text and bytes: %#v", got[0])
	}
	if got[1][0] != "-9000000000" || got[1][1] != 1e-07 || got[1][2] != "-0.5" || got[1][4] != "0001-01-01" || got[1][6] != "00:00:00" || got[1][7] != "€你" || len(got[1][8].([]byte)) != 0 {
		t.Errorf("row 2: %#v", got[1])
	}
	for i, v := range got[2] {
		if v != nil {
			t.Errorf("row 3 column %d: %#v, want NULL", i+1, v)
		}
	}
	// One transaction of its own under autocommit: CREATE and INSERT.
	w := f.sentWords()
	if !reflect.DeepEqual(w[len(w)-4:], []string{"begin", "create", "insert", "commit"}) {
		t.Fatalf("statements %q", f.sent)
	}
	if !strings.Contains(f.inserts[0], "MAXERRORS 1 ") {
		t.Fatalf("insert %q", f.inserts[0])
	}
	if f.inTx {
		t.Fatal("the transaction is still open")
	}
	if after := leftovers(t); !reflect.DeepEqual(after, before) {
		t.Fatalf("the temporary directory is left: %v", after)
	}
}

func mustFail(t *testing.T, what string, err error, want ...string) {
	t.Helper()
	if err == nil {
		t.Fatalf("%s: no error", what)
	}
	for _, w := range want {
		if !strings.Contains(err.Error(), w) {
			t.Fatalf("%s: error %q lacks %q", what, err, w)
		}
	}
}

var loadTexts = []any{nil, "", "\\", "|", "\r", "\n", "\\N", "NULL", " a ", "x\r\ny", "€Š", "a\\|b"}

func TestLoadRowsExistingTableLatin9AndUTF8_B2(t *testing.T) {
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_TXT", "TABLE", fakeDef{"ID", "INTEGER"}, fakeDef{"V", "CHARACTER VARYING(20)"}, fakeDef{"NV", "NATIONAL CHARACTER VARYING(20)"})
	c := loadConn(t, f, nil)
	var rows [][]any
	for k, s := range loadTexts {
		rows = append(rows, []any{k, s, s})
	}
	res, err := LoadRows(bctx, c, "ICX_TXT", rows, nil)
	if err != nil {
		t.Fatal(err)
	}
	if res.Inserted != int64(len(loadTexts)) || res.Created || len(f.created) != 0 {
		t.Fatalf("result %+v, created %q", res, f.created)
	}
	for k, r := range f.data[fakeKey{"ADMIN", "ICX_TXT"}] {
		if r[1] != loadTexts[k] || r[2] != loadTexts[k] {
			t.Errorf("row %d: %#v, want %#v twice", k+1, r, loadTexts[k])
		}
	}
	// The euro sign is the LATIN9 byte 0xA4 in V and UTF-8 in NV.
	if !strings.Contains(string(f.files[0]), "|\xa4\xa6|\xe2\x82\xac\xc5\xa0\n") {
		t.Fatalf("file %q", f.files[0])
	}
}

func TestLoadValueRefusalsNameRowAndColumn_B2(t *testing.T) {
	before := leftovers(t)
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_TXT", "TABLE", fakeDef{"ID", "INTEGER"}, fakeDef{"V", "VARCHAR(20)"})
	f.addTable("ADMIN", "ICX_R", "TABLE", fakeDef{"R", "REAL"}, fakeDef{"N", "NVARCHAR(5)"})
	c := loadConn(t, f, nil)
	_, err := LoadRows(bctx, c, "ICX_TXT", [][]any{{1, "ok"}, {2, "你"}}, nil)
	mustFail(t, "LATIN9", err, "row 2", "column V", "LATIN9")
	if !errors.Is(err, ErrLoadValue) {
		t.Fatalf("not ErrLoadValue: %v", err)
	}
	_, err = LoadRows(bctx, c, "ICX_R", [][]any{{math.Inf(1), "x"}}, nil)
	mustFail(t, "REAL inf", err, "row 1", "column R", "0.0")
	_, err = LoadRows(bctx, c, "ICX_R", [][]any{{1.0, "a\x00b"}}, nil)
	mustFail(t, "NUL", err, "column N", "U+0000")
	_, err = LoadRows(bctx, c, "ICX_R", [][]any{{1.0, string([]byte{0xff})}}, nil)
	mustFail(t, "invalid UTF-8", err, "column N", "UTF-8")
	if len(f.inserts) != 0 || len(f.data[fakeKey{"ADMIN", "ICX_TXT"}]) != 0 {
		t.Fatalf("sent %q", f.inserts)
	}
	if after := leftovers(t); !reflect.DeepEqual(after, before) {
		t.Fatalf("the temporary directory is left: %v", after)
	}
}

func TestLoadMaxErrorsZeroFailsAndLeavesNoTable_B2(t *testing.T) {
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_E", "TABLE", fakeDef{"I", "INTEGER"}, fakeDef{"T", "VARCHAR(1)"})
	c := loadConn(t, f, nil)
	_, err := LoadRows(bctx, c, "ICX_E", [][]any{{1, "a"}, {2, "toolong"}, {3, "c"}}, nil)
	var bre *BadRowsError
	if !errors.As(err, &bre) || len(bre.BadRows) == 0 || bre.BadRows[0].Row != 2 || bre.BadRows[0].Column != "T" {
		t.Fatalf("err %v (%#v)", err, bre)
	}
	mustFail(t, "max 0", err, "row 2", "nothing is loaded")
	if len(f.data[fakeKey{"ADMIN", "ICX_E"}]) != 0 {
		t.Fatal("rows stayed")
	}
	// A new table: the failed load leaves no table (own transaction).
	_, err = LoadRows(bctx, c, "ICX_NEW2", [][]any{{1, Decimal("1.5")}, {2, Decimal("1.25")}},
		&LoadOptions{Columns: []LoadColumn{{"I", "INTEGER"}, {"D", "NUMERIC(5,1)"}}})
	if !errors.As(err, &bre) {
		t.Fatalf("err %v", err)
	}
	if _, ok := f.tables[fakeKey{"ADMIN", "ICX_NEW2"}]; ok {
		t.Fatal("the created table stayed")
	}
	w := f.sentWords()
	if !reflect.DeepEqual(w[len(w)-4:], []string{"begin", "create", "insert", "rollback"}) {
		t.Fatalf("statements %q", w)
	}
	if f.inTx {
		t.Fatal("the transaction is still open")
	}
	// The good load after it works.
	if res, err := LoadRows(bctx, c, "ICX_E", [][]any{{1, "a"}, {2, "b"}, {3, "c"}}, nil); err != nil || res.Inserted != 3 {
		t.Fatalf("%+v %v", res, err)
	}
}

func TestLoadMaxErrorsCountsRejected_B2(t *testing.T) {
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_E", "TABLE", fakeDef{"I", "INTEGER"}, fakeDef{"T", "VARCHAR(1)"})
	c := loadConn(t, f, nil)
	res, err := LoadRows(bctx, c, "ICX_E", [][]any{{1, "a"}, {2, "toolong"}, {3, "c"}}, &LoadOptions{MaxErrors: 1})
	if err != nil {
		t.Fatal(err)
	}
	if res.Sent != 3 || res.Inserted != 2 || res.Rejected != 1 || len(res.BadRows) != 1 || res.BadRows[0].Row != 2 || res.BadRows[0].Column != "T" {
		t.Fatalf("%+v", res)
	}
	if !strings.Contains(f.inserts[0], "MAXERRORS 2 ") {
		t.Fatalf("insert %q", f.inserts[0])
	}
	if got := f.data[fakeKey{"ADMIN", "ICX_E"}]; len(got) != 2 || got[0][1] != "a" || got[1][1] != "c" {
		t.Fatalf("data %#v", got)
	}
}

func TestLoadServerThatIgnoresMaxErrorsIsCaught_B2(t *testing.T) {
	f := newLoadFake()
	f.honourMaxErrors = false
	f.addTable("ADMIN", "ICX_E", "TABLE", fakeDef{"I", "INTEGER"}, fakeDef{"T", "VARCHAR(1)"})
	c := loadConn(t, f, nil)
	_, err := LoadRows(bctx, c, "ICX_E", [][]any{{1, "a"}, {2, "toolong"}}, nil)
	var bre *BadRowsError
	if !errors.As(err, &bre) {
		t.Fatalf("err %v", err)
	}
	mustFail(t, "ignored MAXERRORS", err, "inserted 1 of 2", "rolled back")
	if len(f.data[fakeKey{"ADMIN", "ICX_E"}]) != 0 {
		t.Fatal("the own transaction kept rows")
	}
	if w := f.sentWords(); w[len(w)-1] != "rollback" {
		t.Fatalf("statements %q", w)
	}
}

func TestLoadCountAboveRowsSentFails_B2(t *testing.T) {
	f := newLoadFake()
	f.extraCount = 1
	f.addTable("ADMIN", "ICX_E", "TABLE", fakeDef{"I", "INTEGER"})
	c := loadConn(t, f, nil)
	_, err := LoadRows(bctx, c, "ICX_E", [][]any{{1}, {2}}, nil)
	mustFail(t, "count above sent", err, "inserted 3 rows, but 2 were sent")
	if !errors.Is(err, ErrLoadAnswer) || len(f.data[fakeKey{"ADMIN", "ICX_E"}]) != 0 {
		t.Fatalf("err %v, data %v", err, f.data)
	}
	if w := f.sentWords(); w[len(w)-1] != "rollback" || f.inTx {
		t.Fatalf("statements %q", w)
	}
}

func TestLoadCallerTransactionNeverCommits_B2(t *testing.T) {
	for _, how := range []string{"BeginTx", "BEGIN text"} {
		f := newLoadFake()
		c := loadConn(t, f, nil)
		var tx interface{ Rollback() error }
		if how == "BeginTx" {
			x, err := c.BeginTx(bctx, nil)
			if err != nil {
				t.Fatal(err)
			}
			tx = x
		} else if _, err := c.ExecContext(bctx, "BEGIN"); err != nil {
			t.Fatal(err)
		}
		res, err := LoadRows(bctx, c, "ICX_TX", [][]any{{1}, {2}}, &LoadOptions{Columns: []LoadColumn{{Name: "I"}}})
		if err != nil || res.Inserted != 2 || !res.Created {
			t.Fatalf("%s: %+v %v", how, res, err)
		}
		for _, w := range f.sentWords() {
			if w == "commit" {
				t.Fatalf("%s: the load committed: %q", how, f.sent)
			}
		}
		if !f.inTx {
			t.Fatalf("%s: the transaction of the caller ended", how)
		}
		if tx != nil {
			if err := tx.Rollback(); err != nil {
				t.Fatal(err)
			}
		} else if _, err := c.ExecContext(bctx, "ROLLBACK"); err != nil {
			t.Fatal(err)
		}
		if _, ok := f.tables[fakeKey{"ADMIN", "ICX_TX"}]; ok {
			t.Fatalf("%s: the rollback kept the table", how)
		}
	}
}

func TestLoadCallerTransactionDropsCreatedTableOnFailure_B2(t *testing.T) {
	// A client-side failure after CREATE TABLE: the transaction is healthy,
	// so the load drops the table it created.
	f := newLoadFake()
	f.readFile = false
	c := loadConn(t, f, nil)
	if _, err := c.ExecContext(bctx, "BEGIN"); err != nil {
		t.Fatal(err)
	}
	_, err := LoadRows(bctx, c, "ICX_TX", [][]any{{1}}, &LoadOptions{Columns: []LoadColumn{{Name: "I"}}})
	mustFail(t, "not served", err, "did not read the client file", "open transaction", "roll it back")
	if strings.Contains(err.Error(), "nothing is loaded") {
		t.Fatalf("err %v", err)
	}
	if _, ok := f.tables[fakeKey{"ADMIN", "ICX_TX"}]; ok {
		t.Fatal("the created table stayed")
	}
	if last := f.sent[len(f.sent)-1]; !strings.HasPrefix(last, `DROP TABLE "ADMIN"."ICX_TX"`) {
		t.Fatalf("last statement %q", last)
	}
	for _, w := range f.sentWords() {
		if w == "commit" {
			t.Fatal("the load committed")
		}
	}
	// A server error aborts the transaction: no DROP can run, and the
	// caller's rollback removes the table.
	f2 := newLoadFake()
	c2 := loadConn(t, f2, nil)
	if _, err := c2.ExecContext(bctx, "BEGIN"); err != nil {
		t.Fatal(err)
	}
	_, err = LoadRows(bctx, c2, "ICX_TX2", [][]any{{1, "toolong"}}, &LoadOptions{Columns: []LoadColumn{{"I", "INTEGER"}, {"T", "VARCHAR(1)"}}})
	var bre *BadRowsError
	if !errors.As(err, &bre) {
		t.Fatalf("err %v", err)
	}
	if !f2.aborted || strings.HasPrefix(f2.sent[len(f2.sent)-1], "DROP") {
		t.Fatalf("statements %q", f2.sent)
	}
	if _, err := c2.ExecContext(bctx, "ROLLBACK"); err != nil {
		t.Fatal(err)
	}
	if _, ok := f2.tables[fakeKey{"ADMIN", "ICX_TX2"}]; ok {
		t.Fatal("the rollback kept the table")
	}
	// Autocommit: the message says that the load is rolled back.
	f3 := newLoadFake()
	f3.readFile = false
	f3.addTable("ADMIN", "ICX_NS", "TABLE", fakeDef{"I", "INTEGER"})
	_, err = LoadRows(bctx, loadConn(t, f3, nil), "ICX_NS", [][]any{{1}}, nil)
	mustFail(t, "not served, autocommit", err, "did not read the client file", "rolled back")
	if !errors.Is(err, ErrLoadAnswer) {
		t.Fatalf("err %v", err)
	}
}

func TestLoadServesOnlyItsOwnFile_B2(t *testing.T) {
	tmp := t.TempDir()
	root := filepath.Join(tmp, "root")
	if err := os.Mkdir(root, 0o700); err != nil {
		t.Fatal(err)
	}
	other := filepath.Join(root, "other.txt")
	if err := os.WriteFile(other, []byte("DUMMY-SECRET-123\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, localRoot := range []string{root, ""} {
		f := newLoadFake()
		f.addTable("ADMIN", "ICX_G", "TABLE", fakeDef{"T", "NVARCHAR(30)"})
		f.askPath = other
		c := loadConn(t, f, values{"localdatadir": localRoot})
		_, err := LoadRows(bctx, c, "ICX_G", [][]any{{"x"}}, nil)
		mustFail(t, "other file", err, "refused")
		for _, data := range f.files {
			if strings.Contains(string(data), "DUMMY-SECRET") {
				t.Fatalf("root %q: the other file was served", localRoot)
			}
		}
		if len(f.data[fakeKey{"ADMIN", "ICX_G"}]) != 0 || f.inTx {
			t.Fatalf("root %q: data %v, in tx %v", localRoot, f.data, f.inTx)
		}
		if err := c.Raw(func(dc any) error {
			if cn := dc.(*conn); cn.loadFile != "" || cn.loadDir != "" {
				t.Fatalf("the expectation stayed: %q %q", cn.loadFile, cn.loadDir)
			}
			return nil
		}); err != nil {
			t.Fatal(err)
		}
	}
	// With localdatadir set, the load's own file is inside it and loads;
	// the directory is removed.
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_G", "TABLE", fakeDef{"T", "NVARCHAR(30)"})
	c := loadConn(t, f, values{"localdatadir": root})
	if res, err := LoadRows(bctx, c, "ICX_G", [][]any{{"y"}}, nil); err != nil || res.Inserted != 1 {
		t.Fatalf("%+v %v", res, err)
	}
	// The driver resolves localdatadir (on Windows a short 8.3 name of the
	// temporary directory becomes the long name), so compare with that.
	realRoot, err := filepath.EvalSymlinks(root)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(f.inserts[0], realRoot) {
		t.Fatalf("the file is not inside localdatadir: %q", f.inserts[0])
	}
	if ents, _ := os.ReadDir(root); len(ents) != 1 || ents[0].Name() != "other.txt" {
		t.Fatalf("root holds %v", ents)
	}
}

func TestLoadTypeRuleRowChangesCreateTable_B2(t *testing.T) {
	// A new type_rules row in a copy of the file changes the CREATE TABLE
	// with no code change.
	doc, err := parseLoadDoc(bulkLoadFile)
	if err != nil {
		t.Fatal(err)
	}
	var row loadTypeRule
	for _, r := range doc.TypeRules {
		if r.Template == "BIGINT" {
			row = r
		}
	}
	row.RuleOrder, row.Template = 5, "INTEGER"
	lo, hi := jsonNumber("-2147483648"), jsonNumber("2147483647")
	row.Limits = []loadLimit{{Stat: "min_value", Min: &lo}, {Stat: "max_value", Max: &hi}}
	doc.TypeRules = append(doc.TypeRules, row)
	saved := loadDocument
	loadDocument = func() (*loadDoc, error) { return doc, nil }
	f := newLoadFake()
	c := loadConn(t, f, nil)
	_, err1 := LoadRows(bctx, c, "ICX_S", [][]any{{1}, {2}}, &LoadOptions{Columns: []LoadColumn{{Name: "I"}}})
	_, err2 := LoadRows(bctx, c, "ICX_B", [][]any{{1}, {int64(1) << 40}}, &LoadOptions{Columns: []LoadColumn{{Name: "I"}}})
	loadDocument = saved
	if err1 != nil || err2 != nil {
		t.Fatal(err1, err2)
	}
	want := []string{`CREATE TABLE "ADMIN"."ICX_S" ("I" INTEGER) DISTRIBUTE ON RANDOM`, `CREATE TABLE "ADMIN"."ICX_B" ("I" BIGINT) DISTRIBUTE ON RANDOM`}
	if !reflect.DeepEqual(f.created, want) {
		t.Fatalf("created %q", f.created)
	}
	f2 := newLoadFake()
	if _, err := LoadRows(bctx, loadConn(t, f2, nil), "ICX_S", [][]any{{1}}, &LoadOptions{Columns: []LoadColumn{{Name: "I"}}}); err != nil || !strings.Contains(f2.created[0], "BIGINT") {
		t.Fatalf("%v %q", err, f2.created)
	}
}

type notLoadable struct{}

func TestLoadArgumentAndShapeErrors_B2(t *testing.T) {
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_A", "TABLE", fakeDef{"I", "INTEGER"})
	f.addTable("ADMIN", "ICX_V", "VIEW", fakeDef{"I", "INTEGER"})
	c := loadConn(t, f, nil)
	cols := func(n ...string) []LoadColumn {
		var out []LoadColumn
		for _, x := range n {
			out = append(out, LoadColumn{Name: x})
		}
		return out
	}
	for name, tc := range map[string]struct {
		table string
		rows  [][]any
		opts  *LoadOptions
		kind  error
	}{
		"too many values":   {"ICX_A", [][]any{{1, 2}}, nil, ErrLoadArgument},
		"negative max":      {"ICX_A", [][]any{{1}}, &LoadOptions{MaxErrors: -1}, ErrLoadArgument},
		"create always":     {"ICX_A", [][]any{{1}}, &LoadOptions{Create: "always"}, ErrLoadArgument},
		"no such column":    {"ICX_A", [][]any{{1}}, &LoadOptions{Columns: cols("NOPE")}, ErrLoadArgument},
		"a view":            {"ICX_V", [][]any{{1}}, nil, ErrLoadArgument},
		"new, no columns":   {"ICX_N", [][]any{{1}}, nil, ErrLoadArgument},
		"type injection":    {"ICX_N", [][]any{{1}}, &LoadOptions{Columns: []LoadColumn{{"I", "INT); DROP TABLE X; --"}}}, ErrLoadArgument},
		"kind conflict":     {"ICX_N", [][]any{{1}, {"a"}}, &LoadOptions{Columns: cols("I")}, ErrLoadArgument},
		"no kind":           {"ICX_A", [][]any{{notLoadable{}}}, nil, ErrLoadValue},
		"time zone":         {"ICX_A", [][]any{{time.Date(2024, 1, 1, 0, 0, 0, 0, time.FixedZone("X", 3600))}}, nil, ErrLoadValue},
		"nanoseconds":       {"ICX_A", [][]any{{time.Date(2024, 1, 1, 0, 0, 0, 1, time.UTC)}}, nil, ErrLoadValue},
		"bad date":          {"ICX_A", [][]any{{Date{2024, 2, 30}}}, nil, ErrLoadValue},
		"bad decimal":       {"ICX_A", [][]any{{Decimal("1e5")}}, nil, ErrLoadValue},
		"create never":      {"ICX_N", [][]any{{1}}, &LoadOptions{Columns: cols("I"), Create: "never"}, catalog.ErrNotFound},
		"empty table name":  {"", [][]any{{1}}, nil, ErrLoadArgument},
		"column twice":      {"ICX_A", [][]any{{1, 1}}, &LoadOptions{Columns: cols("I", "I")}, ErrLoadArgument},
		"NUL in the schema": {"ICX_A", [][]any{{1}}, &LoadOptions{Schema: "A\x00B"}, ErrLoadArgument},
	} {
		_, err := LoadRows(bctx, c, tc.table, tc.rows, tc.opts)
		if !errors.Is(err, tc.kind) {
			t.Errorf("%s: err %v, want %v", name, err, tc.kind)
		}
	}
	if len(f.inserts) != 0 || len(f.created) != 0 {
		t.Fatalf("sent %q %q", f.inserts, f.created)
	}
	// Map rows give the names; an extra or a missing key is an error.
	if res, err := LoadMaps(bctx, c, "ICX_A", []map[string]any{{"I": 5}}, nil); err != nil || res.Inserted != 1 {
		t.Fatalf("%+v %v", res, err)
	}
	if got := f.data[fakeKey{"ADMIN", "ICX_A"}]; len(got) != 1 || got[0][0] != "5" {
		t.Fatalf("data %#v", got)
	}
	for _, rows := range [][]map[string]any{{{"I": 1, "X": 2}}, {{"I": 1}, {"J": 2}}, {{"I": 1}, {"I": 1, "X": 2}}} {
		_, err := LoadMaps(bctx, c, "ICX_A", rows, nil)
		if !errors.Is(err, ErrLoadArgument) {
			t.Errorf("%v: err %v", rows, err)
		}
	}
	if len(f.inserts) != 1 {
		t.Fatalf("inserts %q", f.inserts)
	}
	_, err := LoadRows(bctx, nil, "ICX_A", nil, nil)
	if !errors.Is(err, ErrLoadArgument) {
		t.Fatalf("nil connection: %v", err)
	}
}

func TestLoadEmptyLoadNeedsTheTypes_B2(t *testing.T) {
	f := newLoadFake()
	c := loadConn(t, f, nil)
	_, err := LoadRows(bctx, c, "ICX_EMPTY", nil, &LoadOptions{Columns: []LoadColumn{{Name: "A"}, {"B", "INTEGER"}}})
	mustFail(t, "empty", err, "column A")
	if strings.Contains(strings.SplitN(err.Error(), "column", 2)[1], "B") {
		t.Fatalf("err %v names B", err)
	}
	dir := t.TempDir()
	path := filepath.Join(dir, "e.csv")
	os.WriteFile(path, []byte("A,B\n"), 0o600)
	_, err = LoadCSV(bctx, c, "ICX_EMPTY", path, nil)
	mustFail(t, "empty CSV", err, "column A")
	if len(f.created) != 0 {
		t.Fatalf("created %q", f.created)
	}
	res, err := LoadRows(bctx, c, "ICX_EMPTY", nil, &LoadOptions{Columns: []LoadColumn{{"A", "NVARCHAR(5)"}, {"B", "INTEGER"}}})
	if err != nil || !res.Created || res.Sent != 0 || res.Inserted != 0 {
		t.Fatalf("%+v %v", res, err)
	}
	if len(f.inserts) != 0 {
		t.Fatalf("a 0-row load sent an INSERT: %q", f.inserts)
	}
	// Rows whose values are all NULL take the null_kind rule.
	res, err = LoadRows(bctx, c, "ICX_NULLS", [][]any{{nil}}, &LoadOptions{Columns: []LoadColumn{{Name: "A"}}})
	if err != nil || !res.Created || res.Inserted != 1 || !strings.Contains(f.created[len(f.created)-1], `"A" NVARCHAR(1)`) {
		t.Fatalf("%+v %v %q", res, err, f.created)
	}
}

func TestLoadJSONColumnsTakeUTF8_B2(t *testing.T) {
	f := newLoadFake()
	c := loadConn(t, f, nil)
	vals := []string{`{"a":"é€"}`, `{"a":"你好"}`, `{"a":"😀"}`, `{"a":"x\\y|z"}`}
	for _, typ := range []string{"JSON", "JSONB", "JSONPATH"} {
		tbl := "ICX_" + typ
		f.addTable("ADMIN", tbl, "TABLE", fakeDef{"ID", "INTEGER"}, fakeDef{"J", typ})
		var rows [][]any
		for k, v := range vals {
			rows = append(rows, []any{k, v})
		}
		res, err := LoadRows(bctx, c, tbl, rows, nil)
		if err != nil || res.Inserted != int64(len(vals)) {
			t.Fatalf("%s: %+v %v", typ, res, err)
		}
		for k, r := range f.data[fakeKey{"ADMIN", tbl}] {
			if r[1] != vals[k] {
				t.Errorf("%s row %d: %q", typ, k+1, r[1])
			}
		}
		if !strings.Contains(string(f.files[len(f.files)-1]), "€") {
			t.Fatalf("%s: the euro sign is not UTF-8 in the file", typ)
		}
	}
}

func jsonNumber(s string) json.Number { return json.Number(s) }

func TestLoadWrongCommandTagFails_B2(t *testing.T) {
	for _, tag := range []string{"INSERT 0", "SELECT 2", "INSERT 0 2 extra", "INSERT 0 -1"} {
		f := newLoadFake()
		f.tagOverride = tag
		f.addTable("ADMIN", "ICX_E", "TABLE", fakeDef{"I", "INTEGER"})
		_, err := LoadRows(bctx, loadConn(t, f, nil), "ICX_E", [][]any{{1}, {2}}, nil)
		// The driver itself refuses a tag it cannot read; the load refuses
		// every other tag that is not "INSERT 0 <rows>".
		// A tag that the driver cannot read marks the connection bad: no
		// COMMIT goes out, and the server rolls back when the session ends.
		mustFail(t, "tag "+tag, err, "command tag")
		for _, w := range f.sentWords() {
			if w == "commit" {
				t.Fatalf("tag %q: the load committed", tag)
			}
		}
		if errors.Is(err, ErrLoadAnswer) && (len(f.data[fakeKey{"ADMIN", "ICX_E"}]) != 0 || f.inTx) {
			t.Fatalf("tag %q: err %v, data %v", tag, err, f.data)
		}
	}
}

// Contract 7.5 rule 18: a driver-side failure after the INSERT ran, inside
// the caller's transaction, marks the transaction failed: COMMIT throws and
// ROLLBACK works.
func TestLoadFailedInCallerTxMarksTxFailed_FU(t *testing.T) {
	cases := map[string]func(f *loadFakeNPS){
		"count above sent": func(f *loadFakeNPS) { f.extraCount = 1 },
		"file never read":  func(f *loadFakeNPS) { f.readFile = false },
		"bad tag":          func(f *loadFakeNPS) { f.tagOverride = "SELECT 1" },
	}
	for name, setup := range cases {
		t.Run(name, func(t *testing.T) {
			f := newLoadFake()
			setup(f)
			f.addTable("ADMIN", "ICX_FU", "TABLE", fakeDef{"I", "INTEGER"})
			c := loadConn(t, f, nil)
			tx, err := c.BeginTx(bctx, nil)
			if err != nil {
				t.Fatal(err)
			}
			if _, err := LoadRows(bctx, c, "ICX_FU", [][]any{{1}, {2}}, nil); err == nil {
				t.Fatal("the load must fail")
			}
			if err := tx.Commit(); err == nil || !errors.Is(err, ErrInFailedTransaction) {
				t.Fatalf("COMMIT must throw, got %v", err)
			}
			if f.inTx {
				t.Fatal("COMMIT of a failed load must roll back")
			}
			for _, w := range f.sentWords() {
				if w == "commit" {
					t.Fatalf("COMMIT reached the server: %q", f.sent)
				}
			}
		})
	}
}
