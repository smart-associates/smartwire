package smartwire

// LINE END rule (CATALOG-AND-LOAD.md section 5.1 rule 9): NPS 7.2 and NPS
// 11.2 end a -- comment at the first CR or LF (proved live: the text
// "SELECT 1 AS a --x" CR ", 2 AS b" gives two columns). Every statement
// scanner of the driver must read the text in the same way as the server.
// A scanner that waits for LF reads code as a comment. Then a bound value
// can land inside a literal that the server reads differently.
//
// The scanners: the placeholder scan (nzInterpolate, prepareTo), the ';'
// scan of ExecBatch (scanSQLOutside), the first-keyword scan and the scan
// after COMMIT (skipSpace, skipComment) and the SET DATESTYLE guard. The
// DDL fragment check of the catalog package has its own test there.

import (
	"context"
	"database/sql/driver"
	"strings"
	"testing"
)

// The injection case of the batch B2 brief. The server reads
// "SELECT 1 --'" CR ", '" LF " ?" as: a comment that ends at the CR, then
// ", " and a string literal with no end that holds the '?'. A scanner that
// ends the comment at LF only sees "?" after the LF as a placeholder and
// puts the value into the text, where the server reads the value as part of
// the open literal. The driver must refuse the text and send nothing.
const crInjection = "SELECT 1 --'\r, '\n ?"

func TestPlaceholderScanEndsCommentAtCR_B2(t *testing.T) {
	val := []driver.Value{"); DROP TABLE T; --"}
	got, err := nzInterpolate(crInjection, val)
	if err == nil {
		t.Fatalf("the value was put into the text: %q", got)
	}
	if !strings.Contains(err.Error(), "unterminated string literal") {
		t.Fatalf("err = %v, want the unterminated literal error", err)
	}
	if strings.Contains(got, "DROP") {
		t.Fatalf("the rendered text holds the value: %q", got)
	}
	// prepareTo counts no placeholder in the text: it refuses it too.
	cn := &conn{}
	elog.Initialize("OFF", "", "")
	if st, err := cn.prepareTo(crInjection, ""); err == nil {
		t.Fatalf("prepare accepted the text (NumInput %d)", st.NumInput())
	}
	// A '?' after "--c" CR is a placeholder and gets the value.
	got, err = nzInterpolate("SELECT 1 --c\r, ?", []driver.Value{"x"})
	if err != nil || got != "SELECT 1 --c\r, 'x'" {
		t.Fatalf("got %q, %v; want the bound value after the CR", got, err)
	}
}

func TestInjectionCaseSendsNothing_B2(t *testing.T) {
	cn, fc := scriptedConn()
	_, err := cn.ExecContext(context.Background(), crInjection, []driver.NamedValue{{Ordinal: 1, Value: "v"}})
	if err == nil {
		t.Fatal("the injection text ran")
	}
	if fc.written.Len() != 0 {
		t.Fatalf("the driver sent %q", fc.written.String())
	}
	_, err = cn.QueryContext(context.Background(), crInjection, []driver.NamedValue{{Ordinal: 1, Value: "v"}})
	if err == nil {
		t.Fatal("the injection query ran")
	}
	if fc.written.Len() != 0 {
		t.Fatalf("the driver sent %q", fc.written.String())
	}
}

func TestSemicolonScanEndsCommentAtCR_B2(t *testing.T) {
	var at []int
	if err := scanSQLOutside("SELECT 1 --c\r; SELECT 2", ';', func(i int) error { at = append(at, i); return nil }); err != nil {
		t.Fatal(err)
	}
	if len(at) != 1 || at[0] != 13 {
		t.Fatalf("';' offsets = %v, want [13]", at)
	}
	// The injection case is an unterminated literal for this scan too.
	if err := scanSQLOutside(crInjection, ';', func(int) error { return nil }); err == nil {
		t.Fatal("the ';' scan accepted the injection text")
	}
}

func TestKeywordScanEndsCommentAtCR_B2(t *testing.T) {
	if kw := firstKeyword("-- c\rCOMMIT"); kw != "COMMIT" {
		t.Errorf("firstKeyword = %q, want COMMIT", kw)
	}
	if kw := firstKeyword("-- c\rROLLBACK\n"); kw != "ROLLBACK" {
		t.Errorf("firstKeyword = %q, want ROLLBACK", kw)
	}
	// The text after COMMIT and a CR comment is a second statement.
	if !hasMoreSQLAfterCommit("COMMIT -- c\r DELETE FROM T") {
		t.Error("hasMoreSQLAfterCommit missed the statement after the CR")
	}
}

func TestDatestyleGuardEndsCommentAtCR_B2(t *testing.T) {
	for _, q := range []string{
		"SELECT 1 -- c\r; SET DATESTYLE TO SQL",
		"-- c\rSET DATESTYLE TO SQL",
	} {
		if !setsDatestyle(q) {
			t.Errorf("%q: the SET DATESTYLE after the CR was not found", q)
		}
	}
}
