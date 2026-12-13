package smartwire

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
	"fmt"
	"regexp"
	"strings"
)

// Small API items of the catalog and load extension (CATALOG-AND-LOAD.md
// section 6). Go has no cursor object and database/sql has its own pool
// statistics (sql.DB.Stats), so the items that exist only for those
// concepts are not here: a result has no row number, a procedure runs with
// db.ExecContext(ctx, "CALL p(?)", arg), and the pool is described by
// db.Stats(). What Go does not give is below.

// CommandTagReader gives the command tag of the last statement that
// completed on a connection, for example "INSERT 0 5" or "CREATE TABLE".
// NPS sends the tag of a query after its rows, and the tag of a SELECT has
// no count. The value is "" when no statement has completed yet in the
// current call: a first statement that failed leaves no tag. When a later
// statement of a text with several statements fails, the value is the tag
// of the last statement that completed before it. A result whose rows are
// not all read has no tag until the last row is read.
//
// Use it through database/sql with sql.Conn.Raw, or call LastCommandTag:
//
//	err := conn.Raw(func(dc any) error {
//		tag = dc.(smartwire.CommandTagReader).CommandTag()
//		return nil
//	})
type CommandTagReader interface {
	CommandTag() string
}

// CommandTag returns the command tag of the last statement that completed.
func (cn *conn) CommandTag() string { return cn.lastTag }

// LastCommandTag returns the command tag of the last statement that
// completed on c (see CommandTagReader). c must be a connection of this
// driver.
func LastCommandTag(ctx context.Context, c *sql.Conn) (string, error) {
	var tag string
	err := c.Raw(func(dc any) error {
		r, ok := dc.(CommandTagReader)
		if !ok {
			return fmt.Errorf("smartwire: LastCommandTag needs a connection of the smartwire driver, not %T", dc)
		}
		tag = r.CommandTag()
		return nil
	})
	return tag, err
}

// TxBeginner is what Transaction needs: *sql.DB, *sql.Conn and any other
// type with the BeginTx method of database/sql.
type TxBeginner interface {
	BeginTx(ctx context.Context, opts *sql.TxOptions) (*sql.Tx, error)
}

// ErrTransactionOpen is returned by Transaction when the connection is
// already in a transaction (BEGIN as SQL text). NPS has no savepoints, so
// a transaction cannot nest, and Transaction sends nothing then.
var ErrTransactionOpen = errors.New("smartwire: a transaction is already open on this connection")

// Transaction runs fn in one transaction. It commits when fn returns nil,
// and it rolls back when fn returns an error or panics. The error of fn
// goes back to the caller as it is; a panic goes on after the rollback. A
// ROLLBACK that fails after an error of fn goes to the log, and the error
// of fn is still the result.
//
// When a statement of fn failed and fn went on with a nil result, NPS has
// rolled the transaction back. The commit at the end then returns an
// error (errors.Is(err, ErrInFailedTransaction) is true) and never reads
// as a success.
//
// fn gets only the *sql.Tx, so a nested Transaction is not possible. With
// a *sql.Conn that is already in a transaction, Transaction returns
// ErrTransactionOpen and sends nothing. Only the end of fn commits or
// rolls back: a statement of fn whose SQL text holds COMMIT, END,
// ROLLBACK or ABORT as a statement gives ErrTransactionControl, and the
// driver sends nothing.
//
// The Go API stays open: when fn calls tx.Commit or tx.Rollback, the driver
// sends it, and Transaction then returns sql.ErrTxDone, because the block
// did not end the transaction itself. When ctx ends while fn runs,
// database/sql rolls the transaction back at once, and the connection
// stays usable.
//
// db is a *sql.DB (a pooled connection runs the transaction) or a
// *sql.Conn. opts may be nil. With another TxBeginner the driver cannot
// see the connection, and the COMMIT and ROLLBACK check does not apply.
func Transaction(ctx context.Context, db TxBeginner, opts *sql.TxOptions, fn func(tx *sql.Tx) error) (err error) {
	if db == nil || fn == nil {
		return errors.New("smartwire: Transaction needs a database and a function")
	}
	pool, ok := db.(*sql.DB)
	if !ok {
		_, err = transactionOn(ctx, db, opts, fn)
		return err
	}
	// Take one connection of the pool, so that the block can mark it.
	// Review 2 of #1113 (NOTE 3): database/sql retries BeginTx of a *sql.DB
	// on driver.ErrBadConn, but not BeginTx of a *sql.Conn. So the block
	// retries once on a new connection itself. It does so only when BeginTx
	// gave driver.ErrBadConn: the driver contract says that then nothing
	// was sent, and fn has not run yet.
	for attempt := 1; ; attempt++ {
		c, cerr := pool.Conn(ctx)
		if cerr != nil {
			return cerr
		}
		var retry bool
		retry, err = transactionOn(ctx, c, opts, fn)
		_ = c.Close()
		if !retry || attempt > 1 {
			return err
		}
	}
}

