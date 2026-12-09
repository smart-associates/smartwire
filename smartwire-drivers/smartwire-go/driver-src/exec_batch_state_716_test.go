package smartwire

import (
	"errors"
	"strings"
	"testing"
)

// #716 review: "committed" is said only for a plain server statement error in
// a session that was in autocommit. Every other failure returns the error as
// it is, and no state is claimed.
func TestExecBatchFailureClaimsNoUnsureState716(t *testing.T) {
	boom := "ERROR:  value 'toolong' too large for column"
	for _, tc := range []struct {
		name  string
		query string
		parts [][]byte
	}{
		{"commit answered with rollback", "COMMIT; insert into t values (1); insert into t values (2)",
			[][]byte{wireTag("ROLLBACK"), wireTag("INSERT 0 1"), wireTag("INSERT 0 1"), wireReady()}},
		{"commit ignored notice", "COMMIT; BEGIN; INSERT INTO t VALUES (1); COMMIT",
			[][]byte{wireTag("COMMIT"), wireTag("BEGIN"), wireTag("INSERT 0 1"), wireNotice("transaction is aborted, COMMIT ignored; now accepting queries"), wireTag("COMMIT"), wireReady()}},
		{"rollback answers commit, then a server error", "COMMIT; insert into t values (1); insert into t values ('toolong')",
			[][]byte{wireTag("ROLLBACK"), wireTag("INSERT 0 1"), wireError(boom), wireReady()}},
		{"commit then error, state unknown", "insert into t values (1); commit; insert into t values ('toolong')",
			[][]byte{wireTag("INSERT 0 1"), wireTag("COMMIT"), wireError(boom), wireReady()}},
	} {
		cn, _ := scriptedConn(tc.parts...)
		cn.txnStatus = txnStatusIdleInTransaction
		err := guarded(t, tc.name, cn, func() error { _, err := cn.Exec(tc.query, nil); return err })
		var be *BatchError
		if err == nil || errors.As(err, &be) || strings.Contains(err.Error(), "committed") && !strings.Contains(err.Error(), "not committed") {
			t.Errorf("%s: want the plain error with no state claim, got %T %v", tc.name, err, err)
		}
	}
	// An error that is not the plain server error gets no note, and a dead
	// connection gets none either.
	cn, _ := scriptedConn(wireReady())
	if got := cn.batchFailure(errors.New("guard"), 2, 2, false); errors.As(got, new(*BatchError)) {
		t.Errorf("a guard error got a note: %v", got)
	}
	srv := errors.New("server")
	cn.respSrvErr = srv
	cn.bad = true
	if got := cn.batchFailure(srv, 2, 2, false); errors.As(got, new(*BatchError)) {
		t.Errorf("a dead connection got a note: %v", got)
	}
}
