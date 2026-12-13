package catalog

import "context"

// The functions below name the keys and the parameters of the file for
// the common reads. Each one is a call of Query or DDL: the SQL, the
// columns and the rules stay in the file. In each function:
//
//   - database "" means the database of the connection;
//   - a pattern is a LIKE pattern, and "" means every name ("%"). In a
//     pattern '_' matches one character: use EscapeLike for one exact name;
//   - schema, relation and the other exact names are required;
//   - a name and a pattern follow the name rule of the package: a plain one
//     folds to the identifier_case of the server (admin finds ADMIN), and
//     one in double quotes keeps its case (`"admin"`). In a pattern, a '_'
//     or '%' that must match itself needs EscapeLike first; to find the
//     schema my_s, give EscapeLike("my_s"), or `"` + EscapeLike("my_s") + `"`
//     to keep its case.

// opt puts a value in p unless it is "" (not given: the default of the
// file applies).
func opt(p Params, name, value string) Params {
	if value != "" {
		p[name] = value
	}
	return p
}

func exact(database, schema, name, nameParam string) Params {
	return opt(Params{"schema": schema, nameParam: name}, "database", database)
}

// Databases lists the databases of the server.
func (c *Catalog) Databases(ctx context.Context, pattern string) ([]Row, error) {
	return c.named(ctx, "databases", opt(Params{}, "database_pattern", pattern))
}

// Schemas lists the user schemas of a database.
func (c *Catalog) Schemas(ctx context.Context, database, schemaPattern string) ([]Row, error) {
	return c.named(ctx, "schemas", opt(opt(Params{}, "database", database), "schema_pattern", schemaPattern))
}

// Tables lists the user tables of a database. The column objtype is
// "TABLE", "EXTERNAL TABLE" or "TEMP TABLE".
func (c *Catalog) Tables(ctx context.Context, database, schemaPattern, tablePattern string) ([]Row, error) {
	return c.named(ctx, "tables", opt(opt(opt(Params{}, "database", database), "schema_pattern", schemaPattern), "table_pattern", tablePattern))
}

// Table returns the row of one table. No such table is an error that
// wraps ErrNotFound.
func (c *Catalog) Table(ctx context.Context, database, schema, table string) (Row, error) {
	rows, err := c.named(ctx, "table", exact(database, schema, table, "relation"))
	if err != nil {
		return nil, err
	}
	return rows[0], nil
}

// Views lists the user views of a database.
func (c *Catalog) Views(ctx context.Context, database, schemaPattern, viewPattern string) ([]Row, error) {
	return c.named(ctx, "views", opt(opt(opt(Params{}, "database", database), "schema_pattern", schemaPattern), "view_pattern", viewPattern))
}

// Columns lists the columns of a table, a view or a sequence, in their
// order. A relation that does not exist is an error that wraps
// ErrNotFound.
func (c *Catalog) Columns(ctx context.Context, database, schema, relation string) ([]Row, error) {
	return c.named(ctx, "columns", exact(database, schema, relation, "relation"))
}

// Procedures lists the stored procedures of a database, one row for each
// overload.
func (c *Catalog) Procedures(ctx context.Context, database, schemaPattern, procedurePattern string) ([]Row, error) {
	return c.named(ctx, "procedures", opt(opt(opt(Params{}, "database", database), "schema_pattern", schemaPattern), "procedure_pattern", procedurePattern))
}

// Synonyms lists the synonyms of a database.
func (c *Catalog) Synonyms(ctx context.Context, database, schemaPattern, synonymPattern string) ([]Row, error) {
	return c.named(ctx, "synonyms", opt(opt(opt(Params{}, "database", database), "schema_pattern", schemaPattern), "synonym_pattern", synonymPattern))
}

// Sequences lists the sequences of a database.
func (c *Catalog) Sequences(ctx context.Context, database, schemaPattern, sequencePattern string) ([]Row, error) {
	return c.named(ctx, "sequences", opt(opt(opt(Params{}, "database", database), "schema_pattern", schemaPattern), "sequence_pattern", sequencePattern))
}

// PrimaryKey lists the columns of the primary key of a table, in the key
// order. A table without a primary key gives no row.
func (c *Catalog) PrimaryKey(ctx context.Context, database, schema, table string) ([]Row, error) {
	return c.named(ctx, "primary_key", exact(database, schema, table, "relation"))
}

