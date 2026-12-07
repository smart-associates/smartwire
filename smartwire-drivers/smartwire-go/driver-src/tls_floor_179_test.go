package smartwire

// Offline test for #179: the TLS 1.2 floor. A server that offers only TLS 1.0
// (an NPS 7.x rack with only ssl = true) is refused, and the error names the
// fix. No appliance.

import (
	"crypto/tls"
	"strings"
	"testing"
)

func TestTLSFloorRefusesTLS10WithTheFix179(t *testing.T) {
	elog.Initialize("OFF", "", "")
	cert := rsaTestCert(t)
	for _, max := range []uint16{tls.VersionTLS10, tls.VersionTLS11} {
		c, got := fakeTLSNPS(t, &tls.Config{Certificates: []tls.Certificate{cert},
			MinVersion: tls.VersionTLS10, MaxVersion: max})
		cn := &conn{c: c, opts: values{"securityLevel": "3", "sslmode": "require"}}
		ok, err := cn.Conn_secure_session()
		if ok || err == nil {
			t.Fatalf("%s server: the driver connected below the TLS 1.2 floor", tls.VersionName(max))
		}
		if !strings.Contains(err.Error(), "set enable_tls_v12 = true in postgresql.conf (NPS 7.x) and restart") {
			t.Fatalf("%s server: the error does not name the fix: %v", tls.VersionName(max), err)
		}
		if n := <-got; n > 0 {
			t.Fatalf("%s server: %d application bytes reached the server", tls.VersionName(max), n)
		}
	}
}
