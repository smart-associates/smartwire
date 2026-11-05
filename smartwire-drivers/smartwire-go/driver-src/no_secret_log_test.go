package smartwire

// Offline regression tests for #45 (no password in the log). No appliance, no network.

import (
	"bytes"
	"strings"
	"testing"
)

// #45: no log level writes the password to the log.
func TestSendDoesNotLogPasswordMessages(t *testing.T) {
	elog.Initialize("OFF", "", "")
	var logbuf bytes.Buffer
	Debug.SetOutput(&logbuf)
	defer Init()

	const pw = "S3cretPlainPW"
	fc := newFeedConn(nil)
	cn := &conn{c: fc}
	w := cn.writeBuf('p')
	w.string(pw)
	if err := cn.sendSecret(w); err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(fc.written.Bytes(), []byte(pw)) {
		t.Fatal("the password was not sent on the wire")
	}
	// The log must hold neither the text nor the decimal bytes ("83 51 99").
	if strings.Contains(logbuf.String(), pw) || strings.Contains(logbuf.String(), "83 51 99") {
		t.Fatalf("the log holds the password: %q", logbuf.String())
	}
	// The whole auth path at DEBUG, with the server asking for a cleartext
	// password: the log must not hold the password.
	logbuf.Reset()
	fc2 := newFeedConn(append([]byte{'R', 0, 0, 0, AUTH_REQ_PASSWORD, 'Z'}, make([]byte, 8)...))
	cn2 := &conn{c: fc2}
	if _, err := cn2.Conn_authenticate(values{"user": "u", "password": pw}); err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(fc2.written.Bytes(), []byte(pw)) {
		t.Fatal("the auth path did not send the password")
	}
	if strings.Contains(logbuf.String(), pw) || strings.Contains(logbuf.String(), "83 51 99") {
		t.Fatalf("the auth path log holds the password: %q", logbuf.String())
	}
	// Control: other messages still log at DEBUG.
	w = cn.writeBuf('Q')
	w.string("select 1")
	if err := cn.send(w); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(logbuf.String(), "Sock write buffer") {
		t.Fatal("the control message was not logged")
	}
}

// The MD5 and SHA256 auth paths log no salt and no digest.
func TestAuthDigestPathsLogNoSaltOrDigest(t *testing.T) {
	elog.Initialize("OFF", "", "")
	var logbuf bytes.Buffer
	Debug.SetOutput(&logbuf)
	defer Init()
	for _, code := range []int{AUTH_REQ_MD5, AUTH_REQ_SHA256} {
		logbuf.Reset()
		// 'R', auth code, salt "QZ", then 'Z' (ready) and 8 bytes of padding.
		in := append([]byte{'R', 0, 0, 0, byte(code), 'Q', 'Z', 'Z'}, make([]byte, 8)...)
		fc := newFeedConn(in)
		cn := &conn{c: fc}
		if _, err := cn.Conn_authenticate(values{"user": "u", "password": "S3cretPlainPW"}); err != nil {
			t.Fatalf("code %d: %v", code, err)
		}
		if fc.written.Len() == 0 {
			t.Fatalf("code %d: no password message sent", code)
		}
		out := logbuf.String()
		if !strings.Contains(out, "redacted") {
			t.Errorf("code %d: the log has no redaction marker: %q", code, out)
		}
		if strings.Contains(out, "Salt") || strings.Contains(out, "sum") || strings.Contains(out, "Encoded") {
			t.Errorf("code %d: the log shows salt or digest data: %q", code, out)
		}
	}
}
