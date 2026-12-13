package smartwire

// The three rules from the review of the rust load (2026-12-13) that apply
// to every driver: DOTTED NAME, ERROR CODE, and the parser abort order
// 'x', 'e', 'E', 'Z' (the connection must stay usable).

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLoadRefusesAPlainDottedName_B2(t *testing.T) {
	f := newLoadFake()
	f.addTable("ADMIN", "ORDERS", "TABLE", fakeDef{"I", "INTEGER"})
	c := loadConn(t, f, nil)
	for name, call := range map[string]func() error{
		"table": func() error {
			_, err := LoadRows(bctx, c, "admin.orders", [][]any{{1}}, nil)
			return err
		},
		"schema": func() error {
			_, err := LoadRows(bctx, c, "orders", [][]any{{1}}, &LoadOptions{Schema: "db1.admin"})
			return err
		},
		"column": func() error {
			_, err := LoadRows(bctx, c, "orders", [][]any{{1}}, &LoadOptions{Columns: []LoadColumn{{Name: "orders.i"}}})
			return err
		},
		"map key": func() error {
			_, err := LoadMaps(bctx, c, "orders", []map[string]any{{"orders.i": 1}}, nil)
			return err
		},
		"CSV header": func() error {
			path := filepath.Join(t.TempDir(), "h.csv")
			if err := os.WriteFile(path, []byte("orders.i\n1\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			_, err := LoadCSV(bctx, c, "orders", path, nil)
			return err
		},
	} {
		err := call()
		if !errors.Is(err, ErrLoadArgument) || !strings.Contains(err.Error(), "must not hold a dot") {
			t.Errorf("%s: err %v, want the dotted-name refusal", name, err)
		}
	}
	// Before any statement: nothing at all reached the server.
	if len(f.sent) != 0 {
		t.Fatalf("sent %q", f.sent)
	}
	// A quoted name keeps the dot as part of the name.
	res, err := LoadRows(bctx, c, `"a.b"`, [][]any{{1}}, &LoadOptions{Columns: []LoadColumn{{Name: `"x.y"`}}})
	if err != nil || !res.Created {
		t.Fatalf("quoted: %+v %v", res, err)
	}
	if len(f.created) != 1 || !strings.Contains(f.created[0], `"ADMIN"."a.b" ("x.y" BIGINT)`) {
		t.Fatalf("created %q", f.created)
	}
}

func TestLoadKeepsTheServerErrorWithinMaxErrors_B2(t *testing.T) {
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_E", "TABLE", fakeDef{"I", "INTEGER"})
	f.failAfterLog = "Query was cancelled."
	c := loadConn(t, f, nil)
	_, err := LoadRows(bctx, c, "ICX_E", [][]any{{1}, {"x"}, {3}}, &LoadOptions{MaxErrors: 5})
	var bre *BadRowsError
	if errors.As(err, &bre) {
		t.Fatalf("one bad row with MaxErrors 5 gave the bad-rows error: %v", err)
	}
	var pe *Error
	if !errors.As(err, &pe) || pe.SQLState() != "57014" {
		t.Fatalf("err %v, want the server error with SQLSTATE 57014", err)
	}
	if !strings.Contains(err.Error(), "row 2") {
		t.Fatalf("err %v does not name the logged bad row", err)
	}
	if got := f.data[fakeKey{"ADMIN", "ICX_E"}]; len(got) != 0 {
		t.Fatalf("data %v", got)
	}
}

func TestLoadParserAbortKeepsTheConnection_B2(t *testing.T) {
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_X", "TABLE", fakeDef{"I", "INTEGER"})
	c := loadConn(t, f, nil)
	// MaxErrors 0: the fake sends 'x', 'e', 'E', 'Z', as NPS does.
	_, err := LoadRows(bctx, c, "ICX_X", [][]any{{1}, {"x"}}, nil)
	var bre *BadRowsError
	if !errors.As(err, &bre) || len(bre.BadRows) != 1 || bre.BadRows[0].Row != 2 {
		t.Fatalf("err %v", err)
	}
	// The driver read on to 'Z': the same connection loads again.
	res, err := LoadRows(bctx, c, "ICX_X", [][]any{{7}}, nil)
	if err != nil || res.Inserted != 1 {
		t.Fatalf("after the abort: %+v %v", res, err)
	}
	if got := f.data[fakeKey{"ADMIN", "ICX_X"}]; len(got) != 1 || got[0][0] != "7" {
		t.Fatalf("data %v", got)
	}
}

// WINDOWS PATHS: the work directory in the SQL text has no verbatim prefix.
func TestLoadPlainPathDropsTheVerbatimPrefix_B2(t *testing.T) {
	for in, want := range map[string]string{
		`\\?\C:\Users\a\Temp\smartwire-load-1`: `C:\Users\a\Temp\smartwire-load-1`,
		`\\?\UNC\srv\share\w`:                  `\\srv\share\w`,
		`C:\w`:                                 `C:\w`,
		`/tmp/smartwire-load-1`:                `/tmp/smartwire-load-1`,
	} {
		if got := plainPath(in); got != want {
			t.Errorf("plainPath(%q) = %q, want %q", in, got, want)
		}
	}
}

// WINDOWS PATHS, end to end on the fake server: the file and the LOGDIR in
// the SQL text are plain absolute paths of the platform (on Windows with
// '\' and a drive, never the \\?\ prefix), and the server read that file.
func TestLoadSQLPathsArePlainPlatformPaths_B2(t *testing.T) {
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_P", "TABLE", fakeDef{"I", "INTEGER"})
	c := loadConn(t, f, nil)
	if _, err := LoadRows(bctx, c, "ICX_P", [][]any{{1}}, nil); err != nil {
		t.Fatal(err)
	}
	if len(f.inserts) != 1 {
		t.Fatalf("inserts %q", f.inserts)
	}
	m := fakeInsertRe.FindStringSubmatch(f.inserts[0])
	file := unlit(m[4])
	if strings.Contains(f.inserts[0], `\\?\`) || !filepath.IsAbs(file) || filepath.Clean(file) != file ||
		filepath.Base(file) != "rows.txt" {
		t.Fatalf("the file %q in %q", file, f.inserts[0])
	}
	t.Logf("SQL file path: %s", file)
}
