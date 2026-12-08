//go:build linux

package smartwire

// Offline tests for #257: TCP keepalive is on by default (idle 60 s,
// interval 15 s, count 4), the keys set it, and "off" turns it off.

import (
	"context"
	"net"
	"strings"
	"testing"
)

func keepaliveListener(t *testing.T) (host, port string) {
	t.Helper()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Skipf("no loopback: %v", err)
	}
	t.Cleanup(func() { l.Close() })
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			defer c.Close()
		}
	}()
	h, p, _ := net.SplitHostPort(l.Addr().String())
	return h, p
}

// dialKeepalive dials through the driver's own dial function and returns the
// socket options that the kernel reports.
func dialKeepalive(t *testing.T, extra values) (on bool, timing map[string]int) {
	t.Helper()
	elog.Initialize("OFF", "", "")
	h, p := keepaliveListener(t)
	o := values{"host": h, "port": p}
	for k, v := range extra {
		o[k] = v
	}
	c, err := dial(context.Background(), defaultDialer{}, o)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	return readKeepalive(t, c.(*net.TCPConn))
}

func TestKeepaliveDefaults257(t *testing.T) {
	on, got := dialKeepalive(t, nil)
	if !on {
		t.Fatal("SO_KEEPALIVE is off by default")
	}
	want := map[string]int{"idle": 60, "interval": 15, "count": 4}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("%s = %d, want %d", k, got[k], v)
		}
	}
}

func TestKeepaliveOptionsAreRead257(t *testing.T) {
	_, got := dialKeepalive(t, values{"tcp_keepalive_idle": "30", "tcp_keepalive_interval": "5", "tcp_keepalive_count": "7"})
	want := map[string]int{"idle": 30, "interval": 5, "count": 7}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("%s = %d, want %d", k, got[k], v)
		}
	}
}

func TestKeepaliveCanBeTurnedOff257(t *testing.T) {
	// The Go dialer turns keepalive on by itself; "off" must undo that.
	for _, v := range []string{"false", "off", "0"} {
		if on, _ := dialKeepalive(t, values{"tcp_keepalive": v}); on {
			t.Errorf("tcp_keepalive=%s: SO_KEEPALIVE is still on", v)
		}
	}
}

func TestKeepaliveKeysAreKnownAndChecked257(t *testing.T) {
	// #226: the keys are in the known-key list and are not sent to the server.
	for _, k := range []string{"tcp_keepalive", "tcp_keepalive_idle", "tcp_keepalive_interval", "tcp_keepalive_count"} {
		if !connKeys[k] || !isDriverSetting(k) {
			t.Errorf("%s: known=%v driverSetting=%v", k, connKeys[k], isDriverSetting(k))
		}
	}
	for dsn, want := range map[string]string{
		"host=h tcp_keepalive_idle=0":     "tcp_keepalive_idle",
		"host=h tcp_keepalive_count=200":  "tcp_keepalive_count",
		"host=h tcp_keepalive_interval=x": "tcp_keepalive_interval",
		"host=h tcp_keepalive=maybe":      "tcp_keepalive",
	} {
		_, err := NewConnector(dsn)
		if err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%q: error %v", dsn, err)
		}
	}
	if _, err := NewConnector("host=h tcp_keepalive=false tcp_keepalive_idle=30"); err != nil {
		t.Errorf("valid keys refused: %v", err)
	}
}
