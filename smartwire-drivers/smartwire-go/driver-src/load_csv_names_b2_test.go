package smartwire

// Offline tests of LoadCSV, of the name rule of the load and of the work
// directory guard (CATALOG-AND-LOAD.md sections 5.1 and 7).

import (
	"bufio"
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"testing"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/catalog"
)

func writeCSV(t *testing.T, body string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "in.csv")
	if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestLoadCSVNewTableReadsEveryRow_B2(t *testing.T) {
	body := "\uFEFFID,CODE,AMOUNT,NOTE,WHEN\r\n" +
		"1,00123,1.50,\"a, \"\"quoted\"\"\nline\",2024-01-02 03:04:05\r\n" +
		"2,77,-12.5,,2024-02-29 00:00:00\r\n" +
		"\r\n" +
		"3,78,0.25,\"\",2024-13-45 00:00:00\r\n"
	f := newLoadFake()
	res, err := LoadCSV(bctx, loadConn(t, f, nil), "ICX_CSV", writeCSV(t, body), nil)
	if err != nil {
		t.Fatal(err)
	}
	if res.Sent != 3 || res.Inserted != 3 || !res.Created {
		t.Fatalf("%+v", res)
	}
	// CODE: 00123 has a leading zero, so the column is text. WHEN: the
	// LAST row is not a valid timestamp, so the column is text: every row
	// counts, not a sample.
	want := `CREATE TABLE "ADMIN"."ICX_CSV" ("ID" BIGINT, "CODE" NVARCHAR(5), "AMOUNT" NUMERIC(4,2), "NOTE" NVARCHAR(16), "WHEN" NVARCHAR(19)) DISTRIBUTE ON RANDOM`
	if !reflect.DeepEqual(f.created, []string{want}) {
		t.Fatalf("created %q", f.created)
	}
	got := f.data[fakeKey{"ADMIN", "ICX_CSV"}]
	if !reflect.DeepEqual(got[0], []any{"1", "00123", "1.50", "a, \"quoted\"\nline", "2024-01-02 03:04:05"}) {
		t.Fatalf("row 1 %#v", got[0])
	}
	if got[1][3] != nil || got[2][3] != "" {
		t.Fatalf("NULL and '': %#v %#v", got[1][3], got[2][3])
	}
}

func TestLoadCSVBadRowNamesTheLine_B2(t *testing.T) {
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_C", "TABLE", fakeDef{"I", "INTEGER"}, fakeDef{"T", "VARCHAR(1)"})
	c := loadConn(t, f, nil)
	path := writeCSV(t, "I,T\n1,a\n2,toolong\n3,c\n")
	_, err := LoadCSV(bctx, c, "ICX_C", path, nil)
	var bre *BadRowsError
	if !errors.As(err, &bre) || bre.BadRows[0].Line != 3 || bre.BadRows[0].Row != 2 {
		t.Fatalf("err %v %#v", err, bre)
	}
	mustFail(t, "bad row", err, "line 3")
	res, err := LoadCSV(bctx, c, "ICX_C", path, &CSVOptions{LoadOptions: LoadOptions{MaxErrors: 1}})
	if err != nil || res.Inserted != 2 || res.Rejected != 1 {
		t.Fatalf("%+v %v", res, err)
	}
	for body, kind := range map[string]error{
		"I,T\n1\n":         ErrLoadArgument, // width
		"I,T\n1,\"open\n":  ErrLoadArgument, // no closing quote
		"I,T\n1,\"a\"b\n":  ErrLoadArgument, // a character after the closing quote
		"I,T\n1,\xff\n":    ErrLoadValue,    // not UTF-8
		"":                 ErrLoadArgument, // no header
		"I,\n1,2\n":        ErrLoadArgument, // an empty header name
		"I,T\n1,\"a\"\"\n": ErrLoadArgument, // the quote is open again
	} {
		_, err := LoadCSV(bctx, c, "ICX_C", writeCSV(t, body), nil)
		if !errors.Is(err, kind) {
			t.Errorf("%q: err %v, want %v", body, err, kind)
		}
	}
	// NoHeader with Columns and another delimiter.
	res, err = LoadCSV(bctx, c, "ICX_C", writeCSV(t, "9;z\n"), &CSVOptions{NoHeader: true, Delimiter: ';', LoadOptions: LoadOptions{Columns: []LoadColumn{{Name: "I"}, {Name: "T"}}}})
	if err != nil || res.Inserted != 1 {
		t.Fatalf("%+v %v", res, err)
	}
	// Bad options.
	for _, o := range []*CSVOptions{{Delimiter: '\n'}, {Quote: '\r'}, {Delimiter: ';', Quote: ';'}} {
		if _, err := LoadCSV(bctx, c, "ICX_C", path, o); !errors.Is(err, ErrLoadArgument) {
			t.Errorf("%+v: err %v", o, err)
		}
	}
	// NoQuote: a quote is data.
	f.addTable("ADMIN", "ICX_Q", "TABLE", fakeDef{"T", "NVARCHAR(10)"})
	if _, err := LoadCSV(bctx, c, "ICX_Q", writeCSV(t, "T\n\"x\"\n"), &CSVOptions{NoQuote: true}); err != nil {
		t.Fatal(err)
	}
	if got := f.data[fakeKey{"ADMIN", "ICX_Q"}]; len(got) != 1 || got[0][0] != `"x"` {
		t.Fatalf("NoQuote: %#v", got)
	}
}

