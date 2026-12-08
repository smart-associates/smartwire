package smartwire

import "syscall"

func setSockoptInt(fd uintptr, level, opt, v int) error {
	return syscall.SetsockoptInt(int(fd), level, opt, v)
}

// macOS names: TCP_KEEPALIVE is the idle time. The numbers are from
// <netinet/tcp.h>; the syscall package does not export all of them.
const (
	darwinTCPKeepAlive = 0x10
	darwinTCPKeepIntvl = 0x101
	darwinTCPKeepCnt   = 0x102
)

func setKeepaliveTiming(fd uintptr, idle, interval, count int) (failed []string) {
	setIntOpt(fd, syscall.IPPROTO_TCP, darwinTCPKeepAlive, idle, "tcp_keepalive_idle", &failed)
	setIntOpt(fd, syscall.IPPROTO_TCP, darwinTCPKeepIntvl, interval, "tcp_keepalive_interval", &failed)
	setIntOpt(fd, syscall.IPPROTO_TCP, darwinTCPKeepCnt, count, "tcp_keepalive_count", &failed)
	return
}
