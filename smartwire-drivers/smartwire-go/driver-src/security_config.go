package smartwire

import (
	"fmt"
	"os"
	"sort"
	"strconv"
	"strings"
)

// #226: the driver ignored a connection key that it did not know, and it
// read sslmode only after the server agreed to TLS. So a typing error
// (sslmod=, securitylevel=) or a wrong value (sslmode=bogus,
// securityLevel=9) connected in cleartext with no sign, and sslmode=require
// asked the server for "prefer unsecured" (level 0) and got cleartext. The
// checks below run when the DSN is parsed, before any network I/O.

// connKeys holds every connection key that the driver reads, the documented
// keys, and the libpq keys that the environment (PG* variables) or the
// upstream code can set. A key that is not here is refused.
var connKeys = map[string]bool{
	"host": true, "port": true, "dbname": true, "user": true, "password": true,
	"sslmode": true, "sslcert": true, "sslkey": true, "sslrootcert": true,
	"securityLevel": true, "require_forward_secrecy": true,
	"logLevel": true, "logPath": true, "additionalLogFile": true,
	// doc.go (also in IBM nzgo) documents additionalLogPath, but the code
	// reads additionalLogFile. Both names stay valid (see parseOpts).
	"additionalLogPath": true,
	"localdatadir":      true, "connect_timeout": true,
	// #257: TCP keepalive (see keepalive.go).
	"tcp_keepalive": true, "tcp_keepalive_idle": true,
	"tcp_keepalive_interval": true, "tcp_keepalive_count": true,
	"application_name": true, "fallback_application_name": true,
	"client_encoding": true, "datestyle": true, "extra_float_digits": true,
	"binary_parameters": true, "disable_prepared_binary_result": true,
	"options": true, "timezone": true, "geqo": true,
	// #656: allow an unload to replace an existing client file.
	"unloadoverwrite": true,
	// #656: write a taken unload name to NAME.YYYYMMDD-HHMMSS instead.
	"unloadtimestamp": true,
	// #946: the decode of CHAR and VARCHAR table columns (see charenc.go).
	"char_varchar_encoding": true,
	// #1063: the decode of JSON, JSONB and JSONPATH values (see jsonenc.go).
	"json_encoding": true,
	// #979: Kerberos login (see kerberos.go).
	"kerberos": true, "krb5ccache": true, "krb5keytab": true, "krb5principal": true,
}

// sslModes are the valid sslmode values. disable is not in IBM nzgo since
// Feb 2025, but our documents and tests use it, so it stays valid and means
// "no TLS request from sslmode".
var sslModes = []string{"disable", "require", "verify-ca", "verify-full"}

// isConnKey is true for a key that the driver knows. #979: a
// session.<name> key is a session setting; the catalog checks the name when
// the connection opens.
func isConnKey(k string) bool {
	return connKeys[k] || strings.HasPrefix(k, dsnSessionPrefix)
}

// checkConnKeys refuses a key that the driver does not know. The error names
// the key, the nearest known key, and the allowed keys.
func checkConnKeys(o values) error {
	// #656: a typing error must not read as "false" without a word.
	for _, k := range []string{"unloadoverwrite", "unloadtimestamp"} {
		if v, ok := o[k]; ok {
			if _, err := strconv.ParseBool(v); err != nil {
				return fmterrorf("%s must be true or false, got %q", k, v)
			}
		}
	}
	var unknown []string
	for k := range o {
		if !isConnKey(k) {
			unknown = append(unknown, k)
		}
	}
	if len(unknown) == 0 {
		return nil
	}
	sort.Strings(unknown)
	k := unknown[0]
	// #750: a key name can be a part of a URL or a password, for example
	// "smartwire://u:secret@h/db?sslmod" from a URL with a ?query. The error
	// shows the key only when it looks like a key name, never other text.
	if !safeToShow(k) {
		return fmterrorf("unknown connection key; the key is not shown because it can contain a password; " +
			"a URL must start with postgres:// or postgresql://")
	}
	hint := ""
	if s := nearestConnKey(k); s != "" {
		hint = " (did you mean \"" + s + "\"?)"
	}
	allowed := make([]string, 0, len(connKeys))
	for a := range connKeys {
		allowed = append(allowed, a)
	}
	sort.Strings(allowed)
	return fmterrorf("unknown connection key %q%s; key names are case sensitive; allowed keys: %s",
		k, hint, strings.Join(allowed, ", "))
}

// nearestConnKey returns the known key that differs from k only in case, or
// by at most 2 edits, or "".
func nearestConnKey(k string) string {
	best, bestD := "", 3
	for c := range connKeys {
		if strings.EqualFold(c, k) {
			return c
		}
		if d := editDistance(strings.ToLower(c), strings.ToLower(k)); d < bestD || (d == bestD && c < best) {
			best, bestD = c, d
		}
	}
	if bestD > 2 {
		return ""
	}
	return best
}

func editDistance(a, b string) int {
	prev := make([]int, len(b)+1)
	for j := range prev {
		prev[j] = j
	}
	for i := 1; i <= len(a); i++ {
		cur := make([]int, len(b)+1)
		cur[0] = i
		for j := 1; j <= len(b); j++ {
			cost := 1
			if a[i-1] == b[j-1] {
				cost = 0
			}
			cur[j] = min3(prev[j]+1, cur[j-1]+1, prev[j-1]+cost)
		}
		prev = cur
	}
	return prev[len(b)]
}

func min3(a, b, c int) int {
	if b < a {
		a = b
	}
	if c < a {
		a = c
	}
	return a
}