func TestCSVReaderRecords_B2(t *testing.T) {
	read := func(body string) ([][]csvField, []int64, error) {
		r := &csvReader{r: bufioReader(body), delim: ',', quote: '"', hasQuote: true, skipEmpty: true, stripBOM: true, line: 1, first: true}
		var recs [][]csvField
		var lines []int64
		for {
			line, fields, ok, err := r.next()
			if err != nil || !ok {
				return recs, lines, err
			}
			recs = append(recs, fields)
			lines = append(lines, line)
		}
	}
	recs, lines, err := read("a,\"b\r\nc\"\r\r\n\nd,\"\",\n\"e\"")
	if err != nil {
		t.Fatal(err)
	}
	want := [][]csvField{
		{{s: "a"}, {s: "b\r\nc"}},
		{{s: "d"}, {s: ""}, {null: true}},
		{{s: "e"}},
	}
	if !reflect.DeepEqual(recs, want) || !reflect.DeepEqual(lines, []int64{1, 5, 6}) {
		t.Fatalf("records %#v lines %v", recs, lines)
	}
	// A quote inside an unquoted field is data.
	if recs, _, err := read("a\"b,c\n"); err != nil || recs[0][0].s != `a"b` {
		t.Fatalf("%#v %v", recs, err)
	}
}

func TestLoadNamesFollowIdentifierRules_B2(t *testing.T) {
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_T", "TABLE", fakeDef{"ID", "INTEGER"}, fakeDef{"NAME", "VARCHAR(10)"})
	c := loadConn(t, f, nil)
	// A plain lower-case name loads the upper-case table: no second table.
	res, err := LoadRows(bctx, c, "icx_t", [][]any{{1, "a"}}, &LoadOptions{Schema: "admin", Columns: []LoadColumn{{Name: "id"}, {Name: "name"}}})
	if err != nil || res.Created || res.Inserted != 1 || res.Table != `"ADMIN"."ICX_T"` || len(f.created) != 0 {
		t.Fatalf("%+v %v %q", res, err, f.created)
	}
	// Map keys and a CSV header fold too.
	if _, err := LoadMaps(bctx, c, "Icx_T", []map[string]any{{"id": 2, "Name": "b"}}, nil); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadCSV(bctx, c, "icx_t", writeCSV(t, "id,name\n3,c\n"), nil); err != nil {
		t.Fatal(err)
	}
	if got := f.data[fakeKey{"ADMIN", "ICX_T"}]; len(got) != 3 || got[1][1] != "b" || got[2][1] != "c" {
		t.Fatalf("data %#v", got)
	}
	// A quoted name keeps its case: a new table "icx_t" with column "id".
	res, err = LoadRows(bctx, c, `"icx_t"`, [][]any{{4}}, &LoadOptions{Columns: []LoadColumn{{Name: `"id"`}}})
	if err != nil || !res.Created || f.tables[fakeKey{"ADMIN", "icx_t"}][0].name != "id" {
		t.Fatalf("%+v %v %v", res, err, f.tables)
	}
	// "" inside a quoted name is one double quote; the SQL doubles it.
	res, err = LoadRows(bctx, c, `"we""ird"`, [][]any{{5}}, &LoadOptions{Columns: []LoadColumn{{Name: "A"}}})
	if err != nil || res.Table != `"ADMIN"."we""ird"` || f.tables[fakeKey{"ADMIN", `we"ird`}] == nil {
		t.Fatalf("%+v %v", res, err)
	}
	// Bad names are refused before any statement.
	sent := len(f.sent)
	for _, bad := range []string{`a"b`, `"abc`, `""`, `"a"b"`, `abc"`} {
		for _, o := range []*LoadOptions{
			{Columns: []LoadColumn{{Name: "A"}}},
			{Columns: []LoadColumn{{Name: "A"}}, Schema: bad},
			{Columns: []LoadColumn{{Name: bad}}},
		} {
			table := "ICX_T"
			if o.Schema == "" && o.Columns[0].Name == "A" {
				table = bad
			}
			_, err := LoadRows(bctx, c, table, [][]any{{1}}, o)
			if !errors.Is(err, ErrLoadArgument) || !strings.Contains(err.Error(), strconv.Quote(bad)) {
				t.Errorf("%q in %q / %+v: err %v", bad, table, o, err)
			}
		}
	}
	_, err = LoadRows(bctx, c, "ICX_T", [][]any{{1, 2}}, &LoadOptions{Columns: []LoadColumn{{Name: "id"}, {Name: "ID"}}})
	mustFail(t, "id and ID", err, "same name")
	if len(f.sent) != sent {
		t.Fatalf("a bad name sent %q", f.sent[sent:])
	}
	// The connection reads the release and identifier_case ONCE.
	reads := 0
	for _, s := range f.sent {
		if s == "SELECT identifier_case" || s == "SELECT version() AS version" {
			reads++
		}
	}
	if reads != 2 {
		t.Fatalf("%d reads of the release and identifier_case: %q", reads, f.sent)
	}
	// A lower-case server folds to lower case.
	f2 := newLoadFake()
	f2.identifierCase = "LOWERCASE"
	res, err = LoadRows(bctx, loadConn(t, f2, nil), "Mixed", [][]any{{1}}, &LoadOptions{Columns: []LoadColumn{{Name: "Id"}}})
	if err != nil || !res.Created || f2.tables[fakeKey{"ADMIN", "mixed"}][0].name != "id" {
		t.Fatalf("%+v %v %v", res, err, f2.tables)
	}
	// An identifier_case that no rule of the file knows is an error before
	// any CREATE, INSERT or BEGIN.
	f3 := newLoadFake()
	f3.identifierCase = "MIXEDCASE"
	_, err = LoadRows(bctx, loadConn(t, f3, nil), "t", [][]any{{1}}, &LoadOptions{Columns: []LoadColumn{{Name: "A"}}})
	mustFail(t, "unknown case", err, "MIXEDCASE")
	for _, w := range f3.sentWords() {
		if w == "create" || w == "insert" || w == "begin" {
			t.Fatalf("sent %q", f3.sent)
		}
	}
}

