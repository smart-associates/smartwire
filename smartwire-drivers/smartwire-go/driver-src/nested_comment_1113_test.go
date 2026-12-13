package smartwire

// NPS block comments NEST (proved live on NPS 7.2 and 11.2). Every
// statement scanner of the driver counts the depth of "/*" and "*/", so a
// '?', a ';' or a SET inside a nested comment is data, and the text after
// the outer end is code again. The scanners are the placeholder scan
// (nzInterpolate), the ';' scan of ExecBatch (scanSQLOutside) and the word
// scan of the first keyword and of the SET DATESTYLE guard (skipSpace).

import (
	"database/sql/driver"
	"testing"
)

func TestPlaceholderScanCountsNestedBlockComments(t *testing.T) {
	one := []driver.Value{"x"}
	for _, tc := range []struct{ q, want string }{
		// The '?' inside the nested comment is not a placeholder; the last one is.
		{"SELECT /* a /* ? */ ? */ ?", "SELECT /* a /* ? */ ? */ 'x'"},
		{"SELECT /* /* /* ? */ */ ? */ ?", "SELECT /* /* /* ? */ */ ? */ 'x'"},
		{"SELECT ? /* /* */ ? */", "SELECT 'x' /* /* */ ? */"},
	} {
		got, err := nzInterpolate(tc.q, one)
		if err != nil || got != tc.want {
			t.Errorf("%q:\n got  %q (err %v)\n want %q", tc.q, got, err, tc.want)
		}
	}
	// A comment that is opened twice and closed once has no end.
	for _, bad := range []string{"SELECT /* a /* b */ ?", "SELECT /* /* /* x */ */ ?"} {
		if _, err := nzInterpolate(bad, one); err == nil {
			t.Errorf("%q: a nested comment with no end must fail the render", bad)
		}
	}
}

func TestSemicolonScanCountsNestedBlockComments(t *testing.T) {
	count := func(q string) int {
		n := 0
		if err := scanSQLOutside(q, ';', func(int) error { n++; return nil }); err != nil {
			t.Fatalf("%q: %v", q, err)
		}
		return n
	}
	if n := count("INSERT INTO t VALUES (1) /* a /* ; */ ; */"); n != 0 {
		t.Errorf("a ';' inside a nested comment counted %d times", n)
	}
	if n := count("INSERT INTO t VALUES (1) /* a /* b */ c */ ; DROP TABLE t"); n != 1 {
		t.Errorf("the ';' after a nested comment counted %d times, want 1", n)
	}
	// ExecBatch takes ONE statement: the ';' after the nested comment is refused.
	if err := checkBatchQuery("INSERT INTO t VALUES (?) /* a /* b */ c */ ; DROP TABLE t"); err == nil {
		t.Error("checkBatchQuery accepted a second statement after a nested comment")
	}
	if err := checkBatchQuery("INSERT INTO t VALUES (?) /* a /* b ; */ ; */"); err != nil {
		t.Errorf("a ';' inside a nested comment is data: %v", err)
	}
}

func TestKeywordScanCountsNestedBlockComments(t *testing.T) {
	for q, want := range map[string]string{
		"/* a /* b */ c */ insert into t values (1)":      "INSERT",
		"/* a /* delete */ */ /* /* */ */ update t set a": "UPDATE",
		"-- c\r insert into t":                            "INSERT", // NPS ends a -- comment at a carriage return
	} {
		if got := firstKeyword(q); got != want {
			t.Errorf("firstKeyword(%q) = %q, want %q", q, got, want)
		}
	}
}

func TestSetDatestyleGuardCountsNestedBlockComments(t *testing.T) {
	for _, q := range []string{
		// The SET follows a nested comment: it is code.
		"/* a /* b */ c */ SET DATESTYLE TO SQL",
		// A ';' after a comment starts a statement (the comment case used to skip the ';').
		"SELECT 1 /* x */; SET DATESTYLE TO SQL",
		"SELECT 1 -- x\n; SET DATESTYLE TO SQL",
		"SELECT 1 /* a /* b */ c */ ; SET DATESTYLE TO SQL",
	} {
		if !setsDatestyle(q) {
			t.Errorf("not detected: %q", q)
		}
	}
	for _, q := range []string{
		// The SET is inside a nested comment: data.
		"/* a /* b */ SET DATESTYLE TO SQL */ SELECT 1",
		"SELECT 1 /* /* */ ; SET DATESTYLE TO SQL */",
	} {
		if setsDatestyle(q) {
			t.Errorf("false refusal: %q", q)
		}
	}
}
