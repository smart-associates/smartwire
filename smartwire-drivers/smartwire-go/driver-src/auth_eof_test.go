package smartwire

// Offline regression tests for #49: an EOF or a read error during
// authentication must end the auth loop with an error. No appliance.

import (
	"net"
	"testing"
	"time"
)

// authWithin runs Conn_authenticate against a fake server and fails the test
// if it does not return within the timeout.
func authWithin(t *testing.T, name string, server func(net.Conn)) (*conn, bool, error) {
	t.Helper()
	cli, srv := net.Pipe()
	go func() {
		defer srv.Close()
		server(srv)
	}()
	cn := &conn{c: cli}
	type result struct {
		ok  bool
		err error
	}
	done := make(chan result, 1)
	go func() {
		ok, err := cn.Conn_authenticate(values{"password": "pw"})
		done <- result{ok, err}
	}()
	select {
	case r := <-done:
		return cn, r.ok, r.err
	case <-time.After(5 * time.Second):
		cli.Close()
		t.Fatalf("%s: Conn_authenticate did not return within 5 s (auth loop hangs)", name)
	}
	return nil, false, nil
}

// readPassword consumes the password message that the client sends.
func readPassword(c net.Conn) {
	buf := make([]byte, 256)
	c.SetReadDeadline(time.Now().Add(time.Second))
	c.Read(buf)
}

func TestAuthLoopEndsOnEOF(t *testing.T) {
	elog.Initialize("OFF", "", "")
	cases := []struct {
		name  string
		after []byte // bytes the server sends after the password, then it closes
	}{
		{"close after handshake", nil},
		{"close inside R", []byte{'R', 0, 0}},
		{"close after K header", []byte{'K', 0, 0, 0, 0}},
		{"close inside N", []byte{'N', 0, 0, 0, 0, 0, 0, 0, 50, 'a'}},
		{"unexpected type", []byte{'?', 0, 0, 0, 0, 0, 0, 0, 0}},
	}
	for _, tc := range cases {
		cn, ok, err := authWithin(t, tc.name, func(s net.Conn) {
			s.Write([]byte{'R', 0, 0, 0, AUTH_REQ_PASSWORD})
			readPassword(s)
			if tc.after != nil {
				s.Write(tc.after)
			}
		})
		if ok || err == nil {
			t.Errorf("%s: ok=%v err=%v, want an error", tc.name, ok, err)
		}
		if !cn.bad {
			t.Errorf("%s: cn.bad not set", tc.name)
		}
	}
}

func TestAuthEndsOnEOFBeforeRequest(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, pre := range [][]byte{nil, {'R', 0}, {'R', 0, 0, 0, AUTH_REQ_MD5, 0}} {
		cn, ok, err := authWithin(t, "pre", func(s net.Conn) { s.Write(pre) })
		if ok || err == nil || !cn.bad {
			t.Errorf("% x: ok=%v err=%v bad=%v", pre, ok, err, cn.bad)
		}
	}
}

// The success path still works: R(password) then Z.
func TestAuthSucceedsOnReadyForQuery(t *testing.T) {
	elog.Initialize("OFF", "", "")
	cn, ok, err := authWithin(t, "ok", func(s net.Conn) {
		s.Write([]byte{'R', 0, 0, 0, AUTH_REQ_PASSWORD})
		readPassword(s)
		s.Write([]byte{'R', 0, 0, 0, 0})
		s.Write([]byte{'K', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2})
		s.Write([]byte{'Z', 0, 0, 0, 0, 0, 0, 0, 0})
	})
	if !ok || err != nil || cn.bad {
		t.Fatalf("ok=%v err=%v bad=%v", ok, err, cn.bad)
	}
}
