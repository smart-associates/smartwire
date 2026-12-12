package smartwire

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
	"fmt"
	"strings"
)

// #979: a batch API. database/sql has no batch call, so a caller ran one
// Exec per parameter set: one network round trip per set and, in autocommit
// mode, one commit per set (1000 rows took minutes on NPS 7.2, as measured
// for the Python driver in #835). ExecBatch sends many sets in one simple
// query and runs them in one transaction.
//
// The safe literal boundary: the driver builds the SQL text of each set with
// nzInterpolate, the same code as a prepared statement. A value can never
// end its literal (a quote is doubled, a NUL byte is refused), and the
// driver never puts raw input in SQL. The statement text must be ONE
// statement: a ';' outside literals, identifiers and comments is refused, so
// the set count of the server answer is the set count of the caller.

// batchMaxText and batchMaxSets limit one round trip. A larger batch goes in
// more than one round trip, so the text in memory stays bounded.
var (
	batchMaxText = 256 * 1024
	batchMaxSets = 1000
)

// batchKeywords are the statement kinds that ExecBatch accepts. A query, a
// DDL statement or a transaction statement in a batch has no useful
// meaning, and a COMMIT inside the batch would end the batch transaction.
var batchKeywords = map[string]bool{"INSERT": true, "UPDATE": true, "DELETE": true}

// BatchResult is the result of ExecBatch.
type BatchResult struct {
	// Sets is the number of parameter sets that ran.
	Sets int
	// RowsAffected is the sum of the rows that the statements changed.
	RowsAffected int64
}

// ExecBatch runs query once for each parameter set in sets. query is one
// INSERT, UPDATE or DELETE statement with ? placeholders. Use it on a
// *sql.Conn:
//
//	conn, _ := db.Conn(ctx)
//	defer conn.Close()
//	res, err := smartwire.ExecBatch(ctx, conn, "INSERT INTO T VALUES (?, ?)",
//		[][]any{{1, "a"}, {2, "b"}})
//
// Outside a transaction, ExecBatch opens one transaction for the whole batch
// and commits once at the end. A failure rolls back every set, so no set is
// committed (all or nothing); the error says so. Inside a transaction that
// the caller opened on the same connection, the sets run in that
// transaction, and a failure aborts it, as for any failed statement.
//
// A failure of a set returns a *BatchError: SetsRun is the number of sets
// that ran before the failed set, and errors.Is and errors.As see the server
// error.
func ExecBatch(ctx context.Context, c *sql.Conn, query string, sets [][]any) (BatchResult, error) {
	var res BatchResult
	err := c.Raw(func(dc any) error {
		cn, ok := dc.(*conn)
		if !ok {
			return fmterrorf("ExecBatch needs a connection of the smartwire driver, not %T", dc)
		}
		var err error
		res, err = cn.execBatch(ctx, query, sets)
		return err
	})
	return res, err
}

// checkBatchQuery refuses a text that is not exactly one INSERT, UPDATE or
// DELETE statement.
func checkBatchQuery(query string) error {
	if err := scanSQLOutside(query, ';', func(int) error {
		return fmterrorf("ExecBatch takes ONE statement: the text has a ';' outside literals and comments")
	}); err != nil {
		return err
	}
	kw := firstKeyword(query)
	if !batchKeywords[kw] {
		return fmterrorf("ExecBatch takes an INSERT, UPDATE or DELETE statement, not %q", kw)
	}
	return nil
}

// batchValues converts one parameter set to driver values, as database/sql
// does for Exec (driver.Valuer included).
func batchValues(set []any) ([]driver.Value, error) {
	out := make([]driver.Value, len(set))
	for i, v := range set {
		dv, err := driver.DefaultParameterConverter.ConvertValue(v)
		if err != nil {
			return nil, err
		}
		out[i] = dv
	}
	return out, nil
}

func (cn *conn) execBatch(ctx context.Context, query string, sets [][]any) (res BatchResult, err error) {
	if cn.bad {
		return res, driver.ErrBadConn
	}
	if err := checkBatchQuery(query); err != nil {
		return res, err
	}
	if len(sets) == 0 {
		return res, nil
	}
	// Build every set before anything is sent: a bad value of set 900 must
	// not leave sets 1 to 899 applied. This checks the values only; the
	// text of each round trip is built again when it is sent, so the whole
	// batch text is never in memory at one time.
	for i, set := range sets {
		vals, err := batchValues(set)
		if err == nil {
			_, err = nzInterpolate(query, vals)
		}
		if err != nil {
			return res, fmterrorf("ExecBatch: set %d: %v; no set was sent", i+1, err)
		}
	}

	// One transaction for the batch when the caller has none (#835 in the
	// Python driver): one commit instead of one per set, and all or nothing.
	var tx driver.Tx
	if !cn.isInTransaction() {
		if tx, err = cn.begin(false); err != nil {
			return res, err
		}
	}
	fail := func(err error) (BatchResult, error) {
		if tx == nil {
			return res, err
		}
		outcome := "all sets are rolled back: ExecBatch ran them in one transaction, none is committed"
		if rerr := tx.Rollback(); rerr != nil {
			// The transaction state is not known: the pool must not reuse
			// this connection.
			cn.bad = true
			outcome = "the ROLLBACK failed (" + rerr.Error() + "); the server rolls back the transaction of a closed session"
		}
		res = BatchResult{}
		var be *BatchError
		if errors.As(err, &be) {
			// The state part of batchFailure ("the transaction is aborted,
			// roll it back") is for a caller's transaction. Here the batch
			// owns the transaction and has ended it: say what happened.
			be.Note = fmt.Sprintf("statement %d failed; statements 1 to %d ran (%d rows changed); %s",
				be.SetsRun+1, be.SetsRun, be.RowsRun, outcome)
			return res, be
		}
		return res, fmt.Errorf("%w [%s]", err, outcome)
	}

	var text strings.Builder
	start := 0 // index of the first set in text
	flush := func(end int) error {
		if end == start {
			return nil
		}
		r, err := cn.ExecContext(ctx, text.String(), nil)
		if err != nil {
			// The round trip started at set start+1: count the sets of the
			// earlier round trips too. One set is one statement, so the
			// statement count of the server answer is the set count.
			ran, rows := start, res.RowsAffected
			var be *BatchError
			if errors.As(err, &be) {
				ran += be.SetsRun
				rows += be.RowsRun
				err = be.Err
			}
			return cn.batchFailure(err, ran, rows)
		}
		if n, rerr := r.RowsAffected(); rerr == nil {
			res.RowsAffected += n
		}
		res.Sets = end
		text.Reset()
		start = end
		return nil
	}
	for i, set := range sets {
		vals, _ := batchValues(set)
		stmtText, _ := nzInterpolate(query, vals)
		if text.Len() > 0 && (text.Len()+len(stmtText) > batchMaxText || i-start >= batchMaxSets) {
			if err := flush(i); err != nil {
				return fail(err)
			}
		}
		// The newline ends a trailing -- comment of the statement before
		// the ';' separator.
		text.WriteString(stmtText)
		text.WriteString("\n;\n")
	}
	if err := flush(len(sets)); err != nil {
		return fail(err)
	}
	if tx != nil {
		if err := tx.Commit(); err != nil {
			res = BatchResult{}
			return res, fmt.Errorf("%w [ExecBatch: the COMMIT of the batch transaction failed; no set is committed, or the outcome is not known]", err)
		}
	}
	return res, nil
}
