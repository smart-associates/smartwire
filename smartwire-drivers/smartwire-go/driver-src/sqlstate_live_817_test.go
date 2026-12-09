package smartwire

// Live test for GH #817 on every appliance in SMARTWIRE_TEST_HOSTS. It
// creates no object.

import (
	"errors"
	"testing"
)

func TestLive817SQLState(t *testing.T) {
	for _, host := range live152Hosts(t) {
		db := live152Open(t, host)
		for _, c := range []struct{ q, state string }{
			{"select * from no_such_tab_817_xyz", "42P01"},
			{"select 1/0", "22012"},
		} {
			rows, err := db.Query(c.q)
			if err == nil {
				rows.Close()
				t.Fatalf("%q: no error", c.q)
			}
			var pe *Error
			if !errors.As(err, &pe) || pe.SQLState() != c.state {
				t.Errorf("%q: SQLState want %s; err = %v", c.q, c.state, err)
			}
			t.Logf("%q -> %s | %s", c.q, pe.SQLState(), err)
		}
		db.Close()
	}
}
