package smartwire

// Live test for #179 on every appliance in SMARTWIRE_TEST_HOSTS (see
// tx_live_152_test.go). It creates no object. With the driver's own cipher
// list, a TLS connection at securityLevel=3 must work and run SELECT 1, at
// TLS 1.2 or newer. Go has no TLS_RSA_WITH_AES_256_CBC_SHA256, the suite that
// NPS 7.2 picks for OpenSSL clients, so this shows which suite it gets.

import (
	"crypto/tls"
	"database/sql/driver"
	"strings"
	"testing"
)

func TestLive179TLSConnects(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			dsn := strings.Replace(live152DSN(host), "sslmode=disable", "sslmode=require securityLevel=3", 1)
			dc, err := DialOpen(defaultDialer{}, dsn)
			if err != nil {
				t.Fatalf("TLS connect at securityLevel=3: %v", err)
			}
			cn := dc.(*conn)
			defer cn.Close()
			tc, ok := cn.c.(*tls.Conn)
			if !ok {
				t.Fatal("the session is not TLS")
			}
			st := tc.ConnectionState()
			if st.Version < tls.VersionTLS12 {
				t.Fatalf("negotiated %s, below the TLS 1.2 floor", tls.VersionName(st.Version))
			}
			r, err := cn.Query("SELECT 1", nil)
			if err != nil {
				t.Fatal(err)
			}
			dest := make([]driver.Value, 1)
			if err := r.Next(dest); err != nil {
				t.Fatal(err)
			}
			r.Close()
			t.Logf("%s %s, SELECT 1 = %v", tls.VersionName(st.Version), tls.CipherSuiteName(st.CipherSuite), dest[0])
		})
	}
}
