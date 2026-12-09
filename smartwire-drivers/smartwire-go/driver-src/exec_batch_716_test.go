package smartwire

import (
	"errors"
	"strings"
	"testing"
)

// #716: a multi-statement Exec that fails at statement k must say that
// statements 1 to k-1 ran, how many rows they changed, and whether they are
// committed. Before, the caller got the server text only and could not know
// that two inserts were already committed in autocommit mode.
func TestExecBatchFailureReportsSetsThatRan716(t *testing.T) {
	boom := "ERROR:  value 'toolong' too large for column"
	script := func() [][]byte {
		return [][]byte{wireTag("INSERT 0 1"), wireTag("INSERT 0 1"), wireError(boom), wireReady()}
	}
	for _, tc := range []struct {
		name string
		txn  transactionStatus
		want []string
	}{
		{"autocommit", txnStatusIdle,
			[]string{"statement 3 failed", "statements 1 to 2 ran (2 rows changed)", "committed"}},
		{"transaction", txnStatusIdleInTransaction,
			[]string{"statement 3 failed", "2 rows changed", "not committed", "aborted"}},
	} {
		cn, _ := scriptedConn(script()...)
		cn.txnStatus = tc.txn
		err := guarded(t, tc.name, cn, func() error { _, err := cn.Exec("x", nil); return err })
		var be *BatchError
		if !errors.As(err, &be) || be.SetsRun != 2 || be.RowsRun != 2 {
			t.Fatalf("%s: want *BatchError with 2 sets and 2 rows, got %T %v", tc.name, err, err)
		}
		for _, w := range tc.want {
			if !strings.Contains(err.Error(), w) {
				t.Errorf("%s: error %q lacks %q", tc.name, err, w)
			}
		}
		if !strings.Contains(err.Error(), "too large for column") {
			t.Errorf("%s: server text lost: %q", tc.name, err)
		}
	}
	if cn, _ := scriptedConn(script()...); true {
		cn.txnStatus = txnStatusIdle
		err := guarded(t, "autocommit", cn, func() error { _, err := cn.Exec("x", nil); return err })
		if strings.Contains(err.Error(), "not committed") {
			t.Errorf("autocommit error must not say not committed: %q", err)
		}
	}
	// A failure of the first statement: nothing ran, the error stays as it is.
	cn, _ := scriptedConn(wireError(boom), wireReady())
	err := guarded(t, "first", cn, func() error { _, err := cn.Exec("x", nil); return err })
	var be *BatchError
	if err == nil || errors.As(err, &be) {
		t.Errorf("first statement failure: got %T %v, want the plain server error", err, err)
	}
}