// tlsDemanded reports whether the caller asked for TLS: sslmode require,
// verify-ca or verify-full, or a root certificate. Such a connection must
// never continue in cleartext.
func tlsDemanded(o values) bool {
	return o["sslmode"] == "require" || tlsVerificationRequested(o)
}

// checkSecurityConfig refuses an invalid sslmode or securityLevel, and a
// combination that contradicts itself, before any network I/O.
func checkSecurityConfig(o values) error {
	// #750: an empty sslrootcert (for example a template with an unset
	// variable) must not read as "no sslrootcert". That gave TLS with no
	// certificate verification: a silent downgrade of what the caller asked for.
	if p, ok := o["sslrootcert"]; ok && strings.TrimSpace(p) == "" {
		return fmterrorf("sslrootcert is empty: give the path of the root certificate file, " +
			"or remove the sslrootcert key to encrypt without verification")
	}
	mode := o["sslmode"]
	if mode != "" {
		ok := false
		for _, m := range sslModes {
			ok = ok || mode == m
		}
		if !ok {
			// #527: a value with "=" or other odd text can be the password
			// that a parse fault put here; it is not shown.
			return fmterrorf("unsupported sslmode %s (from the DSN or PGSSLMODE); allowed values: %s",
				shownValue(mode), strings.Join(sslModes, ", "))
		}
	}
	// Review of PR #272 (B1): the value is trimmed once and written back,
	// so that every reader sees the same level. Before, " 3" passed here
	// and asked for level 3, but the 'N' guard parsed the raw value, got 0
	// and accepted cleartext.
	level := securityLevelOf(o)
	if _, ok := o["securityLevel"]; ok {
		o["securityLevel"] = level
	}
	switch level {
	case "", "0", "1", "2", "3":
	default:
		return fmterrorf("invalid securityLevel %s; allowed values: 0, 1, 2 or 3 "+
			"(0 prefer unsecured, 1 only unsecured, 2 prefer secured, 3 only secured)", shownValue(level))
	}
	if mode == "disable" {
		if level == "2" || level == "3" {
			return fmterrorf("sslmode=disable contradicts securityLevel=%s (a secured session); remove one of them", level)
		}
		if req, _ := requireForwardSecrecy(o); req {
			return fmterrorf("sslmode=disable contradicts require_forward_secrecy=true, which needs TLS; remove one of them")
		}
		if o["sslrootcert"] != "" {
			return fmterrorf("sslmode=disable contradicts sslrootcert, which asks for certificate verification; remove one of them")
		}
		return nil
	}
	if level == "1" && tlsDemanded(o) {
		what := "sslmode=" + mode
		if mode == "" {
			what = "sslrootcert"
		}
		return fmterrorf("%s requests TLS, but securityLevel=1 allows only an unsecured session; remove one of them", what)
	}
	return nil
}

// securityLevelOf is the securityLevel value without white space. Every
// reader of the key must use it.
func securityLevelOf(o values) string {
	return strings.TrimSpace(o["securityLevel"])
}

// checkRootCert refuses an sslrootcert that does not name a readable file
// (review N5). Before, ssl() removed such a key for sslmode "" or require,
// and the session used TLS with no verification: a request to verify must
// never become a session with no verification. The check runs before the
// dial for each connection (the file can appear after NewConnector).
func checkRootCert(o values) error {
	p := o["sslrootcert"]
	if p == "" || o["sslmode"] == "disable" {
		return nil
	}
	if _, err := os.Stat(p); err != nil {
		return fmterrorf("sslrootcert %q cannot be used (%v): the driver does not connect without "+
			"the certificate verification that sslrootcert asks for; fix the path, or remove "+
			"sslrootcert to encrypt without verification", p, err)
	}
	return nil
}

// requestedSecurityLevel is the level that the client sends in the TLS
// negotiation. A caller that demands TLS (sslmode or require_forward_secrecy)
// and leaves the level at 0 (prefer unsecured, the default) asks for 2
// (prefer secured): with 0 the server answers 'N' and the session is
// cleartext. A 'N' answer is then refused in Conn_secure_session.
func requestedSecurityLevel(o values) string {
	level := securityLevelOf(o)
	if level != "" && level != "0" {
		return level
	}
	req, _ := requireForwardSecrecy(o)
	if req || tlsDemanded(o) {
		return "2"
	}
	return level
}

// shownValue quotes a DSN value for an error text, or says that it is not
// shown when it can be a part of a password (#527).
func shownValue(v string) string {
	if safeToShow(v) {
		return fmt.Sprintf("%q", v)
	}
	return "(value not shown: it can contain a password)"
}

// checkConnValues refuses a number key with a value that cannot work, before
// the dial (#531). Before, a negative connect_timeout became an expired
// deadline ("i/o timeout" at once), a bad port gave a dial error that did
// not name the key, and a bad extra_float_digits went to the server as is.
func checkConnValues(o values) error {
	intIn := func(key string, lo, hi int64) error {
		v, ok := o[key]
		if !ok {
			return nil
		}
		n, err := strconv.ParseInt(strings.TrimSpace(v), 10, 64)
		if err != nil || n < lo || n > hi {
			return fmterrorf("invalid %s %s; allowed values: an integer from %d to %d", key, shownValue(v), lo, hi)
		}
		return nil
	}
	if err := intIn("port", 1, 65535); err != nil {
		return err
	}
	if err := intIn("connect_timeout", 0, 1<<31-1); err != nil {
		return err
	}
	return intIn("extra_float_digits", -15, 3)
}
