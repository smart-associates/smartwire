package smartwire

import (
	"crypto/tls"
	"fmt"
	"log"
	"os"
	"strconv"
	"strings"
)

// SecurityWarnings receives the security warnings of the driver, such as a
// TLS session without forward secrecy. It writes to stderr by default, even
// when the driver logger (logLevel) is off. To silence it, call
// smartwire.SecurityWarnings.SetOutput(io.Discard); to route it, give it any
// io.Writer.
var SecurityWarnings = log.New(os.Stderr, "smartwire: ", log.LstdFlags)

// #134 phase 2: forward secrecy of the TLS session.
//
// TLS 1.3 is always forward secret. A TLS 1.2 session whose cipher suite uses
// the RSA key exchange (IANA names TLS_RSA_*) is not: whoever records the
// session and later gets the server's RSA key can decrypt it. NPS 7.2 offers
// such suites. By default the driver connects and writes one WARNING per
// connection to SecurityWarnings. With the DSN key require_forward_secrecy=true it refuses the
// session before any authentication message leaves the client. The key also
// demands TLS: it refuses a cleartext session.

// requireForwardSecrecy reads the DSN key require_forward_secrecy. An empty
// value means false; a value that is not a boolean is an error.
func requireForwardSecrecy(o values) (bool, error) {
	v := strings.TrimSpace(o["require_forward_secrecy"])
	if v == "" {
		return false, nil
	}
	b, err := strconv.ParseBool(v)
	if err != nil {
		return false, fmterrorf("invalid value %q for require_forward_secrecy: use true or false", v)
	}
	return b, nil
}

// errForwardSecrecyNeedsTLS is the refusal of a cleartext session when
// require_forward_secrecy=true (amendment after the review of PR #192:
// cleartext is worse than a TLS session without forward secrecy).
func errForwardSecrecyNeedsTLS() error {
	return fmterrorf("require_forward_secrecy needs a TLS session, but the server declined TLS " +
		"(or the security level allows cleartext); the connection was closed before authentication.")
}

// checkForwardSecrecyConfig runs before any network I/O. It rejects a bad
// value of require_forward_secrecy, and refuses the option together with
// securityLevel=1 (only unsecured), which never attempts TLS.
func checkForwardSecrecyConfig(o values) error {
	req, err := requireForwardSecrecy(o)
	if err != nil || !req {
		return err
	}
	if strings.TrimSpace(o["securityLevel"]) == "1" {
		return errForwardSecrecyNeedsTLS()
	}
	return nil
}

// tlsVersionHint names the fix for a TLS protocol-version failure (#179).
// The driver keeps a TLS 1.2 floor (ssl.go sets MinVersion; no option takes
// a user tls.Config). An NPS 7.x rack with only ssl = true offers only
// SSLv3/TLS 1.0.
func tlsVersionHint(err error) string {
	if err == nil {
		return ""
	}
	s := strings.ToLower(err.Error())
	if strings.Contains(s, "protocol version") || strings.Contains(s, "unsupported versions") {
		return ". The server offers no TLS 1.2 or newer, and the driver refuses older " +
			"versions: set enable_tls_v12 = true in postgresql.conf (NPS 7.x) and restart"
	}
	return ""
}

// forwardSecret reports whether a TLS session is forward secret.
func forwardSecret(st tls.ConnectionState) bool {
	if st.Version >= tls.VersionTLS13 {
		return true
	}
	return !strings.HasPrefix(tls.CipherSuiteName(st.CipherSuite), "TLS_RSA_")
}

// checkForwardSecrecy completes the TLS handshake on cn.c, then warns about
// or refuses a session without forward secrecy. It does nothing when cn.c is
// not a TLS connection.
func (cn *conn) checkForwardSecrecy() error {
	tc, ok := cn.c.(*tls.Conn)
	if !ok {
		return nil
	}
	if err := tc.Handshake(); err != nil {
		return fmterrorf("TLS handshake failed: %v%s", err, tlsVersionHint(err))
	}
	st := tc.ConnectionState()
	if forwardSecret(st) {
		return nil
	}
	proto, cipher := tls.VersionName(st.Version), tls.CipherSuiteName(st.CipherSuite)
	if req, _ := requireForwardSecrecy(cn.opts); req {
		return fmterrorf("TLS session without forward secrecy (%s %s) refused: "+
			"require_forward_secrecy=true; no authentication data was sent", proto, cipher)
	}
	// The driver logger is off by default and has no warning level, so this
	// security line goes to the standard library log (stderr by default),
	// and to the driver log at INFO when that is on.
	msg := fmt.Sprintf("WARNING: TLS session without forward secrecy (%s %s): "+
		"a recorded session can be decrypted later with the server's RSA key; "+
		"set require_forward_secrecy to refuse such sessions", proto, cipher)
	SecurityWarnings.Print(msg)
	elog.Infoln(chopPath(funName()), msg)
	return nil
}
