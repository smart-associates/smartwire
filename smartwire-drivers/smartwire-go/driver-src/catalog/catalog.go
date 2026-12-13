// Package catalog lists the objects of an IBM Netezza (NPS) database and
// returns the DDL text that makes an object again (#1012).
//
// Every catalog query and every DDL rule comes from catalog-queries.json,
// the file that all SmartWire drivers share. The package has no catalog
// SQL of its own. It picks the row of the file for the release of the
// server (NPS 7.2 and 11.2 are proven live).
//
//	db, _ := sql.Open("smartwire", dsn)
//	cat, err := catalog.Open(ctx, db)
//	tables, err := cat.Tables(ctx, "", "ADMIN", "%")
//	ddl, err := cat.TableDDL(ctx, "", "ADMIN", "ORDERS")
//
// Names. A named function (Databases, Schemas, Tables, Table, Views,
// Columns, Procedures, Synonyms, Sequences, the key functions,
// ExternalTable, the DDL functions, DDL and ExportDDL) reads a name as an
// SQL statement reads it. A plain name folds to the identifier_case of the
// server: on the default NPS, "admin" finds ADMIN. A name in double quotes
// keeps its case: `"admin"` finds only admin, and "" is one quote. The
// rule is the section identifier_folds of the file (see FoldName). The
// Catalog reads the identifier_case once, at the first plain name. A call
// with only quoted names sends no identifier_case query. Query does not
// fold: it takes the name as NPS stores it. A value goes to the server as
// a "?" parameter of the driver, and a database, schema or sequence name
// that becomes an identifier is quoted with QuoteIdent.
//
// A failed catalog read is an error. It is never an empty list. A lookup
// of one object that finds no row gives an error that wraps ErrNotFound.
//
// # DDL of objects that another user owns
//
// A column default, a view definition, a type text and a procedure body
// are text that the owner of the object wrote. DDL refuses an object when
// such a value could end its place in the statement (ErrUnsafeDDL, see
// CheckFragment). That does not make the DDL safe to run: a default
// expression, a view query and a procedure body still run with the rights
// of the user who runs the DDL or uses the object. Read the DDL of an
// object that you do not own before you run it.
package catalog

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"sync"
)

// Querier runs a query. *sql.DB, *sql.Conn and *sql.Tx are Queriers. Use a
// *sql.Conn to read the catalog of the session that made a temporary
// object.
type Querier interface {
	QueryContext(ctx context.Context, query string, args ...interface{}) (*sql.Rows, error)
}

// ErrNotFound is in the chain of the error of a lookup that found no row:
// no such object, or no right to see it.
var ErrNotFound = errors.New("no such object")

// Row is one catalog row. The keys are the column names of the file, in
// lower case. A value is nil (NULL), a string, an int64, a float64 or a
// bool.
type Row map[string]interface{}

// String returns the text of a column; NULL and a column that the row
// does not have give "".
func (r Row) String(column string) string { return text(r[column]) }

// Bool returns the truth of a BOOLEAN column; NULL is false.
func (r Row) Bool(column string) bool { return isTrue(r[column]) }

// Int64 returns an integer column. ok is false for NULL and for a value
// that is not an integer.
func (r Row) Int64(column string) (n int64, ok bool) {
	if r[column] == nil {
		return 0, false
	}
	n, err := toInt64(r[column])
	return n, err == nil
}

// Catalog reads the catalog of one server through a Querier.
type Catalog struct {
	q       Querier
	file    *File
	version Version

	caseMu    sync.Mutex // guards identCase
	identCase string     // the identifier_case of the server, read at the first plain name
}

// Open returns a Catalog that uses the file that the driver ships. It
// reads the release of the server once.
func Open(ctx context.Context, q Querier) (*Catalog, error) {
	f, err := Shipped()
	if err != nil {
		return nil, err
	}
	return OpenFile(ctx, q, f)
}

// OpenFile is Open with another file (see Load).
func OpenFile(ctx context.Context, q Querier, f *File) (*Catalog, error) {
	if q == nil || f == nil {
		return nil, errors.New("catalog: the Querier and the File are required")
	}
	c := &Catalog{q: q, file: f}
	// The version query has no version of its own: take its first active
	// row.
	var vq *queryRow
	for _, row := range f.queries {
		if row.Key == "nps_version" && *row.IsActive && (vq == nil || *row.RuleOrder < *vq.RuleOrder) {
			vq = row
		}
	}
	if vq == nil {
		return nil, errors.New("catalog: the file has no active query \"nps_version\"")
	}
	rows, err := c.run(ctx, vq, nil, false)
	if err != nil {
		return nil, err
	}
	if c.version, err = ParseVersion(rows[0].String("version")); err != nil {
		return nil, err
	}
	return c, nil
}

// OpenKnown is Open for a caller that already knows the release and the
// identifier_case of the server of q, for example from an earlier call on
// the same connection. It sends no query. identifierCase "" means "not
// known yet": the Catalog then reads it at the first plain name. A case
// that the file has no active fold row for is an error at once.
func OpenKnown(q Querier, version Version, identifierCase string) (*Catalog, error) {
	f, err := Shipped()
	if err != nil {
		return nil, err
	}
	if q == nil || len(version) == 0 {
		return nil, errors.New("catalog: OpenKnown needs the Querier and the release")
	}
	if identifierCase != "" {
		if _, err := f.foldRowFor(identifierCase); err != nil {
			return nil, err
		}
	}
	return &Catalog{q: q, file: f, version: append(Version(nil), version...), identCase: identifierCase}, nil
}

