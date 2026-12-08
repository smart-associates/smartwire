//go:build !linux && !darwin && !windows

package smartwire

func setSockoptInt(fd uintptr, level, opt, v int) error { return nil }

// This platform sets no keepalive timing: SO_KEEPALIVE is on, and the
// operating system decides the timing.
func setKeepaliveTiming(fd uintptr, idle, interval, count int) []string {
	return []string{"tcp_keepalive_idle", "tcp_keepalive_interval", "tcp_keepalive_count"}
}
