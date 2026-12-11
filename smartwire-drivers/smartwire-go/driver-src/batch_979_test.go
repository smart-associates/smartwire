package smartwire

// Offline tests for the batch API of #979 (ExecBatch). The scripts replay the
// server answers; feedConn records what the driver sends. No appliance, no
// network.

import (
	"context"
	"errors"
	"math"
	"strings"
	"testing"
)

func batchSets(n int) [][]any {
	out := make([][]any, n)
	for i := range out {
		out[i] = []any{i + 1, "v"}
	}
	return out
}

func runBatch(t *testing.T, cn *conn, q string, sets [][]any) (BatchResult, error) {
	t.Helper()
	var res BatchResult
	err := guarded(t, "batch", cn, func() error {
		var err error
		res, err = cn.execBatch(context.Background(), q, sets)
		return err
	})
	return res, err
}

const batchQ = "INSERT INTO I979_T VALUES (?, ?)"

func TestExecBatchOneTransactionOneRoundTrip979(t *testing.T) {
	cn, fc := scriptedConn(
		wireTagReady("BEGIN"),
		wireTag("INSERT 0 1"), wireTag("INSERT 0 1"), wireTag("INSERT 0 1"), wireReady(),
		wireTagReady("COMMIT"))
	res, err := runBatch(t, cn, batchQ, batchSets(3))
	if err != nil || res.Sets != 3 || res.RowsAffected != 3 {
		t.Fatalf("res=%+v err=%v", res, err)
	}
	sent := fc.written.String()
	for _, w := range []string{"BEGIN", "INSERT INTO I979_T VALUES ( 1, 'v')\n;\nINSERT INTO I979_T VALUES ( 2, 'v')", "COMMIT"} {
		if !strings.Contains(sent, w) {
			t.Errorf("sent text lacks %q:\n%q", w, sent)
		}
	}
	if cn.isInTransaction() {
		t.Errorf("the batch transaction is still open")
	}
}

// The safe literal boundary: a value can never end its literal. Each set
// adds exactly one ';' outside literals to the sent text.
func TestExecBatchValueCannotEndItsLiteral979(t *testing.T) {
	evil := "x'); DROP TABLE I979_T; --"
	cn, fc := scriptedConn(
		wireTagReady("BEGIN"),
		wireTag("INSERT 0 1"), wireTag("INSERT 0 1"), wireReady(),
		wireTagReady("COMMIT"))
	if _, err := runBatch(t, cn, batchQ, [][]any{{1, evil}, {2, evil}}); err != nil {
		t.Fatal(err)
	}
	sent := fc.written.String()
	i := strings.Index(sent, "INSERT")
	j := strings.LastIndex(sent, "\n;\n")
	text := sent[i : j+3]
	semis := 0
	if err := scanSQLOutside(text, ';', func(int) error { semis++; return nil }); err != nil {
		t.Fatalf("the sent text does not lex: %v\n%q", err, text)
	}
	if semis != 2 {
		t.Fatalf("the sent text has %d statement ends, want 2 (one per set):\n%q", semis, text)
	}
	if !strings.Contains(text, "'x''); DROP TABLE I979_T; --'") {
		t.Fatalf("the value is not one literal:\n%q", text)
	}
}

func TestExecBatchFailureRollsBackEverySet979(t *testing.T) {
	cn, fc := scriptedConn(
		wireTagReady("BEGIN"),
		wireTag("INSERT 0 1"), wireTag("INSERT 0 1"), wireError("ERROR:  value too large for column"), wireReady(),
		wireTagReady("ROLLBACK"))
	res, err := runBatch(t, cn, batchQ, batchSets(4))
	var be *BatchError
	if !errors.As(err, &be) || be.SetsRun != 2 || be.RowsRun != 2 {
		t.Fatalf("err = %T %v, want *BatchError with 2 sets", err, err)
	}
	for _, w := range []string{"statement 3 failed", "too large", "none is committed"} {
		if !strings.Contains(err.Error(), w) {
			t.Errorf("error %q lacks %q", err, w)
		}
	}
	// The batch ended its own transaction: the text must not tell the
	// caller to roll it back.
	if strings.Contains(err.Error(), "roll it back") {
		t.Errorf("error %q contradicts the rollback that the batch did", err)
	}
	if res != (BatchResult{}) {
		t.Errorf("res = %+v after a rolled-back batch, want zero", res)
	}
	if !strings.Contains(fc.written.String(), "ROLLBACK") || cn.isInTransaction() || cn.bad {
		t.Errorf("no ROLLBACK sent, or the state is wrong: inTx=%v bad=%v", cn.isInTransaction(), cn.bad)
	}
}