// KnownIdentifierCase returns the identifier_case that the Catalog has
// read or was given, or "" when it has not read it yet. It sends no query.
func (c *Catalog) KnownIdentifierCase() string {
	c.caseMu.Lock()
	defer c.caseMu.Unlock()
	return c.identCase
}

// Version is the release of the server that Open read.
func (c *Catalog) Version() Version { return append(Version(nil), c.version...) }

// Query runs the query of the file with the key, for example "tables" or
// "foreign_keys", and returns its rows. The file names the parameters of
// each key. A key whose empty_means is "not_found" gives an error that
// wraps ErrNotFound when no row comes.
func (c *Catalog) Query(ctx context.Context, key string, params Params) ([]Row, error) {
	q, err := c.file.query(key, c.version)
	if err != nil {
		return nil, err
	}
	return c.run(ctx, q, params, false)
}

// QueryAllDatabases runs a list query for every database of the server.
// It uses the cross-database view of the row (xdb_view). NPS refuses that
// view to a user without the right; then the function reads the view of
// each database in turn. A database that refuses the read fails the whole
// call: a part of the answer is never returned as the answer. The
// parameter "database" is not allowed here.
func (c *Catalog) QueryAllDatabases(ctx context.Context, key string, params Params) ([]Row, error) {
	q, err := c.file.query(key, c.version)
	if err != nil {
		return nil, err
	}
	if q.XdbView == nil {
		return nil, fmt.Errorf("catalog: the query %q has no cross-database view", key)
	}
	if params["database"] != nil {
		return nil, fmt.Errorf("catalog: the query %q for all databases takes no database parameter", key)
	}
	if _, _, err := q.build(params, true); err != nil {
		return nil, err // a wrong parameter: no query of any database can work
	}
	rows, xerr := c.run(ctx, q, params, true)
	if xerr == nil {
		return rows, nil
	}
	if ctx.Err() != nil {
		return nil, xerr
	}
	dbs, err := c.Query(ctx, "databases", nil)
	if err != nil {
		return nil, fmt.Errorf("%w; the list of databases for the read of each database failed too: %v", xerr, err)
	}
	var all []Row
	for _, db := range dbs {
		p := Params{"database": db.String("database")}
		for k, v := range params {
			p[k] = v
		}
		part, err := c.run(ctx, q, p, false)
		if err != nil {
			return nil, fmt.Errorf("catalog: the cross-database view failed (%v), and the read of the database %q failed: %w", xerr, db.String("database"), err)
		}
		all = append(all, part...)
	}
	return all, nil
}

// run builds and runs one query row and checks its answer against the
// file: the column names, and empty_means.
func (c *Catalog) run(ctx context.Context, q *queryRow, params Params, useXdb bool) ([]Row, error) {
	query, args, err := q.build(params, useXdb)
	if err != nil {
		return nil, err
	}
	rows, err := c.q.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, fmt.Errorf("catalog: the query %q failed: %w", q.Key, err)
	}
	// database/sql gives the error of a failed close through rows.Err.
	defer rows.Close()
	cols, err := rows.Columns()
	if err != nil {
		return nil, fmt.Errorf("catalog: the query %q failed: %w", q.Key, err)
	}
	if len(cols) != len(q.Columns) {
		return nil, fmt.Errorf("catalog: the query %q gave %d columns, the file lists %d", q.Key, len(cols), len(q.Columns))
	}
	for i, name := range cols {
		if !strings.EqualFold(name, q.Columns[i]) {
			return nil, fmt.Errorf("catalog: the query %q gave the column %q at position %d, the file lists %q", q.Key, name, i+1, q.Columns[i])
		}
	}
	var out []Row
	for rows.Next() {
		vals := make([]interface{}, len(cols))
		ptrs := make([]interface{}, len(cols))
		for i := range vals {
			ptrs[i] = &vals[i]
		}
		if err := rows.Scan(ptrs...); err != nil {
			return nil, fmt.Errorf("catalog: the query %q failed: %w", q.Key, err)
		}
		row := Row{}
		for i, name := range q.Columns {
			row[name] = normal(vals[i])
		}
		out = append(out, row)
	}
	if err := rows.Err(); err != nil {
		// Never the rows before the failure: they are not the answer.
		return nil, fmt.Errorf("catalog: the query %q failed: %w", q.Key, err)
	}
	if len(out) == 0 {
		if q.EmptyMeans == "not_found" {
			return nil, fmt.Errorf("catalog: the query %q %s found no row: %w", q.Key, describe(params), ErrNotFound)
		}
		out = []Row{}
	}
	return out, nil
}

// normal makes the value types of a row few: string, int64, float64, bool
// and nil.
func normal(v interface{}) interface{} {
	switch x := v.(type) {
	case []byte:
		return string(x)
	case int:
		return int64(x)
	case int8:
		return int64(x)
	case int16:
		return int64(x)
	case int32:
		return int64(x)
	case float32:
		return float64(x)
	case nil, string, int64, float64, bool:
		return x
	}
	return fmt.Sprint(v)
}

// EscapeLike returns name as a LIKE pattern that matches only that name:
// a backslash goes before each '_', '%' and backslash (the like_escape
// rule of the file).
func EscapeLike(name string) string {
	return strings.NewReplacer(`\`, `\\`, `_`, `\_`, `%`, `\%`).Replace(name)
}
