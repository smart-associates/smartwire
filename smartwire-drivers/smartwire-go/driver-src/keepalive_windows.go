package smartwire

import "syscall"

func setSockoptInt(fd uintptr, level, opt, v int) error {
	return syscall.SetsockoptInt(syscall.Handle(fd), level, opt, v)
}

// Windows 10 1709 and later: the numbers are from <ws2ipdef.h>.
const (
	winTCPKeepIdle  = 3
	winTCPKeepCnt   = 16
	winTCPKeepIntvl = 17
)

func setKeepaliveTiming(fd uintptr, idle, interval, count int) (failed []string) {
	setIntOpt(fd, syscall.IPPROTO_TCP, winTCPKeepIdle, idle, "tcp_keepalive_idle", &failed)
	setIntOpt(fd, syscall.IPPROTO_TCP, winTCPKeepIntvl, interval, "tcp_keepalive_interval", &failed)
	setIntOpt(fd, syscall.IPPROTO_TCP, winTCPKeepCnt, count, "tcp_keepalive_count", &failed)
	return
}
