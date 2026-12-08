package smartwire

// Offline tests for #226: sslmode=require gave a cleartext session, and a
// wrong sslmode, securityLevel or key name was accepted. No appliance.

import (
	"crypto/tls"
	"io"
	"net"
	"strings"
	"testing"
)

// dialCount226 opens dsn with a dialer that counts the dials and closes every
// socket at once.
func dialCount226(dsn string) (int, error) {
	elog.Initialize("OFF", "", "")
	var dials int
	d := countDialer{d: pipeDialer{serve: func(c net.Conn) { c.Close() }}, n: &dials}
	_, err := DialOpen(d, dsn)
	return dials, err
}

const base226 = "host=h port=5480 dbname=d user=u password=p logLevel=OFF "

// A wrong security value or key name fails before any network I/O, and the
// error names the key and the allowed values.
func TestInvalidSecuritySettingsFailBeforeDial226(t *testing.T) {
	for _, tc := range []struct {
		dsn  string
		want []string
	}{
		{"sslmode=bogus", []string{`sslmode`, `"bogus"`, "disable", "require", "verify-ca", "verify-full"}},
		{"sslmode=Require", []string{`sslmode`, `"Require"`, "verify-full"}},
		{"sslmod=verify-full", []string{`"sslmod"`, `did you mean "sslmode"`}},
		{"securitylevel=3", []string{`"securitylevel"`, `did you mean "securityLevel"`}},
		{"securityLevel=9", []string{"securityLevel", `"9"`, "0, 1, 2 or 3"}},
		{"securityLevel=high", []string{"securityLevel", `"high"`, "0, 1, 2 or 3"}},
		{"sslmode=require securityLevel=1", []string{"sslmode=require", "securityLevel=1"}},
		{"sslmode=verify-full securityLevel=1", []string{"sslmode=verify-full", "securityLevel=1"}},
		{"sslmode=disable securityLevel=3", []string{"sslmode=disable", "securityLevel=3"}},
		{"sslmode=disable securityLevel=2", []string{"sslmode=disable", "securityLevel=2"}},
		{"sslmode=disable require_forward_secrecy=true", []string{"sslmode=disable", "require_forward_secrecy"}},
		{"sslmode=disable sslrootcert=/x/ca.pem", []string{"sslmode=disable", "sslrootcert"}},
		{"sslrootcert=/x/ca.pem securityLevel=1", []string{"securityLevel=1"}},
	} {
		dials, err := dialCount226(base226 + tc.dsn)
		if err == nil {
			t.Errorf("%s: no error", tc.dsn)
			continue
		}
		for _, w := range tc.want {
			if !strings.Contains(err.Error(), w) {
				t.Errorf("%s: error %q does not contain %q", tc.dsn, err, w)
			}
		}
		if dials != 0 {
			t.Errorf("%s: %d dials before the error; want none", tc.dsn, dials)
		}
	}
}

// Every documented key and every key that the driver reads stays valid.
func TestDocumentedKeysStayValid226(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, dsn := range []string{
		"sslmode=disable",
		"sslmode=require securityLevel=3",
		"sslmode=verify-ca securityLevel=2",
		"sslmode=verify-full",
		"sslmode='' securityLevel=0",
		"securityLevel=1",
		"sslcert=/x/c.pem sslkey=/x/k.pem sslrootcert=/x/ca.pem",
		"logPath=/nonexistent additionalLogFile=stdout additionalLogPath=stdout",
		"require_forward_secrecy=false localdatadir=/tmp connect_timeout=5",
		"application_name=a fallback_application_name=b client_encoding=UTF8 datestyle='ISO, MDY'",
		"extra_float_digits=2 binary_parameters=no disable_prepared_binary_result=no",
		"options=x timezone=UTC geqo=on",
	} {
		if _, err := NewConnector(base226 + dsn); err != nil {
			t.Errorf("%s: %v", dsn, err)
		}
	}
	// A URL DSN goes through the same check.
	if _, err := NewConnector("postgres://u:p@h:5480/d?sslmode=require&logLevel=OFF"); err != nil {
		t.Errorf("URL DSN: %v", err)
	}
	if _, err := NewConnector("postgres://u:p@h:5480/d?sslmod=require&logLevel=OFF"); err == nil {
		t.Error("URL DSN with sslmod: no error")
	}
}

// sslmode=require, verify-ca and verify-full ask the server for a secured
// session (level 2) when securityLevel is absent or 0. Before the fix, the
// client asked for level 0 and the server answered 'N': a cleartext session.
func TestSslmodeRequireAsksForTLS226(t *testing.T) {
	elog.Initialize("OFF", "", "")
	saved := SecurityWarnings.Writer()
	SecurityWarnings.SetOutput(io.Discard)
	defer SecurityWarnings.SetOutput(saved)
	ecdhe := &tls.Config{Certificates: []tls.Certificate{rsaTestCert(t)}, MaxVersion: tls.VersionTLS12,
		CipherSuites: []uint16{tls.TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384}}

	for _, level := range []string{"", "0"} {
		c, got := levelNPS(ecdhe, true)
		cn := &conn{c: c, opts: values{"sslmode": "require", "securityLevel": level}}
		if ok, err := cn.Conn_secure_session(); !ok || err != nil {
			t.Fatalf("sslmode=require level %q: ok=%v err=%v", level, ok, err)
		}
		cn.c.Write([]byte("auth"))
		cn.c.Close()
		if r := <-got; !r.tls || r.level != 2 || r.bytes != 4 {
			t.Fatalf("sslmode=require level %q: %+v; want TLS at level 2", level, r)
		}
		for _, mode := range []string{"require", "verify-ca", "verify-full"} {
			// A server that declines TLS: refused, no login byte.
			c, got = levelNPS(nil, false)
			cn = &conn{c: c, opts: values{"sslmode": mode, "securityLevel": level}}
			ok, err := cn.Conn_secure_session()
			if ok || err == nil || !strings.Contains(err.Error(), "refusing to continue in cleartext") {
				t.Fatalf("sslmode=%s level %q, server declines TLS: ok=%v err=%v", mode, level, ok, err)
			}
			if mode == "require" && !strings.Contains(err.Error(), "sslmode=require") {
				t.Fatalf("sslmode=require: the error %q does not name the setting", err)
			}
			cn.c.Close()
			if r := <-got; r.tls || r.level != 2 || r.bytes != 0 {
				t.Fatalf("sslmode=%s level %q, server declines TLS: %+v; want a level 2 request and no byte", mode, level, r)
			}
		}
	}
	// No sslmode, and sslmode=disable: the level of the caller is sent as
	// before (0 by default), and a cleartext answer is accepted.
	for _, opts := range []values{{}, {"sslmode": "disable"}, {"sslmode": "", "securityLevel": "0"}} {
		c, got := levelNPS(nil, false)
		cn := &conn{c: c, opts: opts}
		if ok, err := cn.Conn_secure_session(); !ok || err != nil {
			t.Fatalf("%v: ok=%v err=%v", opts, ok, err)
		}
		cn.c.Close()
		if r := <-got; r.tls || r.level != 0 {
			t.Fatalf("%v: %+v; want an unsecured request at level 0", opts, r)
		}
	}
}
