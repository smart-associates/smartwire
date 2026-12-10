package smartwire

// Offline tests for #226: sslmode=require gave a cleartext session, and a
// wrong sslmode, securityLevel or key name was accepted. No appliance.

import (
	"context"
	"crypto/tls"
	"fmt"
	"io"
	"net"
	"path/filepath"
	"strings"
	"testing"
	"time"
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
	// #889: the log path is inside a fresh temporary directory, never a fixed path.
	logDir := t.TempDir()
	for _, dsn := range []string{
		"sslmode=disable",
		"sslmode=require securityLevel=3",
		"sslmode=verify-ca securityLevel=2",
		"sslmode=verify-full",
		"sslmode='' securityLevel=0",
		"securityLevel=1",
		"sslcert=/x/c.pem sslkey=/x/k.pem sslrootcert=/x/ca.pem",
		"logPath=" + logDir + " additionalLogFile=stdout additionalLogPath=stdout",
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

// Review of PR #272, B1: a securityLevel with spaces passed the check (which
// trimmed it) and asked for level 3, but the 'N' guard read the raw value:
// Atoi(" 3") failed, gave 0, and a cleartext answer was accepted.
func TestSecurityLevelWithSpacesIsNormalised226(t *testing.T) {
	elog.Initialize("OFF", "", "")
	c, err := NewConnector(base226 + "securityLevel=' 3'")
	if err != nil {
		t.Fatal(err)
	}
	if got := c.opts["securityLevel"]; got != "3" {
		t.Fatalf("securityLevel after the check = %q, want \"3\"", got)
	}
	// The guard itself also trims: a conn made without the check.
	for _, lv := range []string{" 3", "3 ", "\t3"} {
		cn := &conn{c: newFeedConn([]byte("N")), opts: values{"securityLevel": lv}}
		if ok, err := cn.Conn_secure_session(); ok || err == nil {
			t.Fatalf("securityLevel %q and a 'N' answer: ok=%v err=%v; want a refusal", lv, ok, err)
		}
	}
}

// Review S2: a Connector made without NewConnector is checked in open(),
// before the dial.
func TestConnectorOpenChecksOptsBeforeDial226(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, bad := range []values{
		{"sslmode": "bogus"},
		{"securityLevel": "9"},
		{"sslmode": "require", "securityLevel": "1"},
		{"sslmod": "require"},
	} {
		dials := 0
		o := values{"host": "h", "port": "5480", "user": "u", "dbname": "d", "password": "p"}
		for k, v := range bad {
			o[k] = v
		}
		c := &Connector{opts: o, dialer: countDialer{d: pipeDialer{serve: func(c net.Conn) { c.Close() }}, n: &dials}}
		if _, err := c.open(context.Background()); err == nil || dials != 0 {
			t.Fatalf("%v: err=%v dials=%d; want an error and no dial", bad, err, dials)
		}
	}
}

// Review N4: an unquoted password with a space. The word after the space is
// part of the password, so the error must not show it.
func TestUnquotedPasswordIsNotEchoed226(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, dsn := range []string{
		"host=h user=u password=abc s3cr=t9 dbname=d",
		"host=h user=u password=abc s3crt9 dbname=d",
		"host=h user=u password=abc s3crt9",
		// Security review: the text ends right after '='. The end-of-text
		// branch stored the fragment as a key before the check ran, and the
		// unknown-key error showed it.
		"host=h user=u password=abc s3cr=",
		"host=h user=u password=abc s3cr=   ",
		"password=abc s3cr= host=h",
	} {
		_, err := NewConnector(dsn)
		if err == nil {
			t.Fatalf("%s: no error", dsn)
		}
		if strings.Contains(err.Error(), "s3cr") {
			t.Fatalf("the error shows a part of the password: %v", err)
		}
		if !strings.Contains(err.Error(), "must be quoted") {
			t.Fatalf("%s: error %q does not tell to quote the password", dsn, err)
		}
	}
	// A quoted password with a space and '=' works.
	c, err := NewConnector("host=h user=u password='abc s3cr=t9' dbname=d logLevel=OFF")
	if err != nil || c.opts["password"] != "abc s3cr=t9" {
		t.Fatalf("quoted password: err=%v", err)
	}
}

// Review N5: sslrootcert that names a missing file with sslmode empty or
// require gave TLS with no verification. A request to verify must fail.
func TestMissingRootCertFails226(t *testing.T) {
	elog.Initialize("OFF", "", "")
	missing := filepath.Join(t.TempDir(), "missing.pem")
	for _, mode := range []string{"", "require", "verify-ca", "verify-full"} {
		o := values{"sslmode": mode, "sslrootcert": missing}
		if _, err := ssl(o); err == nil || !strings.Contains(err.Error(), "sslrootcert") {
			t.Fatalf("ssl() sslmode %q with a missing sslrootcert: err=%v", mode, err)
		}
		if o["sslrootcert"] != missing {
			t.Fatalf("ssl() sslmode %q removed sslrootcert", mode)
		}
		dials := 0
		c := &Connector{dialer: countDialer{d: pipeDialer{serve: func(c net.Conn) { c.Close() }}, n: &dials},
			opts: values{"host": "h", "port": "5480", "user": "u", "dbname": "d", "password": "p",
				"sslmode": mode, "sslrootcert": missing}}
		if _, err := c.open(context.Background()); err == nil || !strings.Contains(err.Error(), "sslrootcert") || dials != 0 {
			t.Fatalf("open sslmode %q with a missing sslrootcert: err=%v dials=%d", mode, err, dials)
		}
	}
}

// Review N7: every refusal of a 'N' answer closes the socket, and so does
// open() when the startup fails. No statement runs yet (#188 allows it).
func TestRefusalsCloseTheSocket226(t *testing.T) {
	elog.Initialize("OFF", "", "")
	wait := func(what string, got <-chan levelResult) {
		t.Helper()
		select {
		case r := <-got:
			if !r.eof || r.bytes != 0 {
				t.Fatalf("%s: %+v; want EOF with no byte", what, r)
			}
		case <-time.After(3 * time.Second):
			t.Fatalf("%s: the client did not close the socket", what)
		}
	}
	for _, opts := range []values{
		{"securityLevel": "3"},
		{"sslmode": "verify-full"},
		{"sslmode": "verify-ca", "securityLevel": "2"},
		{"sslmode": "require"},
	} {
		c, got := levelNPS(nil, false)
		cn := &conn{c: c, opts: opts}
		if ok, err := cn.Conn_secure_session(); ok || err == nil {
			t.Fatalf("%v: ok=%v err=%v", opts, ok, err)
		}
		wait(fmt.Sprint(opts), got)
	}
	// A server that answers the protocol request with junk: startup fails,
	// and open() closes the socket.
	closed := make(chan bool, 1)
	d := pipeDialer{serve: func(srv net.Conn) {
		buf := make([]byte, 64)
		srv.Read(buf)
		srv.Write([]byte{'Q'})
		_, err := io.Copy(io.Discard, srv)
		closed <- err == nil
	}}
	c := &Connector{dialer: d, opts: values{"host": "h", "port": "5480", "user": "u", "dbname": "d", "password": "p"}}
	if _, err := c.open(context.Background()); err == nil {
		t.Fatal("open with a junk server: no error")
	}
	select {
	case ok := <-closed:
		if !ok {
			t.Fatal("the server did not see EOF")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("open() left the socket open after the startup failed")
	}
}

// #284: a misspelled key directly after an unquoted password names both
// causes, and gives no hint derived from the word (security review).
func TestMisspelledKeyAfterPasswordNamesBothCauses284(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, dsn := range []string{
		"host=h user=u password=p sslmod=require dbname=d",
		"host=h user=u password=p sslmod=require",
	} {
		_, err := NewConnector(dsn)
		if err == nil {
			t.Fatalf("%s: no error", dsn)
		}
		msg := err.Error()
		// No hint: a hint from a word that can be a password part leaks it.
		if strings.Contains(msg, "sslmod") || strings.Contains(msg, "did you mean") {
			t.Fatalf("%s: the error shows or hints at the word: %v", dsn, err)
		}
		if !strings.Contains(msg, "misspelled") || !strings.Contains(msg, "quote") {
			t.Fatalf("%s: the error does not name both causes: %v", dsn, err)
		}
	}
	// The URL form: ParseURL sorts the keys, so sslmod follows password.
	if _, err := NewConnector("postgres://u:p@h/d?sslmod=require"); err == nil ||
		!strings.Contains(err.Error(), "misspelled") {
		t.Fatalf("URL form: err=%v", err)
	}
}
