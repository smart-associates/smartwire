package catalog

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"strings"
)

// exportRows returns the rows of ddl.export.order that hold for the
// server version, in rule_order. objects limits the kinds. A kind with no
// active row is an error: the export must not leave a kind out in
// silence.
func (f *File) exportRows(v Version, objects []string) ([]*exportRow, error) {
	if len(f.export) == 0 {
		return nil, errors.New("catalog: the file has no ddl.export order")
	}
	rows := append([]*exportRow(nil), f.export...)
	sort.SliceStable(rows, func(i, j int) bool { return *rows[i].RuleOrder < *rows[j].RuleOrder })
	var active []*exportRow
	for _, r := range rows {
		if r.holds(v) {
			active = append(active, r)
		}
	}
	if objects == nil {
		return active, nil
	}
	want := map[string]bool{}
	for _, o := range objects {
		want[strings.ToLower(o)] = true
	}
	have := map[string]bool{}
	for _, r := range active {
		have[r.Object] = true
	}
	var missing []string
	for o := range want {
		if !have[o] {
			missing = append(missing, o)
		}
	}
	if len(missing) > 0 {
		sort.Strings(missing)
		return nil, fmt.Errorf("catalog: the DDL export has no active row for %s on NPS %s", strings.Join(missing, ", "), v)
	}
	var out []*exportRow
	for _, r := range active {
		if want[r.Object] {
			out = append(out, r)
		}
	}
	return out, nil
}

// lessValue orders two catalog values: numbers by value, all else by
// text.
func lessValue(a, b interface{}) bool {
	x, okx := a.(int64)
	y, oky := b.(int64)
	if okx && oky {
		return x < y
	}
	return text(a) < text(b)
}

// ExportDDL returns the DDL of every object of one schema, as statements
// in the order in which they must run. The order is the section
// ddl.export of the file (first the sequences, then the tables, the
// external tables, the views, the procedures and the synonyms): the code
// has no list of kinds.
//
// database "" is the database of the connection. schema is required.
// database and schema follow the name rule of the package (FoldName): a
// plain name folds to the identifier_case of the server, and a name in
// double quotes keeps its case. objects limits the kinds, for example
// []string{"table", "view"}; nil means all. A kind that the file has no
// active row for is an error.
//
// A rule that refuses an object (a guard), or an object that is gone
// while the export runs, is an error that names the object. The call
// never skips an object and never returns a partial export. A schema with
// no object gives no statement and no error.
func (c *Catalog) ExportDDL(ctx context.Context, database, schema string, objects []string) ([]string, error) {
	if schema == "" {
		return nil, errors.New("catalog: the DDL export needs a schema name")
	}
	if objects != nil && len(objects) == 0 {
		return nil, errors.New("catalog: the DDL export filter is empty: give at least one kind, or nil for all")
	}
	rows, err := c.file.exportRows(c.version, objects)
	if err != nil {
		return nil, err
	}
	// The names follow the name rule of the package. The export folds the
	// schema and the database once; the objects that it lists carry the
	// names as the server stores them.
	folded, err := c.foldParams(ctx, opt(Params{"schema": schema}, "database", database))
	if err != nil {
		return nil, err
	}
	schema = folded["schema"].(string)
	database, _ = folded["database"].(string)
	// A schema that does not exist must be an error: the list queries
	// would give no row, and that reads as "the schema has no object".
	// The file names the check (ddl.export.schema_check); the list query
	// matches with LIKE, so the check needs the exact name: a row of
	// another schema never stands for this one.
	check := c.file.check
	if check == nil {
		return nil, errors.New("catalog: the file has no ddl.export.schema_check")
	}
	sq, err := c.file.query(check.ListQuery, c.version)
	if err != nil {
		return nil, err
	}
	cp := Params{}
	for name, v := range check.ListValues {
		cp[name] = v
	}
	for pname, arg := range check.ListArgs {
		value := map[string]string{"schema": schema, "database": database}[arg]
		if value == "" {
			continue
		}
		if kindOf(sq, pname) == "like" {
			value = EscapeLike(value)
		}
		cp[pname] = value
	}
	found, err := c.run(ctx, sq, cp, false)
	if err != nil {
		return nil, fmt.Errorf("catalog: DDL export: the check of the schema: %w", err)
	}
	exists := false
	for _, r := range found {
		if r.String(check.MatchField) == schema {
			exists = true
		}
	}
	if !exists {
		return nil, fmt.Errorf("catalog: DDL export: no such schema %q (a plain name folds to the identifier_case of the server; a name in double quotes keeps its case): %w", schema, ErrNotFound)
	}
	args := map[string]string{"schema": schema, "database": database}
	statements := []string{}
	for _, row := range rows {
		lq, err := c.file.query(row.ListQuery, c.version)
		if err != nil {
			return nil, err
		}
		kinds := map[string]string{}
		for _, p := range lq.Params {
			kinds[p.Name] = p.Kind
		}
		params := Params{}
		for name, v := range row.ListValues {
			params[name] = v
		}
		for pname, arg := range row.ListArgs {
			value := args[arg]
			if value == "" {
				continue
			}
			// The schema goes to a LIKE parameter: escape it, so that the
			// schema MY_S does not also list the objects of MYXS.
			if kinds[pname] == "like" {
				value = EscapeLike(value)
			}
			params[pname] = value
		}
		listed, err := c.run(ctx, lq, params, false)
		if err != nil {
			return nil, fmt.Errorf("catalog: DDL export: the list of the %s objects: %w", row.Object, err)
		}
		if row.SortField != "" {
			for _, r := range listed {
				if _, ok := r[row.SortField]; !ok {
					return nil, fmt.Errorf("catalog: DDL export: the list of the %s objects has no column %q", row.Object, row.SortField)
				}
			}
			// A stable sort keeps the list order of rows with equal values.
			sort.SliceStable(listed, func(i, j int) bool {
				return lessValue(listed[i][row.SortField], listed[j][row.SortField])
			})
		}
		for _, item := range listed {
			ddlParams := Params{}
			for p, field := range row.DDLParams {
				v, ok := item[field]
				if !ok {
					return nil, fmt.Errorf("catalog: DDL export: the list of the %s objects has no column %q", row.Object, field)
				}
				ddlParams[p] = v
			}
			got, err := c.ddl(ctx, row.Object, ddlParams)
			if err != nil {
				// A refused or vanished object stops the export and names
				// the object: a skip would give a schema with a hole.
				return nil, fmt.Errorf("catalog: DDL export of the %s %s: %w", row.Object, describe(ddlParams), err)
			}
			statements = append(statements, got...)
		}
	}
	return statements, nil
}

// kindOf returns the kind of the parameter of a query row ("" when the
// row has no such parameter).
func kindOf(q *queryRow, name string) string {
	for _, p := range q.Params {
		if p.Name == name {
			return p.Kind
		}
	}
	return ""
}