// UniqueKeys lists the columns of the unique constraints of a table.
func (c *Catalog) UniqueKeys(ctx context.Context, database, schema, table string) ([]Row, error) {
	return c.named(ctx, "unique_keys", exact(database, schema, table, "relation"))
}

// ForeignKeys lists the columns of the foreign keys of a table: the keys
// that refer to other tables.
func (c *Catalog) ForeignKeys(ctx context.Context, database, schema, table string) ([]Row, error) {
	return c.named(ctx, "foreign_keys", exact(database, schema, table, "relation"))
}

// ReferencingKeys lists the foreign keys of other tables that refer to
// this table.
func (c *Catalog) ReferencingKeys(ctx context.Context, database, schema, table string) ([]Row, error) {
	return c.named(ctx, "referencing_keys", exact(database, schema, table, "relation"))
}

// Keys holds all key rows of one table.
type Keys struct {
	Primary, Unique, Foreign, Referencing []Row
}

// Keys reads the primary key, the unique keys, the foreign keys and the
// referencing keys of a table. One failed read fails the call. A table
// that does not exist is an error that wraps ErrNotFound.
func (c *Catalog) Keys(ctx context.Context, database, schema, table string) (*Keys, error) {
	// The key queries give no row for a table with no key and for a table
	// that does not exist. The table query tells the two cases apart, so a
	// wrong name never reads as "no keys".
	if _, err := c.Table(ctx, database, schema, table); err != nil {
		return nil, err
	}
	var k Keys
	var err error
	if k.Primary, err = c.PrimaryKey(ctx, database, schema, table); err != nil {
		return nil, err
	}
	if k.Unique, err = c.UniqueKeys(ctx, database, schema, table); err != nil {
		return nil, err
	}
	if k.Foreign, err = c.ForeignKeys(ctx, database, schema, table); err != nil {
		return nil, err
	}
	if k.Referencing, err = c.ReferencingKeys(ctx, database, schema, table); err != nil {
		return nil, err
	}
	return &k, nil
}

// DistributionColumns lists the DISTRIBUTE ON columns of a table, in
// order. No row means DISTRIBUTE ON RANDOM.
func (c *Catalog) DistributionColumns(ctx context.Context, database, schema, table string) ([]Row, error) {
	return c.named(ctx, "distribution_columns", exact(database, schema, table, "relation"))
}

// OrganizeColumns lists the ORGANIZE ON columns of a table, in order.
func (c *Catalog) OrganizeColumns(ctx context.Context, database, schema, table string) ([]Row, error) {
	return c.named(ctx, "organize_columns", exact(database, schema, table, "relation"))
}

// TableDDL returns CREATE TABLE with the columns, types, NOT NULL,
// DEFAULT, constraints, DISTRIBUTE ON and ORGANIZE ON, then the COMMENT
// statements. The rule of the file refuses an external and a temporary
// table.
func (c *Catalog) TableDDL(ctx context.Context, database, schema, table string) ([]string, error) {
	return c.DDL(ctx, "table", exact(database, schema, table, "relation"))
}

// ViewDDL returns CREATE OR REPLACE VIEW and its COMMENT statement.
func (c *Catalog) ViewDDL(ctx context.Context, database, schema, view string) ([]string, error) {
	return c.DDL(ctx, "view", exact(database, schema, view, "view"))
}

// ProcedureDDL returns CREATE OR REPLACE PROCEDURE of one overload.
// arguments is the column "arguments" of Procedures, for example
// "(INTEGER, CHARACTER VARYING(20))".
func (c *Catalog) ProcedureDDL(ctx context.Context, database, schema, procedure, arguments string) ([]string, error) {
	p := exact(database, schema, procedure, "procedure")
	p["arguments"] = arguments
	return c.DDL(ctx, "procedure", p)
}

// SynonymDDL returns CREATE SYNONYM.
func (c *Catalog) SynonymDDL(ctx context.Context, database, schema, synonym string) ([]string, error) {
	return c.DDL(ctx, "synonym", exact(database, schema, synonym, "synonym"))
}

// SequenceDDL returns CREATE SEQUENCE with the next value as START WITH.
// The rule of the file needs the database name here: a sequence reads as
// a relation with the full name database.schema.sequence.
func (c *Catalog) SequenceDDL(ctx context.Context, database, schema, sequence string) ([]string, error) {
	return c.DDL(ctx, "sequence", exact(database, schema, sequence, "sequence"))
}

