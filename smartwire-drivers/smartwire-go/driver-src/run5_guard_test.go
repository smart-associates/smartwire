package smartwire

// Offline regression test for #93: a non-finite float is refused before
// anything goes on the wire. No appliance, no network.

import (
	"database/sql/driver"
	"math"
	"strings"
	"testing"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/oid"
)

func TestNonFiniteFloatRefusedAndNoQuerySent(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, v := range []driver.Value{math.NaN(), math.Inf(1), math.Inf(-1), float32(math.Inf(1)), float32(math.NaN())} {
		if _, err := nzInterpolate("SELECT * FROM t WHERE price < ?", []driver.Value{v}); err == nil ||
			!strings.Contains(err.Error(), "not a finite number") {
			t.Fatalf("%v: nzInterpolate err = %v, want a refusal", v, err)
		}
		rc := &recordConn{}
		st := &stmt{cn: &conn{c: rc}, query: "SELECT * FROM t WHERE price < ?", paramTyps: make([]oid.Oid, 1)}
		if _, err := st.execQuery([]driver.Value{v}); err == nil {
			t.Fatalf("%v: execQuery accepted a non-finite float", v)
		}
		if _, _, err := st.exec([]driver.Value{v}); err == nil {
			t.Fatalf("%v: exec accepted a non-finite float", v)
		}
		if rc.written.Len() != 0 {
			t.Fatalf("%v: %d bytes went on the wire", v, rc.written.Len())
		}
	}
	q, err := nzInterpolate("SELECT ?", []driver.Value{12.5})
	if err != nil || q != "SELECT  CAST('12.5' AS DOUBLE PRECISION)" {
		t.Fatalf("finite control: %q %v", q, err)
	}
}
