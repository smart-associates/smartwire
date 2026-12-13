package catalog

// LINE END rule (CATALOG-AND-LOAD.md section 5.1 rule 9): NPS ends a --
// comment at the first CR or LF. The fragment check must read a catalog
// value in the same way as the server, or a ';' or an open literal after a
// CR passes as comment text.

import (
	"strings"
	"testing"
)

func TestCheckFragmentEndsCommentAtCR_B2(t *testing.T) {
	for s, want := range map[string]string{
		"x --c\r; DROP TABLE t":   "';'",
		"1 --'\r, '\n 2":          "string literal with no end",
		"1 --c\r\"open":           "quoted name with no end",
		"1 --c\r/* open":          "block comment with no end",
		"1 --c\r; DROP TABLE t\n": "';'",
	} {
		for _, final := range []bool{false, true} {
			if err := CheckFragment(s, final); err == nil || !strings.Contains(err.Error(), want) {
				t.Errorf("%q (finalSemicolon %v): %v, want an error with %q", s, final, err, want)
			}
		}
	}
	// A comment that ends at the CR is a closed comment.
	if err := CheckFragment("1 --c\r + 2", false); err != nil {
		t.Errorf("a comment closed by CR was refused: %v", err)
	}
}