// The load folds with the catalog fold (one source): NPS stores
// icx_load_straße as ICX_LOAD_STRAßE, not ICX_LOAD_STRASSE.
func TestLoadFoldsWithTheCatalogFunction_B2(t *testing.T) {
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_LOAD_STRAßE", "TABLE", fakeDef{"ID", "INTEGER"})
	c := loadConn(t, f, nil)
	res, err := LoadRows(bctx, c, "icx_load_straße", [][]any{{1}}, &LoadOptions{Columns: []LoadColumn{{Name: "id"}}})
	if err != nil || res.Created || res.Table != `"ADMIN"."ICX_LOAD_STRAßE"` {
		t.Fatalf("%+v %v", res, err)
	}
	res, err = LoadRows(bctx, c, "icx_load_maße", [][]any{{1}}, &LoadOptions{Columns: []LoadColumn{{Name: "a"}}})
	if err != nil || !res.Created || f.tables[fakeKey{"ADMIN", "ICX_LOAD_MAßE"}] == nil {
		t.Fatalf("%+v %v", res, err)
	}
	doc, _ := catalog.Shipped()
	if n, _ := doc.FoldName("UPPERCASE", "icx_load_maße"); n != "ICX_LOAD_MAßE" {
		t.Fatalf("catalog fold %q", n)
	}
	if bytes.Contains(bulkLoadFile, []byte(`"identifier_folds":`)) {
		t.Fatal("bulk-load.json has fold rows of its own")
	}
}

func TestLoadDuplicateColumnsRefusedBeforeTheFile_B2(t *testing.T) {
	before := leftovers(t)
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_D", "TABLE", fakeDef{"A", "INTEGER"}, fakeDef{"B", "INTEGER"})
	c := loadConn(t, f, nil)
	path := writeCSV(t, "a,a\n1,2\n")
	for _, table := range []string{"icx_d", "icx_new"} {
		_, err := LoadCSV(bctx, c, table, path, nil)
		mustFail(t, "CSV a,a into "+table, err, "given twice")
	}
	for _, cols := range [][]string{{"a", "A"}, {"a", "a"}, {"A", "a"}} {
		for _, table := range []string{"icx_d", "icx_new_d"} {
			_, err := LoadRows(bctx, c, table, [][]any{{1, 2}}, &LoadOptions{Columns: []LoadColumn{{Name: cols[0]}, {Name: cols[1]}}})
			if !errors.Is(err, ErrLoadArgument) {
				t.Errorf("%v into %s: %v", cols, table, err)
			}
		}
	}
	if len(f.inserts) != 0 || len(f.created) != 0 {
		t.Fatalf("sent %q %q", f.inserts, f.created)
	}
	if after := leftovers(t); !reflect.DeepEqual(after, before) {
		t.Fatalf("a temporary file was written: %v", after)
	}
}

