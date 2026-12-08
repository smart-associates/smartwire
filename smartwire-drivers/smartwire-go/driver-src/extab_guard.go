package smartwire

import (
	"sync"
	"time"
)

// loadGuard watches the wait for the server's answer to a failed load (#292).
//
// The server may wait for more frame bytes, and a cancel alone does not end
// that wait: it sent 'E' but no 'Z' (live probes of #292). So the guard sends
// a cancel at half of the drain deadline and another at the full deadline,
// and only then closes the socket. A close without a cancel first restarts
// NPS 7.2 (#188). The guard belongs to one response: nextRespMsg stops it at
// 'Z', at an error and at a panic.
type loadGuard struct {
	mu      sync.Mutex
	stopped bool
	fired   bool
	stop    chan struct{}
	done    chan struct{}
}

func (cn *conn) startLoadGuard() {
	if cn.loadGuard != nil {
		return // one guard for each response
	}
	g := &loadGuard{stop: make(chan struct{}), done: make(chan struct{})}
	cn.loadGuard = g
	drain := cancelDrainTimeout
	go func() {
		defer close(g.done)
		half := time.NewTimer(drain / 2)
		full := time.NewTimer(drain)
		defer half.Stop()
		defer full.Stop()
		select {
		case <-g.stop:
			return
		case <-half.C:
		}
		cn.sendCancel()
		select {
		case <-g.stop:
			return
		case <-full.C:
		}
		cn.sendCancel()
		g.mu.Lock()
		if g.stopped {
			g.mu.Unlock()
			return // 'Z' came while the cancel went out
		}
		g.fired = true
		g.mu.Unlock()
		elog.Infof(chopPath(funName()), "external table load: no answer from the server after two cancels in %v; the connection is closed", drain)
		_ = cn.c.Close()
	}()
}

// stopLoadGuard ends the guard and reports whether it closed the socket. It
// waits for a cancel send that already started.
func (cn *conn) stopLoadGuard() bool {
	g := cn.loadGuard
	if g == nil {
		return false
	}
	cn.loadGuard = nil
	g.mu.Lock()
	g.stopped = true
	g.mu.Unlock()
	close(g.stop)
	<-g.done
	return g.fired
}
