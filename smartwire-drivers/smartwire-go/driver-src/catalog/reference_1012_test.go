package catalog

// Offline tests of #1012 against the reference reader of the repository
// (packaging/catalog_queries.py). testdata/reference_1012.json holds what
// the reference reader gives; testdata/gen_reference_1012.py makes it.
// testdata/record_1012_*.json hold the catalog answers of NPS 11.2 and NPS
// 7.2 for the test objects of the live test. No appliance.

import (
	"bytes"
	"context"
	"database/sql/driver"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

type referenceFile struct {
	Builds []struct {
		Version string                 `json:"version"`
		Key     string                 `json:"key"`
		Params  map[string]interface{} `json:"params"`
		SQL     string                 `json:"sql"`
		Values  []interface{}          `json:"values"`
		Error   string                 `json:"error"`
	} `json:"builds"`
	Exports []struct {
		Version        string   `json:"version"`
		Database       *string  `json:"database"`
		Schema         string   `json:"schema"`
		Objects        []string `json:"objects"`
		IdentifierCase string   `json:"identifier_case"`
		Stored         string   `json:"stored"`
		Queries        []struct {
			SQL    string        `json:"sql"`
			Values []interface{} `json:"values"`
		} `json:"queries"`
	} `json:"exports"`
	Folds []struct {
		IdentifierCase string `json:"identifier_case"`
		Name           string `json:"name"`
		Folded         string `json:"folded"`
		Error          string `json:"error"`
	} `json:"folds"`
	Records map[string][]struct {
		Object     string                 `json:"object"`
		Params     map[string]interface{} `json:"params"`
		Statements []string               `json:"statements"`
	} `json:"records"`
}

func readJSON(t *testing.T, name string, into interface{}) {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("testdata", name))
	if err != nil {
		t.Fatal(err)
	}
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.UseNumber()
	if err := dec.Decode(into); err != nil {
		t.Fatalf("%s: %v", name, err)
	}
}

// The Go reader builds the same SQL and the same values as the reference
// reader, and refuses what it refuses.
func TestReferenceBuild1012(t *testing.T) {
	var ref referenceFile
	readJSON(t, "reference_1012.json", &ref)
	f, err := Shipped()
	if err != nil {
		t.Fatal(err)
	}
	if len(ref.Builds) < 40 {
		t.Fatalf("only %d build cases", len(ref.Builds))
	}
	for _, b := range ref.Builds {
		what := fmt.Sprintf("%s %v on %s", b.Key, b.Params, b.Version)
		v, err := ParseVersion(b.Version)
		if err != nil {
			t.Fatal(err)
		}
		q, err := f.query(b.Key, v)
		if err != nil {
			t.Fatalf("%s: %v", what, err)
		}
		sql, values, err := q.build(Params(b.Params), false)
		if b.Error != "" {
			if err == nil {
				t.Errorf("%s: the reference reader refuses it (%s), the Go reader gave %s", what, b.Error, sql)
			}
			continue
		}
		if err != nil {
			t.Errorf("%s: %v", what, err)
			continue
		}
		if sql != b.SQL {
			t.Errorf("%s:\n go  %s\n ref %s", what, sql, b.SQL)
		}
		if got, want := argsKey(values), argsKey(b.Values); got != want && !(len(values) == 0 && len(b.Values) == 0) {
			t.Errorf("%s: values %s, the reference reader gives %s", what, got, want)
		}
	}
}

type recordFile struct {
	Version string `json:"version"`
	Queries []struct {
		SQL     string          `json:"sql"`
		Args    []interface{}   `json:"args"`
		Columns []string        `json:"columns"`
		Rows    [][]interface{} `json:"rows"`
	} `json:"queries"`
	Rendered []struct {
		Object     string                 `json:"object"`
		Params     map[string]interface{} `json:"params"`
		Statements []string               `json:"statements"`
	} `json:"rendered"`
}

// replay answers each query with the recorded answer. A query that the
// record does not have is an error.
func replay(t *testing.T, rec *recordFile) fakeHandler {
	answers := map[string]*fakeAnswer{}
	for _, q := range rec.Queries {
		a := answer(q.Columns)
		for _, r := range q.Rows {
			row := make([]driver.Value, len(r))
			for i, v := range r {
				if n, ok := v.(json.Number); ok {
					i64, err := n.Int64()
					if err != nil {
						t.Fatalf("recorded number %s: %v", n, err)
					}
					row[i] = i64
				} else {
					row[i] = v
				}
			}
			a.rows = append(a.rows, row)
		}
		answers[q.SQL+"\x00"+argsKey(q.Args)] = a
	}
	return func(query string, args []driver.Value) (*fakeAnswer, error) {
		if args == nil {
			args = []driver.Value{}
		}
		if a, ok := answers[query+"\x00"+argsKey(args)]; ok {
			return a, nil
		}
		return nil, fmt.Errorf("the record has no query %q with %s", query, argsKey(args))
	}
}

