package smartwire

// Offline tests for #134 phase 2: the forward-secrecy WARNING and the opt-in
// refusal. A crypto/tls server behind net.Pipe answers the NPS TLS
// negotiation; no appliance.

import (
	"crypto/rand"
	"crypto/rsa"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"io"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

var (
	fsCertOnce sync.Once
	fsCert     tls.Certificate
)

// rsaTestCert is a self-signed RSA certificate; the RSA key exchange needs
// an RSA key.
func rsaTestCert(t *testing.T) tls.Certificate {
	fsCertOnce.Do(func() {
		key, err := rsa.GenerateKey(rand.Reader, 2048)
		if err != nil {
			t.Fatal(err)
		}
		tpl := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "fake-nps"},
			NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour)}
		der, err := x509.CreateCertificate(rand.Reader, tpl, tpl, &key.PublicKey, key)
		if err != nil {
			t.Fatal(err)
		}
		fsCert = tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}
	})
	return fsCert
}

// fakeTLSNPS answers SSL_NEGOTIATE with 'S', reads SSL_CONNECT, runs the TLS
// handshake with cfg, and then counts the application bytes that the client
// sends until it closes the connection.
func fakeTLSNPS(t *testing.T, cfg *tls.Config) (net.Conn, <-chan int) {
	cli, srv := net.Pipe()
	got := make(chan int, 1)
	go func() {
		defer srv.Close()
		msg := make([]byte, 10) // int32 length, int16 opcode, int32 level
		if _, err := io.ReadFull(srv, msg); err != nil {
			got <- -1
			return
		}
		srv.Write([]byte{'S'})
		if _, err := io.ReadFull(srv, msg); err != nil {
			got <- -1
			return
		}
		ts := tls.Server(srv, cfg)
		if err := ts.Handshake(); err != nil {
			got <- -2
			return
		}
		n, _ := io.Copy(io.Discard, ts)
		got <- int(n)
	}()
	return cli, got
}

func fsLog(t *testing.T) (dir string, read func() string) {
	dir = t.TempDir() + string(os.PathSeparator)
	if err := elog.Initialize("INFO", dir, ""); err != nil {
		t.Fatal(err)
	}
	return dir, func() string {
		files, _ := filepath.Glob(filepath.Join(dir, "smartwire_go_*.log"))
		var b strings.Builder
		for _, f := range files {
			data, _ := os.ReadFile(f)
			b.Write(data)
		}
		return b.String()
	}
}

func TestForwardSecrecy134(t *testing.T) {
	defer elog.Initialize("OFF", "", "")
	saved := SecurityWarnings.Writer()
	SecurityWarnings.SetOutput(io.Discard)
	defer SecurityWarnings.SetOutput(saved)
	cert := rsaTestCert(t)
	rsaKx := &tls.Config{Certificates: []tls.Certificate{cert}, MaxVersion: tls.VersionTLS12,
		CipherSuites: []uint16{tls.TLS_RSA_WITH_AES_256_GCM_SHA384}}
	ecdhe := &tls.Config{Certificates: []tls.Certificate{cert}, MaxVersion: tls.VersionTLS12,
		CipherSuites: []uint16{tls.TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384}}
	tls13 := &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS13}
	const warn = "WARNING: TLS session without forward secrecy (TLS 1.2 TLS_RSA_WITH_AES_256_GCM_SHA384)"

	for _, tc := range []struct {
		name     string
		server   *tls.Config
		require  string
		refuse   bool
		warnings int
	}{
		{"RSA key exchange, default: warn once", rsaKx, "", false, 1},
		{"RSA key exchange, require=false: warn once", rsaKx, "false", false, 1},
		{"RSA key exchange, require=true: refuse", rsaKx, "true", true, 0},
		{"ECDHE at TLS 1.2: no warning", ecdhe, "true", false, 0},
		{"TLS 1.3: no warning", tls13, "true", false, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			_, readLog := fsLog(t)
			c, got := fakeTLSNPS(t, tc.server)
			opts := values{"securityLevel": "3", "sslmode": "require"}
			if tc.require != "" {
				opts["require_forward_secrecy"] = tc.require
			}
			cn := &conn{c: c, opts: opts}
			ok, err := cn.Conn_secure_session()
			if tc.refuse {
				if ok || err == nil || !strings.Contains(err.Error(), "TLS 1.2 TLS_RSA_WITH_AES_256_GCM_SHA384") {
					t.Fatalf("want a refusal that names the protocol and cipher, got ok=%v err=%v", ok, err)
				}
				// No authentication byte left the client.
				if n := <-got; n != 0 {
					t.Fatalf("the client sent %d bytes after the refused handshake", n)
				}
			} else {
				if !ok || err != nil {
					t.Fatalf("secure session: ok=%v err=%v", ok, err)
				}
				// The session works: the next message reaches the server.
				cn.c.Write([]byte("auth"))
				cn.c.Close()
				if n := <-got; n != 4 {
					t.Fatalf("server read %d application bytes, want 4", n)
				}
			}
			if n := strings.Count(readLog(), "without forward secrecy"); n != tc.warnings {
				t.Fatalf("%d warnings in the log, want %d:\n%s", n, tc.warnings, readLog())
			}
			if tc.warnings == 1 && !strings.Contains(readLog(), warn) {
				t.Fatalf("the warning does not name the protocol and cipher:\n%s", readLog())
			}
		})
	}
}

