package smartwire

// Offline regression tests for defects found in the 2026-09 technical review.
// Every case here runs with no appliance, no network, no credentials.

import (
	"database/sql/driver"
	"strings"
	"testing"
)

// numeric32: the dscale==0 branch copied work[]'s NUL terminator, so every
// NUMERIC(p,0) value decoded as "123\x00".
func TestNumericScaleZeroHasNoTrailingNul(t *testing.T) {
	for _, tc := range []struct {
		low   TNumericDigit
		neg   bool
		scale int
		want  string
	}{
		{123, false, 0, "123"},
		{123, true, 0, "-123"},
		{150, false, 2, "1.50"},
	} {
		var v NumericVar
		v.scale, v.rscale = tc.scale, tc.scale
		v.data.digit[MAX_NUMERIC_DIGIT_COUNT-1] = tc.low
		if tc.neg {
			negate_128(&v.data)
		}
		got := get_str_from_var(&v, tc.scale)
		if got != tc.want {
			t.Fatalf("scale %d: got %q want %q", tc.scale, got, tc.want)
		}
		if strings.ContainsRune(got, 0) {
			t.Fatalf("decoded NUMERIC contains a NUL byte: %q", got)
		}
	}
}

// nzInterpolate: single pass, quote aware. The old strings.Replace loop let a
// bound value containing '?' swallow the next placeholder, planting the next
// value inside the first one's quotes.
func TestInterpolateSinglePass(t *testing.T) {
	q, err := nzInterpolate("SELECT * FROM t WHERE a = ? AND b = ?",
		[]driver.Value{"x?y", "' OR 1=1 --"})
	if err != nil {
		t.Fatal(err)
	}
	want := "SELECT * FROM t WHERE a = 'x?y' AND b = ''' OR 1=1 --'"
	if q != want {
		t.Fatalf("got  %q\nwant %q", q, want)
	}
}

func TestInterpolateQuestionMarkInsideLiteralIsText(t *testing.T) {
	q, err := nzInterpolate("UPDATE t SET note = 'why?' WHERE id = ?",
		[]driver.Value{int64(7)})
	if err != nil {
		t.Fatal(err)
	}
	want := "UPDATE t SET note = 'why?' WHERE id =  7"
	if q != want {
		t.Fatalf("got  %q\nwant %q", q, want)
	}
}

func TestInterpolateArityChecked(t *testing.T) {
	if _, err := nzInterpolate("SELECT ?", nil); err == nil {
		t.Fatal("missing parameter must error, not pass '?' through")
	}
	if _, err := nzInterpolate("SELECT 1", []driver.Value{int64(1)}); err == nil {
		t.Fatal("surplus parameter must error")
	}
}

// []byte parameters must hex-encode: %s printed raw bytes inside X'...', so a
// 0x27 byte closed the literal early.
func TestInterpolateBytesHexEncoded(t *testing.T) {
	q, err := nzInterpolate("INSERT INTO t VALUES (?)",
		[]driver.Value{[]byte{0x27, 0x3b, 0x00, 0xff}})
	if err != nil {
		t.Fatal(err)
	}
	want := "INSERT INTO t VALUES (X'273b00ff')"
	if q != want {
		t.Fatalf("got  %q\nwant %q", q, want)
	}
}

// A NUL in a string parameter truncates the statement on the wire; refuse it.
func TestInterpolateRejectsNulInString(t *testing.T) {
	if _, err := nzInterpolate("SELECT ?", []driver.Value{"a\x00b"}); err == nil {
		t.Fatal("NUL byte in a string parameter must be rejected")
	}
}

// (#46) A number renders with a leading space, so "100-?" with -1 cannot
// form the "--" line comment that drops the rest of the statement.
func TestInterpolateNegativeNumberCannotFormComment(t *testing.T) {
	q, err := nzInterpolate("SELECT * FROM a WHERE b > 100-? AND owner_id = ?", []driver.Value{int64(-1), "alice"})
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(q, "--") {
		t.Fatalf("rendered SQL contains --: %s", q)
	}
	if want := "SELECT * FROM a WHERE b > 100- -1 AND owner_id = 'alice'"; q != want {
		t.Fatalf("got %q, want %q", q, want)
	}
}