// transactionOn runs the block of Transaction on db. retry is true only
// when BeginTx failed with driver.ErrBadConn, before fn ran.
func transactionOn(ctx context.Context, db TxBeginner, opts *sql.TxOptions, fn func(tx *sql.Tx) error) (retry bool, err error) {
	c, _ := db.(*sql.Conn)
	// mark sets or clears the block mark of the driver connection.
	mark := func(on bool) error {
		if c == nil {
			return nil
		}
		return c.Raw(func(dc any) error {
			if cn, ok := dc.(*conn); ok {
				cn.txBlock = on
			}
			return nil
		})
	}
	if c != nil {
		busy := false
		if rerr := c.Raw(func(dc any) error {
			if cn, ok := dc.(*conn); ok && cn.isInTransaction() {
				busy = true
			}
			return nil
		}); rerr != nil {
			return false, rerr
		}
		if busy {
			return false, ErrTransactionOpen
		}
	}
	tx, err := db.BeginTx(ctx, opts)
	if err != nil {
		return errors.Is(err, driver.ErrBadConn), err
	}
	// Port rule 10: inside the block only its end commits or rolls back.
	// A COMMIT in the SQL text of fn would end the transaction in the
	// middle, and the rest of fn would run in autocommit. The mark makes
	// the driver refuse such a statement of the caller before it sends
	// anything. Review 2 of #1113 (B1): the check runs only at the entry
	// points of caller statements (refuseTxControl), never in the send
	// path. database/sql rolls back at once when ctx ends inside fn, and
	// fn may call tx.Commit or tx.Rollback: the driver's own COMMIT and
	// ROLLBACK must go out while the mark is on.
	if merr := mark(true); merr != nil {
		_ = tx.Rollback()
		return false, merr
	}
	unmark := func() {
		if merr := mark(false); merr != nil {
			elog.Fatalf(chopPath(funName()), "clearing the transaction block mark failed: %v", merr)
		}
	}
	rollback := func(why string) {
		unmark()
		if rerr := tx.Rollback(); rerr != nil && !errors.Is(rerr, sql.ErrTxDone) {
			elog.Fatalf(chopPath(funName()), "ROLLBACK after %s failed: %v", why, rerr)
		}
	}
	done := false
	defer func() {
		if !done {
			// fn panicked: the panic goes on after the rollback.
			rollback("a panic in the transaction function")
		}
	}()
	if ferr := fn(tx); ferr != nil {
		done = true
		rollback("an error in the transaction function")
		return false, ferr
	}
	done = true
	unmark()
	return false, tx.Commit()
}

// refuseTxControl refuses a caller statement whose SQL text ends the
// transaction while fn of Transaction runs (port rule 10). Only the entry
// points of caller statements call it (Exec, Query, Prepare, the Exec and
// Query of a prepared statement). ExecBatch takes only one INSERT, UPDATE
// or DELETE (checkBatchQuery), so it needs no check. The driver's own BEGIN,
// COMMIT and ROLLBACK go through simpleExec and never meet this check, so
// a rollback of database/sql (ctx ended) or tx.Commit is never refused.
// The check never exempts a statement by its text.
func (cn *conn) refuseTxControl(query string) error {
	if !cn.txBlock {
		return nil
	}
	if w := txControlIn(query); w != "" {
		return fmt.Errorf("%w (the statement starts with %s)", ErrTransactionControl, w)
	}
	return nil
}

// ErrTransactionControl is the error of a statement inside Transaction
// whose SQL text holds COMMIT, END, ROLLBACK or ABORT as a statement. The
// driver sends nothing; return from fn to commit, or return an error to
// roll back.
var ErrTransactionControl = errors.New("smartwire: COMMIT, END, ROLLBACK or ABORT in the SQL text inside Transaction; the end of the function commits or rolls back")

// txControlWords are the first words of a statement that ends a
// transaction on NPS: COMMIT and END commit, ROLLBACK and ABORT roll back.
var txControlWords = map[string]bool{"COMMIT": true, "END": true, "ROLLBACK": true, "ABORT": true}

var txControlWordRe = regexp.MustCompile(`(?i)\b(COMMIT|END|ROLLBACK|ABORT)\b`)

// txControlIn returns the first statement keyword of q that ends a
// transaction, or "". Statements split at the ';' outside literals,
// quoted identifiers and comments (scanSQLOutside, so a '--' comment ends
// at CR or LF as on NPS). A ';' between BEGIN_PROC and END_PROC is part of
// a procedure body and does not split: "END;" in NZPLSQL is no COMMIT.
// When the text cannot be split (an unterminated literal), any of the
// four words counts, so the check can only refuse too much, never miss.
func txControlIn(q string) string {
	isWord := func(b byte) bool {
		return b == '_' || b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' || b >= '0' && b <= '9'
	}
	// The BEGIN_PROC and END_PROC words outside literals and comments.
	type procMark struct {
		at    int
		begin bool
	}
	var marks []procMark
	if err := scanSQLOutside(q, '_', func(i int) error {
		s, e := i, i
		for s > 0 && isWord(q[s-1]) {
			s--
		}
		for e < len(q) && isWord(q[e]) {
			e++
		}
		switch strings.ToUpper(q[s:e]) {
		case "BEGIN_PROC":
			marks = append(marks, procMark{s, true})
		case "END_PROC":
			marks = append(marks, procMark{s, false})
		}
		return nil
	}); err != nil {
		if m := txControlWordRe.FindString(q); m != "" {
			return strings.ToUpper(m)
		}
		return ""
	}
	inProc := func(i int) bool {
		open := false
		for _, m := range marks {
			if m.at > i {
				break
			}
			open = m.begin
		}
		return open
	}
	starts := []int{0}
	_ = scanSQLOutside(q, ';', func(i int) error {
		if !inProc(i) {
			starts = append(starts, i+1)
		}
		return nil
	})
	for _, st := range starts {
		if w := firstKeyword(q[st:]); txControlWords[w] {
			return w
		}
	}
	return ""
}
