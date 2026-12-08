package smartwire

import (
	"fmt"
	"net"
	"strconv"
	"strings"
)

// TCP keepalive (#257). NPS sends no signal when a connection dies. A pool, a
// long gap between statements, or a firewall or NAT that drops idle flows
// leaves the driver with a dead socket until the next statement, and a
// blocking read can hang for a long time. Keepalive finds a dead peer at
// almost no cost. It is on by default: idle 60 s, interval 15 s, count 4, so
// a dead peer is found in about 2 minutes.
//
// Connection keys (the same names as the Python driver):
//
//	tcp_keepalive           true (default) or false
//	tcp_keepalive_idle      seconds of idle time before the first probe, 1..32767 (default 60)
//	tcp_keepalive_interval  seconds between probes, 1..32767 (default 15)
//	tcp_keepalive_count     lost probes before the connection is dropped, 1..127 (default 4)
//
// Platform limits: Linux sets all three. macOS sets all three
// (TCP_KEEPALIVE is the idle time). Windows sets all three on Windows 10 1709
// and later; an older Windows keeps its own timing. Another platform keeps
// SO_KEEPALIVE with the timing of the operating system. A timing that the
// platform cannot set is logged at warning level, never silent. A unix-domain
// socket has no keepalive.
const (
	defaultKeepaliveIdle     = 60
	defaultKeepaliveInterval = 15
	defaultKeepaliveCount    = 4
)

type keepaliveConfig struct {
	enabled               bool
	idle, interval, count int
}

func parseKeepaliveBool(v string) (bool, error) {
	switch strings.ToLower(strings.TrimSpace(v)) {
	case "true", "on", "yes", "1":
		return true, nil
	case "false", "off", "no", "0":
		return false, nil
	}
	return false, fmt.Errorf("tcp_keepalive must be true or false, got %q", v)
}

func keepaliveInt(o values, key string, def, max int) (int, error) {
	v, ok := o[key]
	if !ok {
		return def, nil
	}
	n, err := strconv.Atoi(strings.TrimSpace(v))
	if err != nil || n < 1 || n > max {
		return 0, fmt.Errorf("%s must be a whole number from 1 to %d, got %q", key, max, v)
	}
	return n, nil
}

// keepaliveFromOpts reads and checks the four keys. NewConnector calls it, so
// a wrong value fails before any network I/O.
func keepaliveFromOpts(o values) (c keepaliveConfig, err error) {
	c.enabled = true
	if v, ok := o["tcp_keepalive"]; ok {
		if c.enabled, err = parseKeepaliveBool(v); err != nil {
			return c, err
		}
	}
	if c.idle, err = keepaliveInt(o, "tcp_keepalive_idle", defaultKeepaliveIdle, 32767); err != nil {
		return c, err
	}
	if c.interval, err = keepaliveInt(o, "tcp_keepalive_interval", defaultKeepaliveInterval, 32767); err != nil {
		return c, err
	}
	c.count, err = keepaliveInt(o, "tcp_keepalive_count", defaultKeepaliveCount, 127)
	return c, err
}

// applyKeepalive sets keepalive on a new TCP socket. The Go dialer enables
// its own keepalive (15 s) when it is not told otherwise, so "off" must turn
// it off here too. A connection that is not TCP (a unix socket, or a custom
// dialer that returns another type) is left alone.
func applyKeepalive(c net.Conn, o values) error {
	cfg, err := keepaliveFromOpts(o)
	if err != nil {
		return err
	}
	tc, ok := c.(*net.TCPConn)
	if !ok {
		return nil
	}
	if !cfg.enabled {
		return tc.SetKeepAlive(false)
	}
	if err := tc.SetKeepAlive(true); err != nil {
		return err
	}
	raw, err := tc.SyscallConn()
	if err != nil {
		return err
	}
	var failed []string
	cerr := raw.Control(func(fd uintptr) {
		failed = setKeepaliveTiming(fd, cfg.idle, cfg.interval, cfg.count)
	})
	if cerr != nil {
		return cerr
	}
	if len(failed) > 0 {
		elog.Infof(chopPath(funName()), "TCP keepalive is on, but this platform did not set: %s; the operating system default applies", strings.Join(failed, ", "))
	}
	return nil
}

func setIntOpt(fd uintptr, level, opt, v int, name string, failed *[]string) {
	if err := setSockoptInt(fd, level, opt, v); err != nil {
		*failed = append(*failed, fmt.Sprintf("%s (%v)", name, err))
	}
}
