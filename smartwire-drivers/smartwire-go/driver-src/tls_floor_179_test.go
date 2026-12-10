package smartwire

// Offline test for #179: the TLS 1.2 floor. A server that offers only TLS 1.0
// (an NPS 7.x rack with only ssl = true) is refused, and the error names the
// fix. No appliance.

import (
	"crypto/tls"
	"path/filepath"
	"strings"
	"testing"
)

// Go's own client floor is TLS 1.2 too, so the handshake test below cannot
// show that the driver sets the floor. This test fails when the explicit
// MinVersion is deleted from the driver's tls.Config.
func TestTLSConfigHasTheTLS12Floor179(t *testing.T) {
	// A path inside a fresh temp dir is sure not to exist; a fixed path such
	// as /nonexistent can exist on a shared host and then the test fails.
	missing := filepath.Join(t.TempDir(), "missing")
	for _, mode := range []string{"", "require", "verify-ca", "verify-full"} {
		cfg, _, err := sslConfig(values{"sslmode": mode, "host": "h", "sslcert": missing, "sslkey": missing})
		if err != nil {
			t.Fatalf("sslmode %q: %v", mode, err)
		}
		if cfg.MinVersion != tls.VersionTLS12 {
			t.Fatalf("sslmode %q: MinVersion %#x, want TLS 1.2", mode, cfg.MinVersion)
		}
	}
}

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
