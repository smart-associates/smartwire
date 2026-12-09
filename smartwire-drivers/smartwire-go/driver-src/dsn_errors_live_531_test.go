package smartwire

// Live test for #531 on every appliance in SMARTWIRE_TEST_HOSTS: a user
// that does not exist gets the Kerberos text, not "Unknown authentication
// response". The test creates nothing.

import (
	"database/sql"
	"fmt"
	"strings"
	"testing"
)

func TestLive531UnknownUserNamesKerberos(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			db, err := sql.Open("smartwire", fmt.Sprintf("host=%s port=5480 dbname=SWTEST user=SW531_NOSUCHU password=x sslmode=disable logLevel=OFF", host))
			if err != nil {
				t.Fatal(err)
			}
			defer db.Close()
			err = db.Ping()
			if err == nil || !strings.Contains(err.Error(), "Kerberos") {
				t.Fatalf("unknown user: %v", err)
			}
			t.Logf("unknown user: %v", err)
		})
	}
}