func TestRequireForwardSecrecyValue134(t *testing.T) {
	elog.Initialize("OFF", "", "")
	// A bad value is an error before any byte is sent.
	fc := newFeedConn(nil)
	cn := &conn{c: fc, opts: values{"require_forward_secrecy": "yes please"}}
	if ok, err := cn.Conn_secure_session(); ok || err == nil || !strings.Contains(err.Error(), "require_forward_secrecy") {
		t.Fatalf("bad value: ok=%v err=%v", ok, err)
	}
	if fc.written.Len() != 0 {
		t.Fatalf("%d bytes sent before the option was checked", fc.written.Len())
	}
}

// Amendment (review of PR #192): the option demands TLS. A server that
// declines TLS ('N') must not lead to a cleartext login; without the option
// the behaviour is unchanged.
func TestRequireForwardSecrecyRefusesCleartext134(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, level := range []string{"", "0", "2"} {
		fc := newFeedConn([]byte("N"))
		cn := &conn{c: fc, opts: values{"require_forward_secrecy": "true", "securityLevel": level}}
		ok, err := cn.Conn_secure_session()
		if ok || err == nil || !strings.Contains(err.Error(), "require_forward_secrecy needs a TLS session") {
			t.Fatalf("level %q, server declines TLS: ok=%v err=%v", level, ok, err)
		}
		// Only the 10-byte SSL_NEGOTIATE message left the client: no login byte.
		if fc.written.Len() != 10 {
			t.Fatalf("level %q: the client sent %d bytes, want only the 10-byte negotiation", level, fc.written.Len())
		}
		cn = &conn{c: newFeedConn([]byte("N")), opts: values{"securityLevel": level}}
		if ok, err := cn.Conn_secure_session(); !ok || err != nil {
			t.Fatalf("level %q without the option: ok=%v err=%v", level, ok, err)
		}
	}
}

// Amendment: securityLevel=1 never attempts TLS, so the option refuses the
// connection before any network I/O.
func TestRequireForwardSecrecyOnlyUnsecuredNoDial134(t *testing.T) {
	elog.Initialize("OFF", "", "")
	var dials int
	d := pipeDialer{serve: func(c net.Conn) { c.Close() }}
	counting := countDialer{d: d, n: &dials}
	_, err := DialOpen(counting, "host=h port=5480 dbname=d user=u password=p securityLevel=1 require_forward_secrecy=true")
	if err == nil || !strings.Contains(err.Error(), "require_forward_secrecy needs a TLS session") {
		t.Fatalf("securityLevel=1 with the option: %v", err)
	}
	if dials != 0 {
		t.Fatalf("%d dials; want none", dials)
	}
}

type countDialer struct {
	d pipeDialer
	n *int
}

func (c countDialer) Dial(nw, a string) (net.Conn, error) { *c.n++; return c.d.Dial(nw, a) }
func (c countDialer) DialTimeout(nw, a string, t time.Duration) (net.Conn, error) {
	*c.n++
	return c.d.DialTimeout(nw, a, t)
}

// Review finding: the WARNING goes through the standard library log package
// (SecurityWarnings, stderr by default) even when the driver logger is off,
// which is its default.
func TestForwardSecrecyWarningOnStandardLog134(t *testing.T) {
	elog.Initialize("OFF", "", "")
	var buf strings.Builder
	saved := SecurityWarnings.Writer()
	SecurityWarnings.SetOutput(&buf)
	defer SecurityWarnings.SetOutput(saved)
	cert := rsaTestCert(t)
	for _, tc := range []struct {
		name  string
		suite uint16
		want  int
	}{
		{"RSA key exchange", tls.TLS_RSA_WITH_AES_256_GCM_SHA384, 1},
		{"ECDHE", tls.TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384, 0},
	} {
		buf.Reset()
		c, got := fakeTLSNPS(t, &tls.Config{Certificates: []tls.Certificate{cert}, MaxVersion: tls.VersionTLS12,
			CipherSuites: []uint16{tc.suite}})
		cn := &conn{c: c, opts: values{"securityLevel": "3", "sslmode": "require"}}
		if ok, err := cn.Conn_secure_session(); !ok || err != nil {
			t.Fatalf("%s: ok=%v err=%v", tc.name, ok, err)
		}
		cn.c.Close()
		<-got
		out := buf.String()
		if n := strings.Count(out, "WARNING: TLS session without forward secrecy (TLS 1.2 TLS_RSA_WITH_AES_256_GCM_SHA384)"); n != tc.want {
			t.Fatalf("%s: %d WARNING lines on the standard log, want %d: %q", tc.name, n, tc.want, out)
		}
		if strings.Contains(out, "FATAL") {
			t.Fatalf("%s: the warning carries a FATAL label: %q", tc.name, out)
		}
	}
}

