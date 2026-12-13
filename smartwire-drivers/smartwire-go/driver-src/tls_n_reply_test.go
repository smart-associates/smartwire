package smartwire

// Offline regression test for #39 (pre-TLS N reply). No appliance, no network.

import (
	"bytes"
	"net"
	"testing"
	"time"
)

// feedConn is a net.Conn that returns fixed bytes on read and records writes.
type feedConn struct {
	net.Conn
	in      *bytes.Reader
	written bytes.Buffer
}

func newFeedConn(in []byte) *feedConn { return &feedConn{in: bytes.NewReader(in)} }

func (f *feedConn) Read(p []byte) (int, error)  { return f.in.Read(p) }
func (f *feedConn) Write(p []byte) (int, error) { return f.written.Write(p) }
func (f *feedConn) Close() error                { return nil }
func (f *feedConn) SetDeadline(time.Time) error { return nil }

// #39: a server answer 'N' to SSL_NEGOTIATE must be fatal when the caller
// asked for certificate verification, and must stay allowed otherwise.
func TestPreTlsNIsFatalWhenVerificationRequested(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, tc := range []struct {
		name  string
		opts  values
		fatal bool
	}{
		{"verify-ca", values{"sslmode": "verify-ca"}, true},
		{"verify-full", values{"sslmode": "verify-full"}, true},
		{"sslrootcert", values{"sslmode": "require", "sslrootcert": "/tmp/ca.pem"}, true},
		{"securityLevel 3", values{"securityLevel": "3"}, true},
		// #226: sslmode=require demands TLS, so a cleartext answer is fatal.
		{"sslmode require", values{"securityLevel": "2", "sslmode": "require"}, true},
		{"securityLevel 2 no sslmode", values{"securityLevel": "2"}, false},
		{"sslmode disable", values{"sslmode": "disable"}, false},
		{"default", values{}, false},
	} {
		cn := &conn{c: newFeedConn([]byte("N")), opts: tc.opts}
		ok, err := cn.Conn_secure_session()
		if tc.fatal && (err == nil || ok) {
			t.Errorf("%s: 'N' was accepted (ok=%v err=%v)", tc.name, ok, err)
		}
		if !tc.fatal && (err != nil || !ok) {
			t.Errorf("%s: 'N' was refused (ok=%v err=%v)", tc.name, ok, err)
		}
	}
}
