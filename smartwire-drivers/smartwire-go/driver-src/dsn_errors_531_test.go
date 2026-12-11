package smartwire

import (
	"net"
	"strings"
	"testing"
)

// #531: auth code 2 (Kerberos 5) gave "Unknown authentication response: 2".
// NPS sends it for a Kerberos user and for a user that does not exist.
func TestKerberosAuthRequestNamesKerberos531(t *testing.T) {
	elog.Initialize("OFF", "", "")
	// #979: Kerberos is opt in; the text names the key kerberos=true.
	for _, code := range []byte{AUTH_REQ_KRB5, AUTH_REQ_GSS} {
		_, ok, err := authWithin(t, "krb", func(s net.Conn) { s.Write([]byte{'R', 0, 0, 0, code}) })
		if ok || err == nil || !strings.Contains(err.Error(), "Kerberos") || !strings.Contains(err.Error(), "does not exist") ||
			!strings.Contains(err.Error(), "kerberos=true") {
			t.Errorf("code %d: ok=%v err=%v", code, ok, err)
		}
	}
	_, ok, err := authWithin(t, "krb4", func(s net.Conn) { s.Write([]byte{'R', 0, 0, 0, AUTH_REQ_KRB4}) })
	if ok || err == nil || !strings.Contains(err.Error(), "Kerberos 4") {
		t.Errorf("code 1: ok=%v err=%v", ok, err)
	}
}

// #531: connect_timeout, port and extra_float_digits are checked before
// the dial, and the error names the key.
func TestDSNValuesCheckedBeforeDial531(t *testing.T) {
	for _, tc := range []struct{ dsn, key string }{
		{"host=h connect_timeout=-1", "connect_timeout"},
		{"host=h connect_timeout=abc", "connect_timeout"},
		{"host=h port=abc", "port"},
		{"host=h port=99999", "port"},
		{"host=h port=0", "port"},
		{"host=h port=", "port"},
		{"host=h extra_float_digits=bogus", "extra_float_digits"},
		{"host=h extra_float_digits=9", "extra_float_digits"},
	} {
		_, err := NewConnector(tc.dsn)
		if err == nil || !strings.Contains(err.Error(), tc.key) {
			t.Errorf("%q: err = %v, want an error that names %s", tc.dsn, err, tc.key)
		}
	}
	for _, ok := range []string{"host=h port=5480 connect_timeout=0", "host=h connect_timeout=10 extra_float_digits=-3", "host=h port=1"} {
		if _, err := NewConnector(ok); err != nil {
			t.Errorf("%q: %v", ok, err)
		}
	}
}
