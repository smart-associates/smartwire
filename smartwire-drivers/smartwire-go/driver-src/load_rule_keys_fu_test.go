package smartwire

import (
	"strings"
	"testing"
)

// Contract 7.5 rule 11: the driver refuses a bulk-load.json that holds a
// key or value it does not implement (active rows only).
func TestLoadRuleKeysRefusedFU(t *testing.T) {
	cases := []struct{ name, from, to string }{
		{"stat", `"stat": "min_value"`, `"stat": "min_valu"`},
		{"template", `NUMERIC({precision},0)`, `NUMERIC({precison},0)`},
		{"option", `"value": "'|'"`, `"value": "{log_dir}"`},
		{"ignore_case", `"ignore_case": true`, `"ignore_case": "no"`},
		{"escape", `"escape": "\\"`, `"escape": "\\\\"`},
		{"csvkey", `"strip_bom": true`, `"strip_bom": true, "surprise": 1`},
		{"encoding", `"encoding": "latin9"`, `"encoding": "latin2"`},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if !strings.Contains(string(bulkLoadFile), c.from) {
				t.Fatalf("the shipped file has no %q", c.from)
			}
			doc := strings.Replace(string(bulkLoadFile), c.from, c.to, 1)
			if _, err := parseLoadDoc([]byte(doc)); err == nil {
				t.Fatalf("the driver accepted a file with %s", c.to)
			}
		})
	}
	if _, err := parseLoadDoc(bulkLoadFile); err != nil {
		t.Fatalf("the shipped file must load: %v", err)
	}
}
