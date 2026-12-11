package catalog

import (
	"context"
	"fmt"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

// The DDL renderer. It follows the rules of the 'ddl' part of the file
// (see its _about text) and the reference reader
// packaging/catalog_queries.py of the repository. It has no knowledge of
// an object type: a new object type or clause is a new row of the file.

var falseTexts = map[string]bool{"": true, "f": true, "false": true, "0": true, "no": true}

// isTrue is the test of 'if': a BOOLEAN test. NULL is false.
func isTrue(v interface{}) bool {
	switch x := v.(type) {
	case nil:
		return false
	case bool:
		return x
	case int64:
		return x != 0
	case float64:
		return x != 0
	}
	return !falseTexts[strings.ToLower(strings.TrimSpace(text(v)))]
}

// isSet is the test of 'if_set': a value is there. DEFAULT 0 is set
// although '0' is not true.
func isSet(v interface{}) bool {
	return v != nil && text(v) != ""
}

// text is the raw text of a catalog value.
func text(v interface{}) string {
	switch x := v.(type) {
	case nil:
		return ""
	case string:
		return x
	case int64:
		return strconv.FormatInt(x, 10)
	case float64:
		return strconv.FormatFloat(x, 'g', -1, 64)
	case bool:
		if x {
			return "true"
		}
		return "false"
	}
	return fmt.Sprint(v)
}

type lookup func(name string) (interface{}, error)

func passes(ifField, ifSetField string, get lookup) (bool, error) {
	if ifField != "" {
		v, err := get(ifField)
		if err != nil || !isTrue(v) {
			return false, err
		}
	}
	if ifSetField != "" {
		v, err := get(ifSetField)
		if err != nil || !isSet(v) {
			return false, err
		}
	}
	return true, nil
}

var placeholderRe = regexp.MustCompile(`\{([a-z_][a-z0-9_]*)(?::(ident|literal))?\}`)

// format fills the placeholders of a template in one pass, so a value is
// never scanned again. {f} is the raw text, {f:ident} a quoted identifier
// and {f:literal} a string literal. A NULL has no identifier and no
// literal form: that is an error, never the text of a wrong name.
func format(template string, get lookup) (string, error) {
	var ferr error
	out := placeholderRe.ReplaceAllStringFunc(template, func(m string) string {
		if ferr != nil {
			return ""
		}
		sub := placeholderRe.FindStringSubmatch(m)
		v, err := get(sub[1])
		if err != nil {
			ferr = err
			return ""
		}
		if sub[2] != "" && v == nil {
			ferr = fmt.Errorf("catalog: the DDL field %q is NULL, so it has no %s form", sub[1], sub[2])
			return ""
		}
		switch sub[2] {
		case "ident":
			return QuoteIdent(text(v))
		case "literal":
			return QuoteLiteral(text(v))
		}
		return text(v)
	})
	return out, ferr
}

// fieldLookup finds a field in the list values of a group, the parts of
// the clause, the current row, the object row and the parameters, in this
// order.
func fieldLookup(c clause, row, objRow Row, params Params, extra map[string]string) lookup {
	var get lookup
	get = func(name string) (interface{}, error) {
		if v, ok := extra[name]; ok {
			return v, nil
		}
		if p, ok := c.Parts[name]; ok {
			ok, err := passes(p.If, p.IfSet, get)
			if err != nil {
				return nil, err
			}
			t := p.Else
			if ok {
				t = p.Then
			}
			return format(t, get)
		}
		if v, ok := row[name]; ok {
			return v, nil
		}
		if v, ok := objRow[name]; ok {
			return v, nil
		}
		if v, ok := params[name]; ok {
			return v, nil
		}
		return nil, fmt.Errorf("catalog: the DDL field %q is not in the row, the object row or the parameters", name)
	}
	return get
}

// DDL returns the statements that make the object again, in order, each
// with its terminator. object is an object name of the file: "table",
// "view", "procedure", "synonym" or "sequence". An object that does not
// exist is an error that wraps ErrNotFound, never empty DDL.
func (c *Catalog) DDL(ctx context.Context, object string, params Params) ([]string, error) {
	obj, err := c.file.object(object, c.version)
	if err != nil {
		return nil, err
	}
	defs := map[string]bool{}
	for _, p := range obj.Params {
		defs[p.Name] = true
	}
	for name := range params {
		if !defs[name] {
			return nil, fmt.Errorf("catalog: the DDL object %q has no parameter %q", object, name)
		}
	}
	// Read the object row first, then the other sources in the order of
	// their names: the same queries in the same order on each run.
	names := make([]string, 0, len(obj.Sources))
	for name := range obj.Sources {
		if name != obj.ObjectSource {
			names = append(names, name)
		}
	}
	sort.Strings(names)
	names = append([]string{obj.ObjectSource}, names...)
	rows := map[string][]Row{}
	for _, name := range names {
		q, err := c.file.query(obj.Sources[name], c.version)
		if err != nil {
			return nil, err
		}
		sub := Params{}
		for _, p := range q.Params {
			if v, ok := params[p.Name]; ok {
				sub[p.Name] = v
			}
		}
		got, err := c.run(ctx, q, sub, false)
		if err != nil {
			return nil, fmt.Errorf("catalog: DDL of the %s %s: %w", object, describe(params), err)
		}
		rows[name] = got
	}
	found := rows[obj.ObjectSource]
	if len(found) != 1 {
		// Two object rows must not give the DDL of one of them.
		return nil, fmt.Errorf("catalog: DDL of the %s %s: %d object rows, not 1", object, describe(params), len(found))
	}
	objRow := found[0]
	for _, g := range obj.Guards {
		v := objRow[g.Field]
		bad := g.Set && !isSet(v)
		if g.In != nil {
			in := false
			for _, want := range *g.In {
				if v != nil && text(v) == fmt.Sprint(want) {
					in = true
				}
			}
			bad = bad || !in
		}
		if bad {
			return nil, fmt.Errorf("catalog: DDL of the %s %s: %s is %q: %s", object, describe(params), g.Field, text(v), g.Reason)
		}
	}
	var statements []string
	current := -1
	for _, cname := range obj.ClauseOrder {
		cl := obj.Clauses[cname]
		src := []Row{objRow}
		if cl.Source != "" {
			src = rows[cl.Source]
		}
		var kept []Row
		for _, r := range src {
			// The test of a clause reads the row only; a field that the
			// row does not have is NULL.
			ok, _ := passes(cl.If, cl.IfSet, func(name string) (interface{}, error) { return r[name], nil })
			if ok {
				kept = append(kept, r)
			}
		}
		var items []string
		if cl.GroupBy != "" {
			var order []string
			groups := map[string][]Row{}
			for _, r := range kept {
				key := "*"
				if cl.GroupBy != "*" {
					key = "v" + text(r[cl.GroupBy])
					if r[cl.GroupBy] == nil {
						key = "null"
					}
				}
				if _, ok := groups[key]; !ok {
					order = append(order, key)
				}
				groups[key] = append(groups[key], r)
			}
			for _, key := range order {
				grp := groups[key]
				extra := map[string]string{}
				for listName, field := range cl.Lists {
					idents := make([]string, len(grp))
					for i, r := range grp {
						v, ok := r[field]
						if !ok || v == nil {
							return nil, fmt.Errorf("catalog: DDL of the %s %s: clause %q: a row has no %q", object, describe(params), cname, field)
						}
						idents[i] = QuoteIdent(text(v))
					}
					extra[listName] = strings.Join(idents, ", ")
				}
				item, err := format(cl.Template, fieldLookup(cl, grp[0], objRow, params, extra))
				if err != nil {
					return nil, err
				}
				items = append(items, item)
			}
		} else {
			for _, r := range kept {
				item, err := format(cl.Template, fieldLookup(cl, r, objRow, params, nil))
				if err != nil {
					return nil, err
				}
				items = append(items, item)
			}
		}
		var out string
		switch {
		case len(items) > 0:
			if cl.Source != "" && cl.NewStatement {
				for _, t := range items {
					statements = append(statements, cl.Prefix+t+cl.Suffix)
				}
				current = -1
				continue
			}
			out = cl.Prefix + strings.Join(items, cl.Separator) + cl.Suffix
		case cl.Source != "" && cl.IfEmpty != nil:
			out = *cl.IfEmpty
		default:
			continue
		}
		if cl.NewStatement || current < 0 {
			statements = append(statements, out)
			current = len(statements) - 1
		} else {
			statements[current] += out
		}
	}
	if len(statements) == 0 {
		return nil, fmt.Errorf("catalog: DDL of the %s %s: the rule gave no statement", object, describe(params))
	}
	for i, s := range statements {
		if !strings.HasSuffix(strings.TrimRight(s, " \t\r\n\v\f"), c.file.terminator) {
			statements[i] = strings.TrimRight(s, "\n") + c.file.terminator
		}
	}
	return statements, nil
}

// describe is the text of the parameters for an error, in the order of
// the names.
func describe(params Params) string {
	names := make([]string, 0, len(params))
	for name := range params {
		names = append(names, name)
	}
	sort.Strings(names)
	parts := make([]string, len(names))
	for i, name := range names {
		parts[i] = fmt.Sprintf("%s=%q", name, text(params[name]))
	}
	return "(" + strings.Join(parts, ", ") + ")"
}
