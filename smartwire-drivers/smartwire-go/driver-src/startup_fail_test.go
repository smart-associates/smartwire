package smartwire

// Offline regression tests for #52: startup must return an error (never nil)
// when a handshake step fails, must not loop for ever on 'M' replies, and must
// not panic on a malformed reply. No appliance.

import (
	"bufio"
	"io"
	"net"
	"testing"
	"time"
)

func startupWithin(t *testing.T, name string, server func(net.Conn)) (*conn, error) {
	t.Helper()
	cli, srv := net.Pipe()
	go func() {
		defer srv.Close()
		server(srv)
	}()
	cn := &conn{c: cli, buf: bufio.NewReader(cli)}
	done := make(chan error, 1)
	go func() {
		defer func() {
			if r := recover(); r != nil {
				done <- &panicErr{r}
			}
		}()
		done <- cn.startup(values{"dbname": "DB", "user": "u", "password": "pw"})
	}()
	select {
	case err := <-done:
		if pe, ok := err.(*panicErr); ok {
			t.Fatalf("%s: startup panicked: %v", name, pe.v)
		}
		return cn, err
	case <-time.After(5 * time.Second):
		cli.Close()
		t.Fatalf("%s: startup did not return within 5 s", name)
	}
	return nil, nil
}

type panicErr struct{ v interface{} }

func (p *panicErr) Error() string { return "panic" }

// drain reads whatever the client sends until the pipe closes.
func drain(c net.Conn) {
	go io.Copy(io.Discard, c)
}

func TestStartupFailuresReturnErrors(t *testing.T) {
	elog.Initialize("OFF", "", "")
	cases := []struct {
		name   string
		server func(net.Conn)
	}{
		// 'N' accepts the version, then the server closes: a later step fails.
		{"close after version", func(c net.Conn) { drain(c); c.Write([]byte{'N'}) }},
		// The server refuses every version for ever.
		{"endless M", func(c net.Conn) {
			drain(c)
			for i := 0; i < 50; i++ {
				if _, err := c.Write([]byte{'M', '9'}); err != nil {
					return
				}
			}
		}},
		// Close before any reply.
		{"close at once", func(c net.Conn) { drain(c) }},
		// Garbage instead of a protocol byte.
		{"garbage reply", func(c net.Conn) { drain(c); c.Write([]byte{'N', 0xff, 0xff, 0xff, 0xff}) }},
	}
	for _, tc := range cases {
		cn, err := startupWithin(t, tc.name, tc.server)
		if err == nil {
			t.Fatalf("%s: startup returned nil, want an error", tc.name)
		}
		if !cn.bad {
			t.Fatalf("%s: connection not marked bad (err %v)", tc.name, err)
		}
	}
}