// eFrame is the server side of a log file of a load: the directory, the
// name, the type 1 (.nzlog) and the bytes.
func eFrame(dir, name string, body []byte) []byte {
	var e bytes.Buffer
	e.WriteByte('e')
	e.Write(make([]byte, 4))
	e.Write(be32(len(dir) + 1))
	e.WriteString(dir + "\x00")
	e.WriteString(name + "\x00")
	e.Write(be32(1))
	e.Write(be32(len(body)))
	e.Write(body)
	e.Write(be32(0))
	return e.Bytes()
}

func TestLoadWritesOnlyIntoItsWorkDirectory_B2(t *testing.T) {
	tmp, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	work := filepath.Join(tmp, "work")
	other := filepath.Join(tmp, "other")
	os.Mkdir(work, 0o700)
	os.Mkdir(other, 0o700)
	data := filepath.Join(work, "rows.txt")
	os.WriteFile(data, []byte("1\n"), 0o600)
	run := func(frames []byte, expect bool) (*feedConn, error) {
		cn, fc := scriptedConn(frames, wireReady())
		if expect {
			cn.loadFile, cn.loadDir = data, work
		}
		_, _, err := cn.simpleExec("select 1")
		if fc.in.Len() != 0 {
			t.Fatalf("the driver did not read to 'Z': %d bytes left", fc.in.Len())
		}
		return fc, err
	}
	// A log file outside the work directory: refused, nothing written.
	_, err = run(eFrame(other, "T", []byte("LOG")), true)
	mustFail(t, "log outside", err, "work directory")
	if ents, _ := os.ReadDir(other); len(ents) != 0 {
		t.Fatalf("written: %v", ents)
	}
	// A relative name that leaves the work directory: refused.
	_, err = run(eFrame(work, "../T", []byte("LOG")), true)
	mustFail(t, "log ../", err, "work directory")
	if ents, _ := os.ReadDir(tmp); len(ents) != 2 {
		t.Fatalf("written: %v", ents)
	}
	// The log file inside the work directory is written.
	if _, err := run(eFrame(work, "T", []byte("LOG")), true); err != nil {
		t.Fatal(err)
	}
	if b, err := os.ReadFile(filepath.Join(work, "T.nzlog")); err != nil || string(b) != "LOG" {
		t.Fatalf("%q %v", b, err)
	}
	// An unload during the load: refused, no file is created.
	target := filepath.Join(tmp, "unload.txt")
	_, err = run(unloadScript(target, []byte("EVIL"))[:len(unloadScript(target, []byte("EVIL")))-9], true)
	mustFail(t, "unload", err, "unload refused")
	if _, serr := os.Stat(target); serr == nil {
		t.Fatal("the unload wrote a file")
	}
	// With no load of the helper, the old rules apply.
	if _, err := run(eFrame(other, "T", []byte("LOG")), false); err != nil {
		t.Fatal(err)
	}
	if ents, _ := os.ReadDir(other); len(ents) != 1 || ents[0].Name() != "T.nzlog" {
		t.Fatalf("other: %v", ents)
	}
	// End to end: the server writes the .nzlog of a bad row elsewhere.
	elsewhere := t.TempDir()
	f := newLoadFake()
	f.logDirOverride = elsewhere
	f.addTable("ADMIN", "ICX_E", "TABLE", fakeDef{"I", "INTEGER"}, fakeDef{"T", "VARCHAR(1)"})
	c := loadConn(t, f, nil)
	_, err = LoadRows(bctx, c, "ICX_E", [][]any{{1, "a"}, {2, "toolong"}}, &LoadOptions{MaxErrors: 1})
	mustFail(t, "log elsewhere", err, "work directory")
	if ents, _ := os.ReadDir(elsewhere); len(ents) != 0 {
		t.Fatalf("written: %v", ents)
	}
	if len(f.data[fakeKey{"ADMIN", "ICX_E"}]) != 0 || f.inTx {
		t.Fatalf("the load kept rows: %v", f.data)
	}
	// End to end: an unload in the load statement.
	f2 := newLoadFake()
	f2.unloadPath = target
	f2.addTable("ADMIN", "ICX_E", "TABLE", fakeDef{"I", "INTEGER"})
	_, err = LoadRows(bctx, loadConn(t, f2, nil), "ICX_E", [][]any{{1}}, nil)
	mustFail(t, "unload in the load", err, "unload refused")
	if _, serr := os.Stat(target); serr == nil {
		t.Fatal("the unload wrote a file")
	}
	if w := f2.sentWords(); w[len(w)-1] != "rollback" {
		t.Fatalf("statements %q", w)
	}
}

func bufioReader(s string) *bufio.Reader { return bufio.NewReader(strings.NewReader(s)) }
