package smartwire

import (
	"net"
	"testing"
	"time"
)

// The driver's own ROLLBACK is never cancelled by the watcher.
func TestRollingBackBlocksCancelFU(t *testing.T) {
	cn := &conn{}
	cn.stmtRunning.Store(true)
	cn.rollingBack.Store(true)
	if run, wake := cn.cancelNowOrWait(); run || wake != nil {
		t.Fatalf("cancelNowOrWait = %v, %v; want false, nil", run, wake)
	}
	if _, ok := cn.claimCancel(); ok {
		t.Fatal("claimCancel claimed a cancel for a running ROLLBACK")
	}
	cn.rollingBack.Store(false)
	if run, _ := cn.cancelNowOrWait(); !run {
		t.Fatal("without the guard a running statement must be cancellable")
	}
}

// A server that never answers ROLLBACK: Rollback returns within the bound,
// marks the connection bad, and returns an error.
func TestRollbackWithoutAnswerEndsFU(t *testing.T) {
	elog.Initialize("OFF", "", "")
	saved := cancelDrainTimeout
	cancelDrainTimeout = 300 * time.Millisecond
	defer func() { cancelDrainTimeout = saved }()
	cli, srv := net.Pipe()
	defer srv.Close()
	go func() {
		buf := make([]byte, 4096)
		for {
			if _, err := srv.Read(buf); err != nil {
				return
			}
		}
	}()
	cn := &conn{c: cli}
	cn.txnStatus = txnStatusIdleInTransaction
	done := make(chan error, 1)
	go func() { done <- cn.Rollback() }()
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("Rollback gave no error")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("Rollback did not return: no deadline")
	}
	if !cn.bad {
		t.Fatal("the connection must be bad")
	}
}
