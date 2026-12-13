package smartwire

// Review 2 of PR #1113: a dotted column name stays refused unless the
// caller quotes it (cross-driver rule). The README example must work: the
// column price.usd is "\"price.usd\"" in Go, and the CSV header field
// """price.usd""" (CSV doubles a quote inside a quoted field).

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLoadQuotedDottedNamesAsTheReadmeSays_B2R2(t *testing.T) {
	f := newLoadFake()
	c := loadConn(t, f, nil)
	if _, err := LoadMaps(bctx, c, "ICX_DOT_MAP", []map[string]any{{"\"price.usd\"": 1}}, nil); err != nil {
		t.Fatalf("map key: %v", err)
	}
	path := filepath.Join(t.TempDir(), "p.csv")
	if err := os.WriteFile(path, []byte("\"\"\"price.usd\"\"\"\n1\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadCSV(bctx, c, "ICX_DOT_CSV", path, nil); err != nil {
		t.Fatalf("CSV header: %v", err)
	}
	if len(f.created) != 2 || !strings.Contains(f.created[0], `("price.usd" `) || !strings.Contains(f.created[1], `("price.usd" `) {
		t.Fatalf("created %q", f.created)
	}
}