// ExternalTable returns the options of one external table: the DATAOBJECT
// and each option of the USING clause. No such external table is an error
// that wraps ErrNotFound.
func (c *Catalog) ExternalTable(ctx context.Context, database, schema, table string) (Row, error) {
	rows, err := c.named(ctx, "external_table", exact(database, schema, table, "relation"))
	if err != nil {
		return nil, err
	}
	return rows[0], nil
}

// ExternalTableDDL returns CREATE EXTERNAL TABLE with the columns and the
// USING options. The rule of the file refuses an external table that it
// cannot rebuild without loss (a fixed-length, compressed or cloud table,
// or an option it does not render): that is an error, never partial DDL.
func (c *Catalog) ExternalTableDDL(ctx context.Context, database, schema, table string) ([]string, error) {
	return c.DDL(ctx, "external_table", exact(database, schema, table, "relation"))
}

// TableSizes lists the storage of each table and external table.
// allocated_bytes, used_bytes and skew are NULL (nil) for a table with no
// data on disk: nil means "no storage", never 0.
func (c *Catalog) TableSizes(ctx context.Context, database, schemaPattern, tablePattern string) ([]Row, error) {
	return c.named(ctx, "table_sizes", opt(opt(opt(Params{}, "database", database), "schema_pattern", schemaPattern), "table_pattern", tablePattern))
}

// Sessions lists the sessions. A user without the ADMIN privilege sees
// only the own sessions: a short list is a valid answer, not an error.
func (c *Catalog) Sessions(ctx context.Context, userPattern, databasePattern string) ([]Row, error) {
	return c.named(ctx, "sessions", opt(opt(Params{}, "user_pattern", userPattern), "database_pattern", databasePattern))
}

// RunningQueries lists the queries that run now. An empty list is a valid
// answer.
func (c *Catalog) RunningQueries(ctx context.Context) ([]Row, error) {
	return c.named(ctx, "running_queries", Params{})
}

// QueryHistory lists the recent queries, newest first. NPS keeps only the
// recent ones. For a user without the ADMIN privilege, NPS gives the
// rows of other users with qh_user, qh_database and qh_sql NULL; a
// pattern skips them.
func (c *Catalog) QueryHistory(ctx context.Context, userPattern, databasePattern string) ([]Row, error) {
	return c.named(ctx, "query_history", opt(opt(Params{}, "user_pattern", userPattern), "database_pattern", databasePattern))
}

// Users lists the users. Without the ADMIN privilege NPS shows only the
// own user.
func (c *Catalog) Users(ctx context.Context, userPattern string) ([]Row, error) {
	return c.named(ctx, "users", opt(Params{}, "user_pattern", userPattern))
}

// Groups lists the groups that the user may see.
func (c *Catalog) Groups(ctx context.Context, groupPattern string) ([]Row, error) {
	return c.named(ctx, "groups", opt(Params{}, "group_pattern", groupPattern))
}

// GroupMembers lists the (groupname, username) pairs of the groups.
func (c *Catalog) GroupMembers(ctx context.Context, groupPattern, userPattern string) ([]Row, error) {
	return c.named(ctx, "group_members", opt(opt(Params{}, "group_pattern", groupPattern), "user_pattern", userPattern))
}

// Functions lists the user-defined functions of a database, one row for
// each signature.
func (c *Catalog) Functions(ctx context.Context, database, schemaPattern, functionPattern string) ([]Row, error) {
	return c.named(ctx, "functions", opt(opt(opt(Params{}, "database", database), "schema_pattern", schemaPattern), "function_pattern", functionPattern))
}

// Aggregates lists the user-defined aggregates of a database, one row for
// each signature.
func (c *Catalog) Aggregates(ctx context.Context, database, schemaPattern, aggregatePattern string) ([]Row, error) {
	return c.named(ctx, "aggregates", opt(opt(opt(Params{}, "database", database), "schema_pattern", schemaPattern), "aggregate_pattern", aggregatePattern))
}

// Objects searches across the object types of a database: tables,
// external tables, views, sequences, synonyms, procedures and more. The
// column objtype names the type; objtypePattern filters it.
func (c *Catalog) Objects(ctx context.Context, database, schemaPattern, objectPattern, objtypePattern string) ([]Row, error) {
	return c.named(ctx, "objects", opt(opt(opt(opt(Params{}, "database", database), "schema_pattern", schemaPattern), "object_pattern", objectPattern), "objtype_pattern", objtypePattern))
}
