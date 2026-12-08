package smartwire

// Live test for #273 on every appliance in SMARTWIRE_TEST_HOSTS: a connect to
// a database that does not exist, and a wrong password, must show the server
// reason. It creates no object.

import (
	"database/sql"
	"os"
	"strings"
	"testing"
)

func TestLive273RefusalReason(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run("wrong database", func(t *testing.T) {
			dsn := strings.Replace(live152DSN(host), "dbname="+os.Getenv("SMARTWIRE_TEST_DB"), "dbname=NOSUCHDB_GO292", 1)
			db, _ := sql.Open("smartwire", dsn)
			defer db.Close()
			err := db.Ping()
			if err == nil || !strings.Contains(strings.ToLower(err.Error()), "does not exist") || strings.Contains(err.Error(), "connection setup failed") {
				t.Fatalf("error %v, want the server text (Database ... does not exist.)", err)
			}
			t.Logf("reason: %v", err)
		})
		t.Run("wrong password", func(t *testing.T) {
			db, _ := sql.Open("smartwire", strings.Replace(live152DSN(host), "password=", "password=x", 1))
			defer db.Close()
			err := db.Ping()
			if err == nil || strings.Contains(err.Error(), "connection setup failed") {
				t.Fatalf("error %v, want the server text", err)
			}
			t.Logf("reason: %v", err)
		})
	}
}
