package smartwire

// Live test of the bulk load (CATALOG-AND-LOAD.md section 7.4) on every
// appliance in SMARTWIRE_TEST_HOSTS (see tx_live_152_test.go for the other
// variables). It loads 3 rows of every kind into a new table and into an
// existing table with VARCHAR and NVARCHAR columns, loads a CSV file with a
// header, proves that one bad row fails with MaxErrors 0 and is counted
// with MaxErrors 1, proves the rollback cases, the escape and NULL rule,
// the name rule (also ß) and localdatadir. Every object is named
// ICX_GO_B2_* and dropped at the end; the test checks that none is left.
// The loads are tiny: NPS 7.2 restarts when a client closes its socket
// during a running statement, and this test never does that.

import (
	"context"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/catalog"
)

// liveB2Texts are the values of the escape and NULL rule (nil is NULL).
var liveB2Texts = []any{nil, "", `\`, "|", "\r", "\n", "\r\n", `\N`, `\\N`, "NULL",
	"\t", " a ", "x\r\ny", "€Š", `a\|b`}

// liveB2Norm makes one comparable text of a scanned value.
func liveB2Norm(v any) string {
	switch x := v.(type) {
	case nil:
		return "NULL"
	case []byte:
		return "bytes:" + hex.EncodeToString(x)
	case time.Time:
		return x.Format("2006-01-02 15:04:05.999999")
	case float64:
		return strconv.FormatFloat(x, 'g', -1, 64)
	case float32:
		return strconv.FormatFloat(float64(x), 'g', -1, 32)
	default:
		return fmt.Sprint(x)
	}
}

func liveB2Rows(t *testing.T, ctx context.Context, c *sql.Conn, query string) [][]string {
	t.Helper()
	rows, err := c.QueryContext(ctx, query)
	if err != nil {
		t.Fatalf("%s: %v", query, err)
	}
	defer rows.Close()
	cols, _ := rows.Columns()
	var out [][]string
	for rows.Next() {
		vals := make([]any, len(cols))
		ptrs := make([]any, len(cols))
		for i := range vals {
			ptrs[i] = &vals[i]
		}
		if err := rows.Scan(ptrs...); err != nil {
			t.Fatal(err)
		}
		row := make([]string, len(vals))
		for i, v := range vals {
			row[i] = liveB2Norm(v)
		}
		out = append(out, row)
	}
	if err := rows.Err(); err != nil {
		t.Fatal(err)
	}
	return out
}

func liveB2Tables(t *testing.T, ctx context.Context, c *sql.Conn) []string {
	t.Helper()
	var names []string
	// UPPER(): also a quoted lower-case name of the name-rule check.
	for _, r := range liveB2Rows(t, ctx, c, `SELECT tablename FROM _v_table WHERE UPPER(tablename) LIKE 'ICX\_GO\_B2\_%' ORDER BY 1`) {
		names = append(names, r[0])
	}
	return names
}

func liveB2DropAll(t *testing.T, ctx context.Context, c *sql.Conn) {
	t.Helper()
	for _, r := range liveB2Rows(t, ctx, c, `SELECT viewname FROM _v_view WHERE UPPER(viewname) LIKE 'ICX\_GO\_B2\_%'`) {
		if _, err := c.ExecContext(ctx, `DROP VIEW "`+strings.ReplaceAll(r[0], `"`, `""`)+`"`); err != nil {
			t.Errorf("drop view %s: %v", r[0], err)
		}
	}
	for _, name := range liveB2Tables(t, ctx, c) {
		if _, err := c.ExecContext(ctx, `DROP TABLE "`+strings.ReplaceAll(name, `"`, `""`)+`"`); err != nil {
			t.Errorf("drop %s: %v", name, err)
		}
	}
}

