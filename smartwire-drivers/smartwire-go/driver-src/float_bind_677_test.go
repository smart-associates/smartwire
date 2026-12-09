package smartwire

// Offline regression test for #677: a float parameter renders as
// CAST('<shortest text>' AS DOUBLE PRECISION), as JDBC does (#268/#358).
// NPS reads a bare number as NUMERIC first; a 17-digit double with a large
// or small exponent failed with "make_const: numeric value out of range".

import (
	"database/sql/driver"
	"math"
	"strconv"
	"strings"
	"testing"
)

func TestFloatBindsAsDoubleCast677(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, v := range []float64{math.MaxFloat64, 2.2250738585072014e-308, 1.2345678901234567e+38, -2.5, 0.1, 0} {
		q, err := nzInterpolate("SELECT ?", []driver.Value{v})
		if err != nil {
			t.Fatalf("%v: %v", v, err)
		}
		const pre, post = "SELECT  CAST('", "' AS DOUBLE PRECISION)"
		if !strings.HasPrefix(q, pre) || !strings.HasSuffix(q, post) {
			t.Fatalf("%v: got %q, want a DOUBLE PRECISION cast", v, q)
		}
		text := strings.TrimSuffix(strings.TrimPrefix(q, pre), post)
		back, err := strconv.ParseFloat(text, 64)
		if err != nil || back != v {
			t.Fatalf("%v: text %q reads back as %v (%v)", v, text, back, err)
		}
	}
	// a float32 goes as its exact double value
	q, err := nzInterpolate("SELECT ?", []driver.Value{float32(0.5)})
	if err != nil || q != "SELECT  CAST('0.5' AS DOUBLE PRECISION)" {
		t.Fatalf("float32: %q %v", q, err)
	}
	// integers stay bare
	if q, _ := nzInterpolate("SELECT ?", []driver.Value{int64(7)}); q != "SELECT  7" {
		t.Fatalf("int64: %q", q)
	}
}
