package smartwire

// Live test for #134 phase 2 on every appliance in SMARTWIRE_TEST_HOSTS (see
// tx_live_152_test.go). It creates no object. Over TLS, the default
// connection must work. With require_forward_secrecy=true the connection
// must work on a forward-secret session, or fail with an error that names
// the protocol and the cipher. NPS 7.2 negotiates
// TLS_RSA_WITH_AES_128_CBC_SHA256 with this driver; NPS 11.2 negotiates ECDHE.

import (
	"database/sql"
	"strings"
	"testing"
)

func TestLive134ForwardSecrecy(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			dsn := strings.Replace(live152DSN(host), "sslmode=disable", "sslmode=require securityLevel=3", 1)
			ping := func(extra string) error {
				db, err := sql.Open("smartwire", dsn+extra)
				if err != nil {
					return err
				}
				defer db.Close()
				var one int
				return db.QueryRow("SELECT 1").Scan(&one)
			}
			if err := ping(""); err != nil {
				t.Fatalf("TLS connection with the default: %v", err)
			}
			err := ping(" require_forward_secrecy=true")
			switch {
			case err == nil:
				t.Logf("forward-secret session: require_forward_secrecy=true connects")
			case strings.Contains(err.Error(), "TLS session without forward secrecy (TLS 1.2 TLS_RSA_"):
				t.Logf("refused as expected: %v", err)
			default:
				t.Fatalf("require_forward_secrecy=true: %v", err)
			}
		})
	}
}
