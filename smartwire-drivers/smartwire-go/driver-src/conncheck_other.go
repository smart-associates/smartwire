//go:build !(linux || darwin || freebsd || netbsd || openbsd)

package smartwire

import "net"

// socketClosed has no non-blocking peek on this platform (#526). The
// connection counts as alive; a dropped session shows at the first
// statement as a closed-connection error.
func socketClosed(c net.Conn) error { return nil }
