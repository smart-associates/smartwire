package catalog

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Names (contract section 5.1). A caller writes a name as an SQL statement
// reads it: a plain name folds to the identifier_case of the server (on
// the default NPS, admin finds ADMIN) and a name in double quotes keeps its
// case ("" is one quote). The rows of the section identifier_folds of the
// file say which fold goes with which identifier_case. The code holds no
// list of cases.

// schemaCheck is ddl.export.schema_check: the list query that proves that
// the schema of an export exists.
type schemaCheck struct {
	ListQuery  string                 `json:"list_query"`
	ListArgs   map[string]string      `json:"list_args"`
	ListValues map[string]interface{} `json:"list_values"`
	MatchField string                 `json:"match_field"`
}

type foldRow struct {
	ruleRow
	IdentifierCase string `json:"identifier_case"`
	Fold           string `json:"fold"`
}

// foldSpec is the section identifier_folds of the file.
type foldSpec struct {
	Query         string     `json:"query"`
	NameParams    []string   `json:"name_params"`
	PatternParams []string   `json:"pattern_params"`
	Rows          []*foldRow `json:"rows"`
}

// folds are the functions that the "fold" column of a row can name. They
// work on one character at a time (see foldEach).
var folds = map[string]func(rune) rune{"upper": unicode.ToUpper, "lower": unicode.ToLower}

func (f *File) checkFolds(queries map[string]bool) error {
	s := f.folds
	if s == nil {
		return nil
	}
	if !queries[s.Query] {
		return fmt.Errorf("catalog: identifier_folds.query names the query %q, which the file does not have", s.Query)
	}
	for i, r := range s.Rows {
		where := fmt.Sprintf("identifier_folds row %d (%q)", i, r.IdentifierCase)
		if err := checkRule(where, r.ruleRow, nil); err != nil {
			return err
		}
		if _, ok := folds[r.Fold]; !ok {
			return fmt.Errorf("catalog: %s: the fold %q is unknown", where, r.Fold)
		}
	}
	return nil
}

// foldRow returns the first active row of identifier_folds in rule_order
// for the identifier_case of the server. An unknown case is an error:
// never a guess.
func (f *File) foldRowFor(identifierCase string) (*foldRow, error) {
	if f.folds == nil {
		return nil, errors.New("catalog: the file has no identifier_folds section")
	}
	var rows []*foldRow
	for _, r := range f.folds.Rows {
		if *r.IsActive && r.IdentifierCase == identifierCase {
			rows = append(rows, r)
		}
	}
	if len(rows) == 0 {
		return nil, fmt.Errorf("catalog: no active identifier_folds row for identifier_case %q", identifierCase)
	}
	sort.SliceStable(rows, func(i, j int) bool { return *rows[i].RuleOrder < *rows[j].RuleOrder })
	return rows[0], nil
}

// foldEach applies fold to each character on its own. It keeps a
// character that has no single-character form: NPS stores icx_straße as
// ICX_STRAßE, and a fold of the whole text would give ICX_STRASSE (the
// same holds for the lower case of a dotted capital I).
func foldEach(name string, fold func(rune) rune, lower bool) string {
	var b strings.Builder
	for _, r := range name {
		if multiCharForm(r, lower) {
			b.WriteRune(r)
		} else {
			b.WriteRune(fold(r))
		}
	}
	return b.String()
}

// FoldName reads a name that a caller gave to a named function. A plain
// name folds with the row of identifierCase. A name in double quotes keeps
// its case: the quotes go and a doubled quote is one quote. A name that
// starts with a double quote must end with one and hold no lone double
// quote inside (an apostrophe is a normal character). A quoted name with
// no character is an error: it names nothing.
func (f *File) FoldName(identifierCase, name string) (string, error) {
	if strings.HasPrefix(name, `"`) {
		// A quoted name needs no identifier_case.
		if len(name) < 2 || !strings.HasSuffix(name, `"`) {
			return "", fmt.Errorf("catalog: the quoted name %q is not complete: a quote inside must be doubled", name)
		}
		body := name[1 : len(name)-1]
		if strings.Contains(strings.ReplaceAll(body, `""`, ""), `"`) {
			return "", fmt.Errorf("catalog: the quoted name %q is not complete: a quote inside must be doubled", name)
		}
		if body == "" {
			return "", fmt.Errorf("catalog: the quoted name %q has no characters", name)
		}
		return strings.ReplaceAll(body, `""`, `"`), nil
	}
	if !utf8.ValidString(name) {
		return "", fmt.Errorf("catalog: the name %q is not valid UTF-8", name)
	}
	row, err := f.foldRowFor(identifierCase)
	if err != nil {
		return "", err
	}
	return foldEach(name, folds[row.Fold], row.Fold == "lower"), nil
}

// IdentifierCase returns the identifier_case of the server ("UPPERCASE"
// on both lab appliances). The Catalog reads it once and keeps it. A value
// that the file has no active fold row for is an error at once.
func (c *Catalog) IdentifierCase(ctx context.Context) (string, error) {
	c.caseMu.Lock()
	defer c.caseMu.Unlock()
	if c.identCase != "" {
		return c.identCase, nil
	}
	if c.file.folds == nil {
		return "", errors.New("catalog: the file has no identifier_folds section")
	}
	q, err := c.file.query(c.file.folds.Query, c.version)
	if err != nil {
		return "", err
	}
	rows, err := c.run(ctx, q, nil, false)
	if err != nil {
		return "", err
	}
	if len(rows) != 1 {
		return "", fmt.Errorf("catalog: the server gave %d identifier_case rows, not 1", len(rows))
	}
	value := rows[0].String("identifier_case")
	if _, err := c.file.foldRowFor(value); err != nil {
		return "", err
	}
	c.identCase = value
	return value, nil
}

// FoldName is the name rule of the named functions for one name. A fully
// quoted name sends no identifier_case query. The bulk load uses this
// function too.
func (c *Catalog) FoldName(ctx context.Context, name string) (string, error) {
	if strings.HasPrefix(name, `"`) {
		return c.file.FoldName("", name)
	}
	ic, err := c.IdentifierCase(ctx)
	if err != nil {
		return "", err
	}
	return c.file.FoldName(ic, name)
}

// foldParams returns params with each name and each LIKE pattern read by
// FoldName (the lists name_params and pattern_params of the file). A
// number, an object type, the arguments of a procedure and a parameter
// that is not there stay as they are. It does not change params.
func (c *Catalog) foldParams(ctx context.Context, params Params) (Params, error) {
	if c.file.folds == nil {
		return nil, errors.New("catalog: the file has no identifier_folds section")
	}
	named := map[string]bool{}
	for _, n := range c.file.folds.NameParams {
		named[n] = true
	}
	for _, n := range c.file.folds.PatternParams {
		named[n] = true
	}
	out := Params{}
	keys := make([]string, 0, len(params))
	for k := range params {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		v := params[k]
		if !named[k] || v == nil {
			out[k] = v
			continue
		}
		s, ok := v.(string)
		if !ok {
			return nil, fmt.Errorf("catalog: the name %q must be text, not %T", k, v)
		}
		folded, err := c.FoldName(ctx, s)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", k, err)
		}
		out[k] = folded
	}
	return out, nil
}

// named is Query for a named function: a plain name folds first.
func (c *Catalog) named(ctx context.Context, key string, params Params) ([]Row, error) {
	folded, err := c.foldParams(ctx, params)
	if err != nil {
		return nil, err
	}
	return c.Query(ctx, key, folded)
}
