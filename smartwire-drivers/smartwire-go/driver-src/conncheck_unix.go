//go:build linux || darwin || freebsd || netbsd || openbsd

package smartwire

import (
	"errors"
	"io"
	"net"
	"syscall"
)

// socketClosed peeks at the socket with MSG_PEEK and MSG_DONTWAIT (#526).
// It returns io.EOF or the socket error when the peer closed the
// connection. An idle session must have no unread data: NPS ends a
// dropped session with a FATAL 'E' message ("This connection has been
// terminated by an administrator", seen live on NPS 11.2) and then closes
// the socket, so waiting data also means the session is gone. The peek
// consumes nothing. "No data yet" means the connection is alive. A socket
// that the check cannot reach counts as alive: the statement then finds
// any fault.
func socketClosed(c net.Conn) error {
	sc, ok := c.(sysConn)
	if !ok {
		return nil
	}
	raw, err := sc.SyscallConn()
	if err != nil {
		return nil
	}
	var result error
	err = raw.Read(func(fd uintptr) bool {
		var b [1]byte
		n, _, rerr := syscall.Recvfrom(int(fd), b[:], syscall.MSG_PEEK|syscall.MSG_DONTWAIT)
		switch {
		case rerr == nil && n == 0:
			result = io.EOF
		case rerr == nil:
			result = errIdleData
		case errors.Is(rerr, syscall.EAGAIN), errors.Is(rerr, syscall.EWOULDBLOCK), errors.Is(rerr, syscall.EINTR):
			result = nil
		default:
			result = rerr
		}
		return true // never wait for data
	})
	if err != nil {
		return err
	}
	return result
}

var errIdleData = errors.New("the server sent data to an idle session (a termination message)")
