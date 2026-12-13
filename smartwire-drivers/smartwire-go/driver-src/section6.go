package smartwire

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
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
// ErrTransactionOpen and sends nothing. A COMMIT or ROLLBACK that fn
// sends as SQL text ends the transaction before the commit at the end: the
// commit then returns an error, because there is no transaction to commit.
//
// db is a *sql.DB (a pooled connection runs the transaction) or a
// *sql.Conn. opts may be nil.
func Transaction(ctx context.Context, db TxBeginner, opts *sql.TxOptions, fn func(tx *sql.Tx) error) (err error) {
	if db == nil || fn == nil {
		return errors.New("smartwire: Transaction needs a database and a function")
	}
	if c, ok := db.(*sql.Conn); ok {
		busy := false
		if rerr := c.Raw(func(dc any) error {
			if cn, ok := dc.(*conn); ok && cn.isInTransaction() {
				busy = true
			}
			return nil
		}); rerr != nil {
			return rerr
		}
		if busy {
			return ErrTransactionOpen
		}
	}
	tx, err := db.BeginTx(ctx, opts)
	if err != nil {
		return err
	}
	rollback := func(why string) {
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
		return ferr
	}
	done = true
	return tx.Commit()
}