// levelNPS answers SSL_NEGOTIATE as NPS does: 'S' when the client asks for
// a secured session (level 2 or 3) and offerTLS is true, else 'N'. It
// reports the requested level and what followed: "tls" with the count of
// application bytes, or "eof" when the client closed without a login byte.
type levelResult struct {
	level int
	tls   bool
	bytes int
	eof   bool
}

func levelNPS(cfg *tls.Config, offerTLS bool) (net.Conn, <-chan levelResult) {
	cli, srv := net.Pipe()
	out := make(chan levelResult, 1)
	go func() {
		defer srv.Close()
		var r levelResult
		msg := make([]byte, 10)
		if _, err := io.ReadFull(srv, msg); err != nil {
			out <- r
			return
		}
		r.level = int(int32(binary.BigEndian.Uint32(msg[6:10])))
		if !offerTLS || r.level < 2 {
			srv.Write([]byte{'N'})
			n, err := io.Copy(io.Discard, srv)
			r.bytes, r.eof = int(n), err == nil
			out <- r
			return
		}
		srv.Write([]byte{'S'})
		if _, err := io.ReadFull(srv, msg); err != nil {
			out <- r
			return
		}
		ts := tls.Server(srv, cfg)
		if err := ts.Handshake(); err != nil {
			out <- r
			return
		}
		r.tls = true
		n, err := io.Copy(io.Discard, ts)
		r.bytes, r.eof = int(n), err == nil
		out <- r
	}()
	return cli, out
}

// AMENDMENT 2: with require_forward_secrecy=true, "prefer unsecured" (0, the
// Go default) asks for TLS like "prefer secured" (2). Every refusal closes
// the socket: the fake server sees EOF and no login byte.
func TestRequireForwardSecrecyAsksForTLS134(t *testing.T) {
	elog.Initialize("OFF", "", "")
	saved := SecurityWarnings.Writer()
	SecurityWarnings.SetOutput(io.Discard)
	defer SecurityWarnings.SetOutput(saved)
	cert := rsaTestCert(t)
	ecdhe := &tls.Config{Certificates: []tls.Certificate{cert}, MaxVersion: tls.VersionTLS12,
		CipherSuites: []uint16{tls.TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384}}
	rsaKx := &tls.Config{Certificates: []tls.Certificate{cert}, MaxVersion: tls.VersionTLS12,
		CipherSuites: []uint16{tls.TLS_RSA_WITH_AES_256_GCM_SHA384}}
	for _, level := range []string{"", "0", "2"} {
		// A server that offers TLS with ECDHE: the option connects over TLS.
		c, got := levelNPS(ecdhe, true)
		cn := &conn{c: c, opts: values{"securityLevel": level, "require_forward_secrecy": "true"}}
		if ok, err := cn.Conn_secure_session(); !ok || err != nil {
			t.Fatalf("level %q, ECDHE server: ok=%v err=%v", level, ok, err)
		}
		cn.c.Write([]byte("auth"))
		cn.c.Close()
		if r := <-got; !r.tls || r.level < 2 || r.bytes != 4 {
			t.Fatalf("level %q, ECDHE server: %+v; want TLS at a secured level", level, r)
		}
		// An RSA key-exchange server: refused after the handshake, socket closed.
		c, got = levelNPS(rsaKx, true)
		cn = &conn{c: c, opts: values{"securityLevel": level, "require_forward_secrecy": "true"}}
		if ok, err := cn.Conn_secure_session(); ok || err == nil || !strings.Contains(err.Error(), "without forward secrecy") {
			t.Fatalf("level %q, RSA server: ok=%v err=%v", level, ok, err)
		}
		if r := <-got; !r.tls || r.bytes != 0 || !r.eof {
			t.Fatalf("level %q, RSA server: %+v; want a TLS handshake, then EOF with no byte", level, r)
		}
		// A server that declines TLS: refused, socket closed, no login byte.
		c, got = levelNPS(nil, false)
		cn = &conn{c: c, opts: values{"securityLevel": level, "require_forward_secrecy": "true"}}
		if ok, err := cn.Conn_secure_session(); ok || err == nil || !strings.Contains(err.Error(), "require_forward_secrecy needs a TLS session") {
			t.Fatalf("level %q, server declines TLS: ok=%v err=%v", level, ok, err)
		}
		if r := <-got; r.tls || r.bytes != 0 || !r.eof {
			t.Fatalf("level %q, server declines TLS: %+v; want EOF with no byte", level, r)
		}
	}
	// Without the option, level 0 still asks for an unsecured session.
	c, got := levelNPS(ecdhe, true)
	cn := &conn{c: c, opts: values{"securityLevel": "0"}}
	if ok, err := cn.Conn_secure_session(); !ok || err != nil {
		t.Fatalf("level 0 without the option: ok=%v err=%v", ok, err)
	}
	cn.c.Close()
	if r := <-got; r.tls || r.level != 0 {
		t.Fatalf("level 0 without the option: %+v; want an unsecured request", r)
	}
}
