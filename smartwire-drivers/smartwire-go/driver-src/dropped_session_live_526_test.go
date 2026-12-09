package smartwire

// Live test for #526 on every appliance in SMARTWIRE_TEST_HOSTS. A second
// session drops the idle pooled session. The next QueryRow, Exec and Begin
// on the pool must succeed: ResetSession reports driver.ErrBadConn and
// database/sql opens a new connection. The session is idle when it is
// dropped, so no statement runs on it (NPS 7.2 rule, see #188).

import (
	"database/sql"
	"fmt"
	"testing"
	"time"
)

func TestLive526DroppedIdleSession(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			db := live152Open(t, host)
			defer db.Close()
			admin := live152Open(t, host)
			defer admin.Close()
			for _, call := range []string{"QueryRow", "Exec", "Begin"} {
				var sid int64
				if err := db.QueryRow("SELECT current_sid").Scan(&sid); err != nil {
					t.Fatalf("sid: %v", err)
				}
				if _, err := admin.Exec(fmt.Sprintf("DROP SESSION %d", sid)); err != nil {
					t.Fatalf("drop session: %v", err)
				}
				time.Sleep(500 * time.Millisecond)
				var err error
				switch call {
				case "QueryRow":
					var one int
					err = db.QueryRow("SELECT 1").Scan(&one)
				case "Exec":
					_, err = db.Exec("SELECT 1")
				case "Begin":
					var tx *sql.Tx
					if tx, err = db.Begin(); err == nil {
						err = tx.Rollback()
					}
				}
				if err != nil {
					t.Errorf("%s after DROP SESSION: %v", call, err)
				}
			}
		})
	}
}