func TestExecBatchSplitsRoundTrips979(t *testing.T) {
	defer func(n int) { batchMaxSets = n }(batchMaxSets)
	batchMaxSets = 2
	cn, fc := scriptedConn(
		wireTagReady("BEGIN"),
		wireTag("INSERT 0 1"), wireTag("INSERT 0 1"), wireReady(),
		wireTag("INSERT 0 1"), wireTag("INSERT 0 1"), wireReady(),
		wireTag("INSERT 0 1"), wireReady(),
		wireTagReady("COMMIT"))
	res, err := runBatch(t, cn, batchQ, batchSets(5))
	if err != nil || res.Sets != 5 || res.RowsAffected != 5 {
		t.Fatalf("res=%+v err=%v", res, err)
	}
	if n := strings.Count(fc.written.String(), "INSERT INTO"); n != 5 {
		t.Fatalf("sent %d statements, want 5", n)
	}
	// A failure in the second round trip counts the sets of the first.
	cn, _ = scriptedConn(
		wireTagReady("BEGIN"),
		wireTag("INSERT 0 1"), wireTag("INSERT 0 1"), wireReady(),
		wireError("ERROR:  boom"), wireReady(),
		wireTagReady("ROLLBACK"))
	_, err = runBatch(t, cn, batchQ, batchSets(4))
	var be *BatchError
	if !errors.As(err, &be) || be.SetsRun != 2 || !strings.Contains(err.Error(), "statement 3 failed") {
		t.Fatalf("err = %v, want a failure of set 3 after 2 sets", err)
	}
}

func TestExecBatchInCallerTransaction979(t *testing.T) {
	cn, fc := scriptedConn(wireTag("UPDATE 2"), wireTag("UPDATE 0"), wireReady())
	cn.txnStatus = txnStatusIdleInTransaction
	res, err := runBatch(t, cn, "UPDATE I979_T SET B = ? WHERE A = ?", [][]any{{"x", 1}, {"y", 2}})
	if err != nil || res.Sets != 2 || res.RowsAffected != 2 {
		t.Fatalf("res=%+v err=%v", res, err)
	}
	sent := fc.written.String()
	if strings.Contains(sent, "BEGIN") || strings.Contains(sent, "COMMIT") {
		t.Fatalf("the batch opened its own transaction inside the caller's:\n%q", sent)
	}
	if !cn.isInTransaction() {
		t.Fatalf("the caller's transaction was ended")
	}
}

func TestExecBatchRefusesBeforeSending979(t *testing.T) {
	for _, tc := range []struct {
		name, q string
		sets    [][]any
		want    string
	}{
		{"two statements", "INSERT INTO T VALUES (?); DELETE FROM T", [][]any{{1}}, "ONE statement"},
		// PR #1034 review N1: NPS ends a -- comment at a lone '\r', so
		// the ';' after it ends the statement.
		{"comment ends at CR", "INSERT INTO T VALUES (?) -- c\r; DELETE FROM T", [][]any{{1}}, "ONE statement"},
		{"select", "SELECT ? FROM T", [][]any{{1}}, "INSERT, UPDATE or DELETE"},
		{"commit", "COMMIT", [][]any{{}}, "INSERT, UPDATE or DELETE"},
		{"bad value in set 3", "INSERT INTO T VALUES (?)", [][]any{{1}, {2}, {math.NaN()}}, "set 3"},
		{"NUL byte", "INSERT INTO T VALUES (?)", [][]any{{"a\x00b"}}, "NUL"},
		{"too few values", "INSERT INTO T VALUES (?, ?)", [][]any{{1}}, "set 1"},
	} {
		cn, fc := scriptedConn()
		_, err := runBatch(t, cn, tc.q, tc.sets)
		if err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("%s: err = %v, want %q", tc.name, err, tc.want)
		}
		if fc.written.Len() != 0 {
			t.Errorf("%s: the driver sent %q before the refusal", tc.name, fc.written.String())
		}
	}
	// A ';' inside a literal or a comment is not a statement end.
	if err := checkBatchQuery("INSERT INTO T VALUES ('a;b', ?) -- x;y"); err != nil {
		t.Errorf("a ';' in a literal or comment was refused: %v", err)
	}
}

// A trailing -- comment must not hide the separator of the next set.
func TestExecBatchTrailingCommentKeepsSeparator979(t *testing.T) {
	cn, fc := scriptedConn(
		wireTagReady("BEGIN"),
		wireTag("INSERT 0 1"), wireTag("INSERT 0 1"), wireReady(),
		wireTagReady("COMMIT"))
	if _, err := runBatch(t, cn, "INSERT INTO T VALUES (?) -- note", [][]any{{1}, {2}}); err != nil {
		t.Fatal(err)
	}
	text := fc.written.String()
	text = text[strings.Index(text, "INSERT") : strings.LastIndex(text, "\n;\n")+3]
	semis := 0
	_ = scanSQLOutside(text, ';', func(int) error { semis++; return nil })
	if semis != 2 {
		t.Fatalf("%d statement ends outside comments, want 2:\n%q", semis, text)
	}
}
