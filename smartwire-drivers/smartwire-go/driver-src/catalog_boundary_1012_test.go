package smartwire

// #1012: the catalog package (catalog/) gives its SQL to the driver with
// "?" placeholders and the values as parameters. This test puts each SQL
// text that the reference reader builds (catalog/testdata/
// reference_1012.json) through the literal code of the driver. A name with
// a double quote, a single quote, a '?' or a ':name' must stay inside its
// quotes. No appliance.

import (
	"database/sql/driver"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/catalog"
)

func TestCatalogSQLThroughTheLiteralCode1012(t *testing.T) {
	b, err := os.ReadFile(filepath.Join("catalog", "testdata", "reference_1012.json"))
	if err != nil {
		t.Fatal(err)
	}
	var ref struct {
		Builds []struct {
			Key    string        `json:"key"`
			SQL    string        `json:"sql"`
			Values []interface{} `json:"values"`
			Error  string        `json:"error"`
		} `json:"builds"`
	}
	if err := json.Unmarshal(b, &ref); err != nil {
		t.Fatal(err)
	}
	built, weird := 0, false
	for _, c := range ref.Builds {
		if c.Error != "" {
			continue
		}
		args := make([]driver.Value, len(c.Values))
		for i, v := range c.Values {
			if f, ok := v.(float64); ok {
				args[i] = int64(f)
			} else {
				args[i] = v
			}
		}
		sql, err := nzInterpolate(c.SQL, args)
		if err != nil {
			t.Errorf("%s: %v\n%s", c.Key, err, c.SQL)
			continue
		}
		built++
		if strings.Contains(sql, "?") && !strings.Contains(c.SQL, `"We`) && !strings.Contains(sql, "'it''s :schema ?'") {
			t.Errorf("%s: a placeholder is left: %s", c.Key, sql)
		}
		if strings.Contains(c.SQL, `"We`) {
			weird = true
			want := `FROM "We""ird ?:x {IDENT:schema} {FROM}".._v_table WHERE schema LIKE '%' AND tablename LIKE 'O''Brien?%' AND objtype LIKE '%' AND objid >  200000 ORDER BY`
			if !strings.Contains(sql, want) {
				t.Errorf("the name with special characters:\n got  %s\n want %s", sql, want)
			}
		}
	}
	if built < 40 || !weird {
		t.Fatalf("%d SQL texts built, the special name seen: %v", built, weird)
	}
}

// The check of a raw catalog value in the DDL renderer (catalog.
// CheckFragment) must read SQL text as the lexer of the driver does. A
// text that the check accepts has no ';' that the driver lexer sees and no
// lexer error; a text with such a ';' or error is refused.
func TestCatalogFragmentCheckAgreesWithTheDriverLexer1012(t *testing.T) {
	pieces := []string{"0", " ", ";", "'", "''", `"`, "--", "\n", "\r", "/*", "*/", "a;b", "\\", "'x;'", `"y;"`, "-- c;\n", "/* ; */", "\r;"}
	n := 0
	for _, a := range pieces {
		for _, b := range pieces {
			for _, c := range pieces {
				text := a + b + c
				n++
				semis := 0
				lexErr := scanSQLOutside(text, ';', func(int) error { semis++; return nil })
				err := catalog.CheckFragment(text, false)
				if err == nil && (lexErr != nil || semis > 0) {
					t.Errorf("%q: the check accepts it, the driver lexer gives %d ';' and the error %v", text, semis, lexErr)
				}
			}
		}
	}
	if n < 4000 {
		t.Fatalf("only %d texts", n)
	}
}
