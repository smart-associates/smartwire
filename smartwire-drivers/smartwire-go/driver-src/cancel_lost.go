package smartwire

import (
	"errors"
	"net"
	"time"
)

// sendCancel sends one cancel request and logs a failure at error level.
func (cn *conn) sendCancel() bool {
	if err := cn.cancel(); err != nil {
		elog.Fatalf(chopPath(funName()), "the cancel request failed: %v", err)
		return false
	}
	return true
}

// cancelAddr is the address of the cancel socket. F2 addendum 4 of #188: for
// TCP it is the connected peer address of the main socket, not a new lookup
// of the host name: a lookup has no time limit, and round-robin DNS can
// reach another server. With a custom Dialer (a SOCKS or proxy dialer)
// RemoteAddr is the proxy, so the cancel goes through that dialer to the
// configured host:port (review of #210).
func (cn *conn) cancelAddr() (string, string) {
	nw, addr := network(cn.opts)
	if nw != "tcp" || cn.c == nil {
		return nw, addr
	}
	switch cn.dialer.(type) {
	case nil, defaultDialer:
	default:
		return nw, addr
	}
	if ra, ok := cn.c.RemoteAddr().(*net.TCPAddr); ok && ra != nil {
		return "tcp", ra.String()
	}
	return nw, addr
}

// cancelAndDrain is for Close while a statement runs on another goroutine
// (F2 addendum 4). It sends the cancel request, sends it once more at half
// the drain deadline, and waits until the other goroutine has read the
// answer to 'Z'. It reports false when the drain deadline expired.
func (cn *conn) cancelAndDrain() bool {
	start := time.Now()
	half, end := start.Add(cancelDrainTimeout/2), start.Add(cancelDrainTimeout)
	cn.sendCancel()
	retried := false
	tick := time.NewTicker(5 * time.Millisecond)
	defer tick.Stop()
	// #741: stop when the reader goroutine finds the socket dead; the
	// answer can never come then.
	for cn.stmtRunning.Load() && !cn.sockDead.Load() {
		now := time.Now()
		if now.After(end) {
			return false
		}
		if !retried && now.After(half) {
			retried = true
			cn.sendCancel()
		}
		<-tick.C
	}
	return true
}

// markDeadOnReadError records a read error that ends the socket (#741): EOF,
// a reset, a closed socket or another non-timeout network error. A read
// timeout leaves the socket usable, so it does not count.
func (cn *conn) markDeadOnReadError(err error) {
	var ne net.Error
	if errors.As(err, &ne) && ne.Timeout() {
		return
	}
	cn.sockDead.Store(true)
}
