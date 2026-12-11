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
