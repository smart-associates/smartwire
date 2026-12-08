package smartwire

import "syscall"

func setSockoptInt(fd uintptr, level, opt, v int) error {
	return syscall.SetsockoptInt(int(fd), level, opt, v)
}

// setKeepaliveTiming sets the idle time, the probe interval and the probe
// count on Linux. It returns the names that it could not set.
func setKeepaliveTiming(fd uintptr, idle, interval, count int) (failed []string) {
	setIntOpt(fd, syscall.IPPROTO_TCP, syscall.TCP_KEEPIDLE, idle, "tcp_keepalive_idle", &failed)
	setIntOpt(fd, syscall.IPPROTO_TCP, syscall.TCP_KEEPINTVL, interval, "tcp_keepalive_interval", &failed)
	setIntOpt(fd, syscall.IPPROTO_TCP, syscall.TCP_KEEPCNT, count, "tcp_keepalive_count", &failed)
	return
}