func TestLiveBulkLoadB2(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run("appliance", func(t *testing.T) {
			ctx := context.Background()
			db := live152Open(t, host)
			defer db.Close()
			c, err := db.Conn(ctx)
			if err != nil {
				t.Fatal(err)
			}
			defer c.Close()
			cat, err := catalog.Open(ctx, c)
			if err != nil {
				t.Fatal(err)
			}
			nps11 := cat.Version()[0] >= 11
			var schema string
			if err := c.QueryRowContext(ctx, "SELECT CURRENT_SCHEMA").Scan(&schema); err != nil {
				t.Fatal(err)
			}
			t.Logf("NPS %v", cat.Version())
			liveB2DropAll(t, ctx, c)
			defer func() {
				liveB2DropAll(t, ctx, c)
				if left := liveB2Tables(t, ctx, c); len(left) != 0 {
					t.Errorf("objects left after the drop: %q", left)
				} else {
					t.Logf("cleanup: no ICX_GO_B2_* table is left")
				}
			}()
			types := func(table string) []string {
				t.Helper()
				cols, err := cat.Columns(ctx, "", schema, table)
				if err != nil {
					t.Fatalf("columns of %s: %v", table, err)
				}
				var out []string
				for _, r := range cols {
					out = append(out, r.String("format_type"))
				}
				return out
			}
			exists := func(table string) bool {
				t.Helper()
				var n int
				if err := c.QueryRowContext(ctx, "SELECT COUNT(*) FROM _v_table WHERE tablename = ?", table).Scan(&n); err != nil {
					t.Fatal(err)
				}
				return n == 1
			}
			check := func(what string, ok bool, detail any) {
				t.Helper()
				if ok {
					t.Logf("ok   %s", what)
				} else {
					t.Errorf("FAIL %s: %v", what, detail)
				}
			}

			// 1. A new table from 3 rows that cover every kind.
			rows := [][]any{
				{int64(1), 1.5, Decimal("12.345"), true, Date{2024, 1, 2},
					time.Date(2024, 1, 2, 3, 4, 5, 6000, time.UTC), TimeOfDay{3, 4, 5, 500000},
					"a|b\\N\n€", []byte{0x01, '|', '\\', '\n', 0xff}},
				{int64(-9000000000), 1e-07, Decimal("-0.5"), false, Date{1, 1, 1},
					time.Date(1999, 12, 31, 23, 59, 59, 0, time.UTC), TimeOfDay{},
					"你好", []byte{}},
				{nil, nil, nil, nil, nil, nil, nil, nil, nil},
			}
			names := []LoadColumn{{Name: "I"}, {Name: "F"}, {Name: "D"}, {Name: "B"}, {Name: "DT"},
				{Name: "TS"}, {Name: "TM"}, {Name: "T"}, {Name: "BY"}}
			res, err := LoadRows(ctx, c, "ICX_GO_B2_NEW", rows, &LoadOptions{Columns: names})
			if err != nil {
				t.Fatalf("new table: %v", err)
			}
			check("new table: 3 sent, 3 inserted, created",
				res.Sent == 3 && res.Inserted == 3 && res.Rejected == 0 && res.Created, *res)
			got := types("ICX_GO_B2_NEW")
			check("new table: types from the type rules", reflect.DeepEqual(got, []string{
				"BIGINT", "DOUBLE PRECISION", "NUMERIC(5,3)", "BOOLEAN", "DATE",
				"TIMESTAMP", "TIME", "NATIONAL CHARACTER VARYING(7)", "BINARY VARYING(5)"}), got)
			back := liveB2Rows(t, ctx, c, "SELECT I, F, D, B, DT, TS, TM::VARCHAR(20), T, BY FROM ICX_GO_B2_NEW ORDER BY I NULLS LAST")
			want := [][]string{
				{"-9000000000", "1e-07", "-0.500", "false", "0001-01-01 00:00:00", "1999-12-31 23:59:59", "00:00:00", "你好", "bytes:"},
				{"1", "1.5", "12.345", "true", "2024-01-02 00:00:00", "2024-01-02 03:04:05.000006", "03:04:05.5", "a|b\\N\n€", "bytes:017c5c0aff"},
				{"NULL", "NULL", "NULL", "NULL", "NULL", "NULL", "NULL", "NULL", "NULL"},
			}
			check("new table: every value reads back equal", reflect.DeepEqual(back, want), fmt.Sprintf("%q", back))

			// 2. An existing table with VARCHAR and NVARCHAR: the escape and
			// NULL rule, LATIN9 and UTF-8 in one file.
			if _, err := c.ExecContext(ctx, "CREATE TABLE ICX_GO_B2_TXT (ID INTEGER, V VARCHAR(20), NV NVARCHAR(20)) DISTRIBUTE ON RANDOM"); err != nil {
				t.Fatal(err)
			}
			var txt [][]any
			for k, v := range liveB2Texts {
				txt = append(txt, []any{k, v, v})
			}
			res, err = LoadRows(ctx, c, "ICX_GO_B2_TXT", txt, nil)
			if err != nil {
				t.Fatalf("existing table: %v", err)
			}
			check("existing table: inserted = rows, not created",
				res.Inserted == int64(len(liveB2Texts)) && !res.Created, *res)
			back = liveB2Rows(t, ctx, c, "SELECT ID, V, NV FROM ICX_GO_B2_TXT ORDER BY ID")
			var bad []string
			for k, v := range liveB2Texts {
				w := liveB2Norm(v)
				if k >= len(back) || back[k][1] != w || back[k][2] != w {
					bad = append(bad, fmt.Sprintf("%d %q", k, v))
				}
			}
			check(`escape rule: NULL '' \ | CR LF \N NULL TAB euro read back equal`,
				len(bad) == 0 && len(back) == len(liveB2Texts), bad)
			_, err = LoadRows(ctx, c, "ICX_GO_B2_TXT", [][]any{{99, "你", "x"}}, nil)
			n := len(liveB2Rows(t, ctx, c, "SELECT ID FROM ICX_GO_B2_TXT"))
			check("LATIN9 refusal names row and column, nothing loaded",
				errors.Is(err, ErrLoadValue) && err != nil && strings.Contains(err.Error(), "row 1") &&
					strings.Contains(err.Error(), "V") && n == len(liveB2Texts), err)
			if _, err = LoadRows(ctx, c, "ICX_GO_B2_TXT", [][]any{{100, nil, "你\U0001F600"}}, nil); err != nil {
				t.Fatal(err)
			}
			back = liveB2Rows(t, ctx, c, "SELECT NV FROM ICX_GO_B2_TXT WHERE ID = 100")
			check("NVARCHAR: CJK and an emoji round-trip", len(back) == 1 && back[0][0] == "你\U0001F600", back)

			// 3. A CSV file with a header, into a new table.
			dir := t.TempDir()
			path := filepath.Join(dir, "in.csv")
			csvText := "ID,CODE,AMOUNT,NOTE,WHEN\r\n" +
				"1,00123,1.50,\"a, \"\"q\"\"\nline\",2024-01-02 03:04:05\r\n" +
				"2,77,-12.5,,2024-02-29 00:00:00.25\r\n" +
				"3,78,0.25,\"\",2024-03-01 10:00:00\r\n"
			if err := os.WriteFile(path, []byte(csvText), 0o600); err != nil {
				t.Fatal(err)
			}
			res, err = LoadCSV(ctx, c, "ICX_GO_B2_CSV", path, nil)
			if err != nil {
				t.Fatalf("CSV: %v", err)
			}
			check("CSV: 3 rows, created", res.Inserted == 3 && res.Created, *res)
			got = types("ICX_GO_B2_CSV")
			check("CSV: types from every row", reflect.DeepEqual(got, []string{"BIGINT",
				"NATIONAL CHARACTER VARYING(5)", "NUMERIC(4,2)", "NATIONAL CHARACTER VARYING(11)", "TIMESTAMP"}), got)
			back = liveB2Rows(t, ctx, c, "SELECT * FROM ICX_GO_B2_CSV ORDER BY ID")
			check("CSV: values, NULL and '' read back", len(back) == 3 &&
				reflect.DeepEqual(back[0][:4], []string{"1", "00123", "1.50", "a, \"q\"\nline"}) &&
				back[1][3] == "NULL" && back[2][3] == "" && back[1][4] == "2024-02-29 00:00:00.25", fmt.Sprintf("%q", back))

			// 4. One bad row: MaxErrors 0 fails, MaxErrors 1 counts it.
			if _, err := c.ExecContext(ctx, "CREATE TABLE ICX_GO_B2_ERR (I INTEGER, T VARCHAR(1)) DISTRIBUTE ON RANDOM"); err != nil {
				t.Fatal(err)
			}
			three := [][]any{{1, "a"}, {2, "toolong"}, {3, "c"}}
			_, err = LoadRows(ctx, c, "ICX_GO_B2_ERR", three, nil)
			var bre *BadRowsError
			n = len(liveB2Rows(t, ctx, c, "SELECT I FROM ICX_GO_B2_ERR"))
			check("MaxErrors 0: one bad row fails the load, nothing loaded",
				errors.As(err, &bre) && len(bre.BadRows) == 1 && bre.BadRows[0].Row == 2 &&
					bre.BadRows[0].Column == "T" && n == 0, err)
			res, err = LoadRows(ctx, c, "ICX_GO_B2_ERR", three, &LoadOptions{MaxErrors: 1})
			back = liveB2Rows(t, ctx, c, "SELECT I, T FROM ICX_GO_B2_ERR ORDER BY I")
			check("MaxErrors 1: inserted 2, rejected 1, row 2 named", err == nil && res.Inserted == 2 &&
				res.Rejected == 1 && len(res.BadRows) == 1 && res.BadRows[0].Row == 2 && res.BadRows[0].Column == "T" &&
				reflect.DeepEqual(back, [][]string{{"1", "a"}, {"3", "c"}}), fmt.Sprintf("%v %+v %q", err, res, back))
			_, err = LoadRows(ctx, c, "ICX_GO_B2_ERR", [][]any{{4, "a"}, {5, "b"}, {6, "toolong"}, {7, "toolong"}},
				&LoadOptions{MaxErrors: 1})
			n = len(liveB2Rows(t, ctx, c, "SELECT I FROM ICX_GO_B2_ERR"))
			check("MaxErrors 1 with 2 bad rows: fails, nothing loaded", errors.As(err, &bre) && n == 2, err)

			// Floats: NaN, infinity and a float into NUMERIC.
			if _, err := c.ExecContext(ctx, "CREATE TABLE ICX_GO_B2_F (F DOUBLE PRECISION, R REAL, N NUMERIC(12,9)) DISTRIBUTE ON RANDOM"); err != nil {
				t.Fatal(err)
			}
			_, err = LoadRows(ctx, c, "ICX_GO_B2_F", [][]any{{math.NaN(), 1.0, 1}}, nil)
			check("NaN in DOUBLE: the server refuses the row", errors.As(err, &bre), err)
			_, err = LoadRows(ctx, c, "ICX_GO_B2_F", [][]any{{1.0, math.Inf(1), 1}}, nil)
			check("inf in REAL: refused on the client", errors.Is(err, ErrLoadValue) && strings.Contains(err.Error(), "R"), err)
			if _, err = LoadRows(ctx, c, "ICX_GO_B2_F", [][]any{{math.Inf(1), 2.5, 1e-07}}, nil); err != nil {
				t.Fatal(err)
			}
			back = liveB2Rows(t, ctx, c, "SELECT F, R, N FROM ICX_GO_B2_F")
			check("inf in DOUBLE, 1e-07 into NUMERIC(12,9) (positional)",
				reflect.DeepEqual(back, [][]string{{"+Inf", "2.5", "0.000000100"}}), back)

			// 5. The rollback cases.
			_, err = LoadRows(ctx, c, "ICX_GO_B2_RB1", [][]any{{1, "a"}, {2, "toolong"}},
				&LoadOptions{Columns: []LoadColumn{{"I", "INTEGER"}, {"T", "VARCHAR(1)"}}})
			check("own transaction: a failed load into a new table leaves no table",
				errors.As(err, &bre) && !exists("ICX_GO_B2_RB1"), err)
			tx, err := c.BeginTx(ctx, nil)
			if err != nil {
				t.Fatal(err)
			}
			res, err = LoadRows(ctx, c, "ICX_GO_B2_RB2", [][]any{{1}, {2}}, &LoadOptions{Columns: []LoadColumn{{Name: "I"}}})
			check("caller transaction: the load runs in it", err == nil && res.Inserted == 2, err)
			if err := tx.Rollback(); err != nil {
				t.Fatal(err)
			}
			check("caller transaction: Rollback removes the table and the rows", !exists("ICX_GO_B2_RB2"), nil)
			tx, err = c.BeginTx(ctx, nil)
			if err != nil {
				t.Fatal(err)
			}
			_, err = LoadRows(ctx, c, "ICX_GO_B2_RB3", [][]any{{1, "toolong"}},
				&LoadOptions{Columns: []LoadColumn{{"I", "INTEGER"}, {"T", "VARCHAR(1)"}}})
			_ = tx.Rollback()
			check("caller transaction: a failed load, Rollback, no table", errors.As(err, &bre) && !exists("ICX_GO_B2_RB3"), err)
			tx, err = c.BeginTx(ctx, nil)
			if err != nil {
				t.Fatal(err)
			}
			if _, err = LoadRows(ctx, c, "ICX_GO_B2_RB4", [][]any{{1}}, &LoadOptions{Columns: []LoadColumn{{Name: "I"}}}); err != nil {
				t.Fatal(err)
			}
			if err := tx.Commit(); err != nil {
				t.Fatal(err)
			}
			back = liveB2Rows(t, ctx, c, "SELECT I FROM ICX_GO_B2_RB4")
			check("caller transaction: Commit keeps the table", exists("ICX_GO_B2_RB4") && reflect.DeepEqual(back, [][]string{{"1"}}), back)

			// 6. localdatadir: the temporary file is inside it and removed.
			root := t.TempDir()
			// A DSN value escapes '\' and a quote with '\' (as libpq does), so a
			// Windows path goes in quotes with each '\' doubled.
			quoted := "'" + strings.NewReplacer(`\`, `\\`, "'", `\'`).Replace(root) + "'"
			db2 := live152OpenDSN(t, live152DSN(host)+" localdatadir="+quoted)
			c2, err := db2.Conn(ctx)
			if err != nil {
				t.Fatal(err)
			}
			res, err = LoadRows(ctx, c2, "ICX_GO_B2_TXT", [][]any{{200, "ld", "ld"}}, nil)
			left, _ := os.ReadDir(root)
			check("localdatadir: the load works, the directory is empty after it", err == nil && res.Inserted == 1 && len(left) == 0,
				fmt.Sprint(err, left))
			_ = c2.Close()
			_ = db2.Close()

			// 7. A view is refused.
			if _, err := c.ExecContext(ctx, "CREATE VIEW ICX_GO_B2_VIEW AS SELECT 1 AS I"); err != nil {
				t.Fatal(err)
			}
			_, err = LoadRows(ctx, c, "ICX_GO_B2_VIEW", [][]any{{1}}, nil)
			check("a view is refused", errors.Is(err, ErrLoadArgument) && err != nil && strings.Contains(err.Error(), "not a table"), err)
			if _, err := c.ExecContext(ctx, "DROP VIEW ICX_GO_B2_VIEW"); err != nil {
				t.Fatal(err)
			}

			// 8. The name rule: a plain name folds like SQL, a quoted name
			// keeps its case.
			if _, err := c.ExecContext(ctx, "CREATE TABLE ICX_GO_B2_CASE (ID INTEGER, NAME VARCHAR(10)) DISTRIBUTE ON RANDOM"); err != nil {
				t.Fatal(err)
			}
			res, err = LoadRows(ctx, c, "icx_go_b2_case", [][]any{{1, "a"}},
				&LoadOptions{Columns: []LoadColumn{{Name: "id"}, {Name: "name"}}, Schema: strings.ToLower(schema)})
			back = liveB2Rows(t, ctx, c, "SELECT ID, NAME FROM ICX_GO_B2_CASE")
			check("name rule: plain lower-case name loads ICX_GO_B2_CASE", err == nil && !res.Created &&
				reflect.DeepEqual(back, [][]string{{"1", "a"}}), fmt.Sprint(err, back))
			res, err = LoadRows(ctx, c, "icx_go_b2_straße", [][]any{{1}}, &LoadOptions{Columns: []LoadColumn{{Name: "id"}}})
			folded, ferr := cat.FoldName(ctx, "icx_go_b2_straße")
			check("name rule: plain icx_go_b2_straße loads ICX_GO_B2_STRAßE, as the catalog folds it",
				err == nil && ferr == nil && res.Created && folded == "ICX_GO_B2_STRAßE" && exists("ICX_GO_B2_STRAßE") &&
					!exists("ICX_GO_B2_STRASSE"), fmt.Sprint(err, " ", folded))
			res, err = LoadRows(ctx, c, `"icx_go_b2_case"`, [][]any{{2}}, &LoadOptions{Columns: []LoadColumn{{Name: `"id"`}}})
			check("name rule: a quoted name keeps its case", err == nil && res.Created && exists("icx_go_b2_case"), err)

			// 10. Review of PR #1113: the driver's own DATE, TIME and
			// TIMESTAMP values (SELECT, then LoadRows) copy back exactly.
			if _, err := c.ExecContext(ctx, "CREATE TABLE ICX_GO_B2_TSRC (ID INTEGER, D DATE, TM TIME, TS TIMESTAMP) DISTRIBUTE ON RANDOM"); err != nil {
				t.Fatal(err)
			}
			if _, err := c.ExecContext(ctx, "CREATE TABLE ICX_GO_B2_TCOPY (ID INTEGER, D DATE, TM TIME, TS TIMESTAMP) DISTRIBUTE ON RANDOM"); err != nil {
				t.Fatal(err)
			}
			if _, err := c.ExecContext(ctx, "INSERT INTO ICX_GO_B2_TSRC VALUES (1, '2024-01-02', '03:04:05.5', '2024-01-02 03:04:05.000006'), "+
				"(2, '0001-01-01', '00:00:00', '9999-12-31 23:59:59.999999'), (3, NULL, NULL, NULL)"); err != nil {
				// NPS 7.2 has no multi-row VALUES: one row at a time.
				for _, v := range []string{"(1, '2024-01-02', '03:04:05.5', '2024-01-02 03:04:05.000006')",
					"(2, '0001-01-01', '00:00:00', '9999-12-31 23:59:59.999999')", "(3, NULL, NULL, NULL)"} {
					if _, err := c.ExecContext(ctx, "INSERT INTO ICX_GO_B2_TSRC VALUES "+v); err != nil {
						t.Fatal(err)
					}
				}
			}
			var copyRows [][]any
			for _, q := range []string{"SELECT ID, D, TM, TS FROM ICX_GO_B2_TSRC ORDER BY ID"} {
				rs, err := c.QueryContext(ctx, q)
				if err != nil {
					t.Fatal(err)
				}
				for rs.Next() {
					vals := make([]any, 4)
					ptrs := []any{&vals[0], &vals[1], &vals[2], &vals[3]}
					if err := rs.Scan(ptrs...); err != nil {
						t.Fatal(err)
					}
					copyRows = append(copyRows, vals)
				}
				if err := rs.Close(); err != nil {
					t.Fatal(err)
				}
			}
			res, err = LoadRows(ctx, c, "ICX_GO_B2_TCOPY", copyRows, nil)
			var diff int
			if err == nil {
				err = c.QueryRowContext(ctx, "SELECT COUNT(*) FROM ((SELECT * FROM ICX_GO_B2_TSRC EXCEPT SELECT * FROM ICX_GO_B2_TCOPY) "+
					"UNION ALL (SELECT * FROM ICX_GO_B2_TCOPY EXCEPT SELECT * FROM ICX_GO_B2_TSRC)) X").Scan(&diff)
			}
			back = liveB2Rows(t, ctx, c, "SELECT ID, D::VARCHAR(30), TM::VARCHAR(30), TS::VARCHAR(30) FROM ICX_GO_B2_TCOPY ORDER BY ID")
			check("SELECT then LoadRows: DATE, TIME and TIMESTAMP copy back exactly", err == nil && res.Inserted == 3 && diff == 0,
				fmt.Sprintf("%v diff %d %q", err, diff, back))
			t.Logf("copied: %q", back)
			res, err = LoadRows(ctx, c, "ICX_GO_B2_TNEW", [][]any{copyRows[0][1:], copyRows[1][1:]},
				&LoadOptions{Columns: []LoadColumn{{Name: "D"}, {Name: "TM"}, {Name: "TS"}}})
			got = types("ICX_GO_B2_TNEW")
			check("new table from the driver's values: TIMESTAMP, TIME, TIMESTAMP", err == nil && res.Inserted == 2 &&
				reflect.DeepEqual(got, []string{"TIMESTAMP", "TIME", "TIMESTAMP"}), fmt.Sprint(err, got))
			_, err = LoadRows(ctx, c, "ICX_GO_B2_TCOPY", [][]any{{9, time.Date(2024, 1, 2, 3, 4, 5, 0, time.UTC), nil, nil}}, nil)
			check("a time of day into DATE is refused on the client", errors.Is(err, ErrLoadValue), err)

			// 11. The rules of the rust review: a plain dotted name is
			// refused before any statement; Transaction refuses COMMIT.
			_, err = LoadRows(ctx, c, strings.ToLower(schema)+".icx_go_b2_dot", [][]any{{1}}, &LoadOptions{Columns: []LoadColumn{{Name: "A"}}})
			check("a plain dotted name is refused, no table", errors.Is(err, ErrLoadArgument) && !exists("ICX_GO_B2_DOT") &&
				!exists(strings.ToUpper(schema)+".ICX_GO_B2_DOT"), err)
			err = Transaction(ctx, c, nil, func(tx *sql.Tx) error {
				if _, err := tx.ExecContext(ctx, "INSERT INTO ICX_GO_B2_RB4 VALUES (5)"); err != nil {
					return err
				}
				_, err := tx.ExecContext(ctx, "COMMIT")
				return err
			})
			back = liveB2Rows(t, ctx, c, "SELECT I FROM ICX_GO_B2_RB4 ORDER BY I")
			check("Transaction refuses COMMIT inside, the block rolls back", errors.Is(err, ErrTransactionControl) &&
				reflect.DeepEqual(back, [][]string{{"1"}}), fmt.Sprint(err, back))

			// 9. JSON, JSONB and JSONPATH take UTF-8 (NPS 11 only).
			if nps11 {
				for _, tv := range [][2]string{{"JSON", `{"a":"é€你😀|\\"}`}, {"JSONB", `{"a": "é€你😀"}`}, {"JSONPATH", `$."é€你😀"`}} {
					tbl := "ICX_GO_B2_" + tv[0]
					if _, err := c.ExecContext(ctx, "CREATE TABLE "+tbl+" (ID INTEGER, J "+tv[0]+") DISTRIBUTE ON RANDOM"); err != nil {
						t.Fatal(err)
					}
					res, err = LoadRows(ctx, c, tbl, [][]any{{1, tv[1]}}, nil)
					back = liveB2Rows(t, ctx, c, "SELECT ID, J FROM "+tbl)
					check(tv[0]+": a non-ASCII value round-trips", err == nil && res.Inserted == 1 &&
						reflect.DeepEqual(back, [][]string{{"1", tv[1]}}), fmt.Sprint(err, back))
				}
			}
		})
	}
}
