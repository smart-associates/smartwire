package smartwire

// Offline regression tests for #41 (server message length). No appliance, no network.

import (
	"bufio"
	"bytes"
	"testing"
)

// #41: a server length below 4 or above the maximum is an error, not a panic.
func TestRecvMessageRejectsBadLength(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, length := range []uint32{0, 1, 3, 0xFFFFFFFF, uint32(maxMessageBody) + 5} {
		hdr := []byte{'R', byte(length >> 24), byte(length >> 16), byte(length >> 8), byte(length), 0, 0}
		cn := &conn{}
		cn.buf = bufio.NewReader(bytes.NewReader(hdr))
		var r readBuf
		func() {
			defer func() {
				if v := recover(); v != nil {
					t.Fatalf("length %d: panic %v", length, v)
				}
			}()
			if _, err := cn.recvMessage(&r); err == nil {
				t.Errorf("length %d: no error", length)
			}
		}()
		if !cn.bad {
			t.Errorf("length %d: cn.bad not set", length)
		}
	}
}

func TestRecvMessageReadsSmallAndLargeBodies(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, size := range []int{0, 10, 5000} {
		body := bytes.Repeat([]byte{'x'}, size)
		n := size + 4
		msg := append([]byte{'D', byte(n >> 24), byte(n >> 16), byte(n >> 8), byte(n), 0, 0}, body...)
		cn := &conn{}
		cn.buf = bufio.NewReader(bytes.NewReader(msg))
		var r readBuf
		typ, err := cn.recvMessage(&r)
		if err != nil || typ != 'D' || !bytes.Equal(r, body) {
			t.Errorf("size %d: typ=%c err=%v len=%d", size, typ, err, len(r))
		}
	}
	// A claimed body that the stream does not deliver is an error.
	msg := []byte{'D', 0, 0, 0x27, 0x10, 0, 0, 'a', 'b'}
	cn := &conn{}
	cn.buf = bufio.NewReader(bytes.NewReader(msg))
	var r readBuf
	if _, err := cn.recvMessage(&r); err == nil {
		t.Error("a truncated large body gave no error")
	}
}

func TestRecvNBytesRejectsNegativeAndHugeSizes(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, n := range []int{-1, -2147483648, maxMessageBody + 1} {
		cn := &conn{c: newFeedConn(nil)}
		func() {
			defer func() {
				if v := recover(); v != nil {
					t.Fatalf("size %d: panic %v", n, v)
				}
			}()
			if _, err := cn.recv_n_bytes(n); err == nil {
				t.Errorf("size %d: no error", n)
			}
		}()
		if !cn.bad {
			t.Errorf("size %d: cn.bad not set", n)
		}
	}
}
