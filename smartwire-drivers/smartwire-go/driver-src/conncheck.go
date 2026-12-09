package smartwire

import (
	"context"
	"crypto/tls"
	"database/sql/driver"
	"net"
	"syscall"
)

// ResetSession implements driver.SessionResetter. database/sql calls it
// before it reuses a pooled connection (#526). NPS ends an idle session
// with no message (DROP SESSION, an idle limit, an appliance restart), so
// the first statement on such a connection read EOF and failed. The check
// looks at the socket without a read: when the server closed it, the
// method returns driver.ErrBadConn, and database/sql takes a new connection
// before any byte of the statement goes out. No statement is retried after
// it was sent.
func (cn *conn) ResetSession(ctx context.Context) error {
	if cn.bad {
		return driver.ErrBadConn
	}
	if err := socketClosed(rawConn(cn.c)); err != nil {
		cn.bad = true
		elog.Infoln("pooled connection closed by the server; database/sql opens a new one:", err)
		return driver.ErrBadConn
	}
	return nil
}

// rawConn is the TCP socket under a TLS connection.
func rawConn(c net.Conn) net.Conn {
	if t, ok := c.(*tls.Conn); ok {
		return t.NetConn()
	}
	return c
}

// sysConn is the part of net.Conn that the platform checks need.
type sysConn = syscall.Conn
