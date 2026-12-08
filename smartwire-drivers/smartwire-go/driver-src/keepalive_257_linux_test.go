package smartwire

import (
	"net"
	"syscall"
	"testing"
)

// readKeepalive reads the options back from the kernel.
func readKeepalive(t *testing.T, c *net.TCPConn) (bool, map[string]int) {
	t.Helper()
	raw, err := c.SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	var on bool
	got := map[string]int{}
	raw.Control(func(fd uintptr) {
		get := func(opt int) int {
			v, err := syscall.GetsockoptInt(int(fd), syscall.IPPROTO_TCP, opt)
			if err != nil {
				t.Errorf("getsockopt %d: %v", opt, err)
			}
			return v
		}
		v, _ := syscall.GetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_KEEPALIVE)
		on = v != 0
		got["idle"], got["interval"], got["count"] = get(syscall.TCP_KEEPIDLE), get(syscall.TCP_KEEPINTVL), get(syscall.TCP_KEEPCNT)
	})
	return on, got
}
