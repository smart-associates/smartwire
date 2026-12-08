package smartwire

// Offline tests for #273: the error text of a refused login has three forms
// (bare, framed, length only). The reason must reach the caller for each form
// and for each password type, and the reader must not read past a frame.

import (
	"io"
	"net"
	"strings"
	"testing"
	"time"
)

func framedErr(text string) []byte {
	return append(append([]byte{0, 0, 0, 0}, be32(len(text))...), text...)
}

func TestHandshakeErrorForms273(t *testing.T) {
	elog.Initialize("OFF", "", "")
	const msg = `Database "NOPE" does not exist.`
	forms := map[string][]byte{
		"bare":        append([]byte(msg), 0),
		"framed":      framedErr(msg),
		"framed+NUL":  framedErr(msg + "\x00"),
		"length only": append(be32(len(msg)), msg...),
	}
	reqs := map[string][]byte{
		"plain":  {'R', 0, 0, 0, AUTH_REQ_PASSWORD},
		"md5":    {'R', 0, 0, 0, AUTH_REQ_MD5, 'a', 'b'},
		"sha256": {'R', 0, 0, 0, AUTH_REQ_SHA256, 'a', 'b'},
	}
	for rn, req := range reqs {
		for fn, form := range forms {
			req, form := req, form
			// The server sends the error and keeps the socket open: the
			// reader must stop at the end of the frame, not wait for a close.
			// (The bare form ends at its NUL.)
			cn, ok, err := authWithin(t, rn+"/"+fn, func(s net.Conn) {
				s.Write(req)
				readPassword(s)
				s.Write(append([]byte{'E'}, form...))
				io.Copy(io.Discard, s)
			})
			if ok || err == nil || !strings.Contains(err.Error(), msg) {
				t.Errorf("%s/%s: ok=%v err=%v, want the text %q", rn, fn, ok, err, msg)
			}
			if cn != nil {
				cn.c.Close()
				if !cn.bad {
					t.Errorf("%s/%s: connection not bad", rn, fn)
				}
			}
		}
	}
}

// The text of a frame ends at its length: bytes after it are never part of
// the reason.
func TestHandshakeErrorStopsAtTheFrame273(t *testing.T) {
	buf := append(framedErr("first"), "SECOND-MESSAGE\x00"...)
	got, done := parseHandshakeError(buf)
	if !done || got != "first" {
		t.Fatalf("got %q done=%v", got, done)
	}
}

// An 'E' where the server should send 'R', with a framed text.
func TestLoginRefusalBeforeRequest273(t *testing.T) {
	elog.Initialize("OFF", "", "")
	const msg = `Database "NOPE" does not exist.`
	cn, ok, err := authWithin(t, "pre", func(s net.Conn) {
		s.Write(append([]byte{'E'}, framedErr(msg)...))
		io.Copy(io.Discard, s)
	})
	if ok || err == nil || !strings.Contains(err.Error(), msg) {
		t.Fatalf("ok=%v err=%v", ok, err)
	}
	cn.c.Close()
}

// A first read of 1 to 3 bytes that start with 0x00 is the start of a framed
// message: the reader waits for the rest and does not return an empty reason.
func TestHandshakeErrorShortFirstRead273(t *testing.T) {
	elog.Initialize("OFF", "", "")
	const msg = `Database "NOPE" does not exist.`
	for _, first := range []int{1, 2, 3} {
		frame := framedErr(msg)
		cn, ok, err := authWithin(t, "short", func(s net.Conn) {
			s.Write([]byte{'R', 0, 0, 0, AUTH_REQ_PASSWORD})
			readPassword(s)
			s.Write(append([]byte{'E'}, frame[:first]...))
			time.Sleep(100 * time.Millisecond)
			s.Write(frame[first:])
			io.Copy(io.Discard, s)
		})
		if ok || err == nil || !strings.Contains(err.Error(), msg) {
			t.Errorf("first read %d bytes: ok=%v err=%v", first, ok, err)
		}
		cn.c.Close()
	}
}
