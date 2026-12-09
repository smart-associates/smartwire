package smartwire

// (#817) Tests for the SQLSTATE of a server error. NPS sends only text; the
// rows of error-rules.json map it to a code. The wire tests are offline.

import (
	"bytes"
	"context"
	"errors"
	"os"
	"testing"
)

func serverErrAs(t *testing.T, text string) *Error {
	t.Helper()
	cn, _ := scriptedConn(wireError(text), wireReady())
	_, err := cn.ExecContext(context.Background(), "select 1", nil)
	var pe *Error
	if !errors.As(err, &pe) {
		t.Fatalf("%q: errors.As(*Error) is false; err = %#v", text, err)
	}
	return pe
}

func TestSQLState817ServerErrors(t *testing.T) {
	for _, c := range []struct{ text, state string }{
		{"ERROR:  relation does not exist SWTEST.ADMIN.NO_SUCH_TAB_XYZ\n", "42P01"},
		{"ERROR:  Divide by 0\n", "22012"},
		{"ERROR:  something new that no row knows\n", ""},
	} {
		pe := serverErrAs(t, c.text)
		if pe.SQLState() != c.state || string(pe.Code) != c.state {
			t.Errorf("%q: SQLState %q, Code %q; want %q", c.text, pe.SQLState(), pe.Code, c.state)
		}
		// The server text must stay exactly as sent: no prefix, no change.
		if pe.Error() != c.text {
			t.Errorf("%q: Error() = %q; the server text must not change", c.text, pe.Error())
		}
		if errors.Is(pe, ErrInFailedTransaction) {
			t.Errorf("%q: a server error is not a failed-transaction error", c.text)
		}
	}
}

func TestSQLState817RulesAreData(t *testing.T) {
	rules, err := parseErrorRules([]byte(`{"rules":[
	 {"rule_order":2,"is_active":true,"match":"boom","sqlstate":"XX002"},
	 {"rule_order":1,"is_active":true,"match":"boom","sqlstate":"XX001"},
	 {"rule_order":0,"is_active":false,"match":"boom","sqlstate":"XX000"}]}`))
	if err != nil {
		t.Fatal(err)
	}
	if got := sqlStateFor("big BOOM", rules); got != "XX001" {
		t.Errorf("lowest active rule_order must win; got %q", got)
	}
	if got := sqlStateFor("calm", rules); got != "" {
		t.Errorf("no match must give empty string; got %q", got)
	}
	for _, bad := range []string{`{}`, `{"rules":[{"rule_order":1,"is_active":true,"match":"x","sqlstate":"123"}]}`,
		`{"rules":[{"rule_order":1,"is_active":true,"match":"","sqlstate":"12345"}]}`} {
		if _, err := parseErrorRules([]byte(bad)); err == nil {
			t.Errorf("a broken table must be an error: %s", bad)
		}
	}
}

// Drift guard: the embedded table is the same file as the sync Python
// driver's error-rules.json, so one row changes both drivers.
func TestSQLState817MatchesPythonRules(t *testing.T) {
	py, err := os.ReadFile("../../smartwire-python/driver-src/smartwire/error-rules.json")
	if err != nil {
		t.Fatalf("the Python rules file must be readable from the repo: %v", err)
	}
	if !bytes.Equal(py, errorRulesJSON) {
		t.Fatal("driver-src/error-rules.json differs from smartwire-python/driver-src/smartwire/error-rules.json: copy the Python file over it")
	}
}