// For the recorded catalog answers of both appliances, the Go reader
// renders the DDL that the reference reader renders, and the DDL that the
// live run made and ran.
func TestReferenceDDL1012(t *testing.T) {
	var ref referenceFile
	readJSON(t, "reference_1012.json", &ref)
	for _, name := range []string{"record_1012_nps112.json", "record_1012_nps72.json"} {
		var rec recordFile
		readJSON(t, name, &rec)
		cat, err := Open(context.Background(), fakeDB(t, replay(t, &rec)))
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if cat.Version().String() != rec.Version {
			t.Fatalf("%s: version %s, want %s", name, cat.Version(), rec.Version)
		}
		want := ref.Records[name]
		if len(want) != len(rec.Rendered) || len(want) < 10 {
			t.Fatalf("%s: %d reference objects, %d recorded", name, len(want), len(rec.Rendered))
		}
		for i, r := range rec.Rendered {
			// The record holds the names as the server stores them: no fold.
			got, err := cat.ddl(context.Background(), r.Object, Params(r.Params))
			if err != nil {
				t.Errorf("%s: DDL %s %v: %v", name, r.Object, r.Params, err)
				continue
			}
			if !reflect.DeepEqual(got, want[i].Statements) {
				t.Errorf("%s: DDL %s %v:\n go  %q\n ref %q", name, r.Object, r.Params, got, want[i].Statements)
			}
			if !reflect.DeepEqual(got, r.Statements) {
				t.Errorf("%s: DDL %s %v differs from the statements of the live run:\n now  %q\n live %q", name, r.Object, r.Params, got, r.Statements)
			}
		}
	}
}

// reference_1012.json must be what the reference reader gives now: a
// change of catalog-queries.json or of the reference reader needs a new
// run of the script. The check needs python3 and the repository; a copy of
// the module outside the repository has neither.
func TestReferenceIsCurrent1012(t *testing.T) {
	reader := filepath.Join("..", "..", "..", "..", "packaging", "catalog_queries.py")
	if _, err := os.Stat(reader); err != nil {
		t.Skipf("no reference reader at %s: the module is outside the repository", reader)
	}
	python, err := exec.LookPath("python3")
	if err != nil {
		t.Skip("no python3 on this machine")
	}
	out, err := exec.Command(python, filepath.Join("testdata", "gen_reference_1012.py"), "--check").CombinedOutput()
	if err != nil {
		t.Fatalf("%v\n%s", err, out)
	}
	// The shipped copy is the master file.
	master, err := os.ReadFile(filepath.Join("..", "..", "..", "catalog-queries.json"))
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(master, shippedFile) {
		t.Fatal("catalog/catalog-queries.json differs from smartwire-drivers/catalog-queries.json: copy the master again")
	}
}

// ExportDDL reads the same list queries, in the same order and with the
// same values, as the reference reader: first the check of the schema,
// then each list. The names fold first, with the identifier_case of the
// server. The read of identifier_case itself is not in the reference.
func TestReferenceExport1111(t *testing.T) {
	var ref referenceFile
	readJSON(t, "reference_1012.json", &ref)
	if len(ref.Exports) < 12 {
		t.Fatalf("only %d export cases", len(ref.Exports))
	}
	for _, e := range ref.Exports {
		var seen []recorded
		h := func(q string, args []driver.Value) (*fakeAnswer, error) {
			seen = append(seen, recorded{q, args})
			if strings.Contains(q, "_v_schema ") {
				return answer(columnsOf(t, q), []driver.Value{"DB1", e.Stored, "U", int64(1)}), nil
			}
			return answer(columnsOf(t, q)), nil
		}
		cat, err := Open(ctx, fakeDB(t, withServer(e.Version, e.IdentifierCase, nil, h)))
		if err != nil {
			t.Fatal(err)
		}
		database := ""
		if e.Database != nil {
			database = *e.Database
		}
		if _, err := cat.ExportDDL(ctx, database, e.Schema, e.Objects); err != nil {
			t.Fatal(err)
		}
		got := seen
		if len(got) != len(e.Queries) {
			t.Fatalf("%s %s: %d queries, the reference reader reads %d", e.Version, e.Schema, len(got), len(e.Queries))
		}
		for i, q := range e.Queries {
			if got[i].sql != q.SQL || argsKey(got[i].args) != argsKey(q.Values) && !(len(got[i].args) == 0 && len(q.Values) == 0) {
				t.Errorf("%s %s (%s) query %d:\n go  %s %v\n ref %s %v", e.Version, e.Schema, e.IdentifierCase, i, got[i].sql, got[i].args, q.SQL, q.Values)
			}
		}
	}
}

// FoldName gives what the reference reader gives, for each name and each
// identifier_case of the reference file, and the same error cases.
func TestReferenceFolds(t *testing.T) {
	var ref referenceFile
	readJSON(t, "reference_1012.json", &ref)
	if len(ref.Folds) < 50 {
		t.Fatalf("only %d fold cases", len(ref.Folds))
	}
	f, err := Shipped()
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range ref.Folds {
		got, err := f.FoldName(c.IdentifierCase, c.Name)
		switch {
		case c.Error != "" && err == nil:
			t.Errorf("%s %q: %q, the reference reader refuses it: %s", c.IdentifierCase, c.Name, got, c.Error)
		case c.Error == "" && err != nil:
			t.Errorf("%s %q: %v, the reference reader gives %q", c.IdentifierCase, c.Name, err, c.Folded)
		case c.Error == "" && got != c.Folded:
			t.Errorf("%s %q: %q, the reference reader gives %q", c.IdentifierCase, c.Name, got, c.Folded)
		}
	}
}
