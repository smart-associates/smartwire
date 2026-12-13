package catalog

import (
	"bytes"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
)

// catalog-queries.json is a byte-equal copy of
// smartwire-drivers/catalog-queries.json (#943). The repository gate
// packaging/tests/test_catalog_queries_943.py fails when the copy differs.
// The file holds every catalog query and every DDL rule as data. This
// package holds no catalog SQL: a query or a DDL change is a change of the
// file.
//
//go:embed catalog-queries.json
var shippedFile []byte

// File is a parsed catalog-queries.json. Load makes one from other bytes,
// for a site that must change a query before the next release.
type File struct {
	queries    []*queryRow
	objects    []*ddlObject
	export     []*exportRow
	check      *schemaCheck
	folds      *foldSpec
	terminator string
}

type param struct {
	Name     string      `json:"name"`
	Kind     string      `json:"kind"`
	Required bool        `json:"required"`
	Default  interface{} `json:"default"`
}

type ruleRow struct {
	RuleOrder *int    `json:"rule_order"`
	IsActive  *bool   `json:"is_active"`
	MinNPS    *string `json:"min_nps"`
	MaxNPS    *string `json:"max_nps"`
}

type queryRow struct {
	ruleRow
	Key        string   `json:"key"`
	View       *string  `json:"view"`
	XdbView    *string  `json:"xdb_view"`
	EmptyMeans string   `json:"empty_means"`
	SQL        string   `json:"sql"`
	Params     []param  `json:"params"`
	Columns    []string `json:"columns"`
}

type part struct {
	If    string `json:"if"`
	IfSet string `json:"if_set"`
	Then  string `json:"then"`
	Else  string `json:"else"`
}

type clause struct {
	Source       string            `json:"source"`
	If           string            `json:"if"`
	IfSet        string            `json:"if_set"`
	GroupBy      string            `json:"group_by"`
	Lists        map[string]string `json:"lists"`
	NewStatement bool              `json:"new_statement"`
	Prefix       string            `json:"prefix"`
	Template     string            `json:"template"`
	Separator    string            `json:"separator"`
	Suffix       string            `json:"suffix"`
	IfEmpty      *string           `json:"if_empty"`
	Parts        map[string]part   `json:"parts"`
}

type guard struct {
	Field  string         `json:"field"`
	In     *[]interface{} `json:"in"`
	Set    bool           `json:"set"`
	Reason string         `json:"reason"`
}

type ddlObject struct {
	ruleRow
	Object       string            `json:"object"`
	Params       []param           `json:"params"`
	Sources      map[string]string `json:"sources"`
	ObjectSource string            `json:"object_source"`
	Guards       []guard           `json:"guards"`
	ClauseOrder  []string          `json:"clause_order"`
	Clauses      map[string]clause `json:"clauses"`
}

// exportRow is one row of ddl.export.order: which objects of a schema a
// DDL export lists, with which query, and in which order.
type exportRow struct {
	ruleRow
	Object     string                 `json:"object"`
	ListQuery  string                 `json:"list_query"`
	ListArgs   map[string]string      `json:"list_args"`
	ListValues map[string]interface{} `json:"list_values"`
	DDLParams  map[string]string      `json:"ddl_params"`
	SortField  string                 `json:"sort_field"`
}

var paramKinds = map[string]bool{"value": true, "like": true, "int": true, "identifier": true}

var versionRe = regexp.MustCompile(`^\d+(\.\d+)*$`)

// Load parses and checks the bytes of a catalog-queries.json file. An
// error names the row. A file that fails a check gives no File: a reader
// must not run a part of a broken file.
func Load(data []byte) (*File, error) {
	var doc struct {
		Queries []*queryRow `json:"queries"`
		DDL     *struct {
			Terminator *string      `json:"statement_terminator"`
			Objects    []*ddlObject `json:"objects"`
			Export     *struct {
				Order       []*exportRow `json:"order"`
				SchemaCheck *schemaCheck `json:"schema_check"`
			} `json:"export"`
		} `json:"ddl"`
		Folds *foldSpec `json:"identifier_folds"`
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.UseNumber()
	if err := dec.Decode(&doc); err != nil {
		return nil, fmt.Errorf("catalog: catalog-queries.json is not valid JSON: %w", err)
	}
	if len(doc.Queries) == 0 || doc.DDL == nil || doc.DDL.Terminator == nil {
		return nil, errors.New("catalog: catalog-queries.json needs 'queries', 'ddl' and 'ddl.statement_terminator'")
	}
	f := &File{queries: doc.Queries, objects: doc.DDL.Objects, terminator: *doc.DDL.Terminator, folds: doc.Folds}
	if doc.DDL.Export != nil {
		f.export = doc.DDL.Export.Order
		f.check = doc.DDL.Export.SchemaCheck
	}
	keys := map[string]bool{}
	for i, q := range f.queries {
		where := fmt.Sprintf("query %d (%q)", i, q.Key)
		if q.Key == "" || q.SQL == "" {
			return nil, fmt.Errorf("catalog: %s: key and sql are required", where)
		}
		if err := checkRule(where, q.ruleRow, q.Params); err != nil {
			return nil, err
		}
		if q.EmptyMeans != "not_found" && q.EmptyMeans != "empty" {
			return nil, fmt.Errorf("catalog: %s: empty_means must be 'not_found' or 'empty'", where)
		}
		if len(q.Columns) == 0 {
			return nil, fmt.Errorf("catalog: %s: columns is required", where)
		}
		keys[q.Key] = true
	}
	for i, o := range f.objects {
		where := fmt.Sprintf("DDL object %d (%q)", i, o.Object)
		if o.Object == "" {
			return nil, fmt.Errorf("catalog: %s: object is required", where)
		}
		if err := checkRule(where, o.ruleRow, o.Params); err != nil {
			return nil, err
		}
		if _, ok := o.Sources[o.ObjectSource]; !ok {
			return nil, fmt.Errorf("catalog: %s: object_source %q is not in sources", where, o.ObjectSource)
		}
		for name, key := range o.Sources {
			if !keys[key] {
				return nil, fmt.Errorf("catalog: %s: source %q names the query %q, which the file does not have", where, name, key)
			}
		}
		for _, g := range o.Guards {
			if g.Field == "" || (g.In == nil && !g.Set) {
				return nil, fmt.Errorf("catalog: %s: a guard needs 'field' and 'in' or 'set'", where)
			}
		}
		for _, cname := range o.ClauseOrder {
			c, ok := o.Clauses[cname]
			if !ok {
				return nil, fmt.Errorf("catalog: %s: clause_order names %q, which is not in clauses", where, cname)
			}
			if c.Source != "" {
				if _, ok := o.Sources[c.Source]; !ok {
					return nil, fmt.Errorf("catalog: %s: clause %q uses the source %q, which is not in sources", where, cname, c.Source)
				}
			}
		}
	}
	names := map[string]bool{}
	for _, o := range f.objects {
		names[o.Object] = true
	}
	for i, r := range f.export {
		where := fmt.Sprintf("DDL export row %d (%q)", i, r.Object)
		if err := checkRule(where, r.ruleRow, nil); err != nil {
			return nil, err
		}
		if !names[r.Object] {
			return nil, fmt.Errorf("catalog: %s: the file has no DDL object %q", where, r.Object)
		}
		if !keys[r.ListQuery] {
			return nil, fmt.Errorf("catalog: %s: list_query names the query %q, which the file does not have", where, r.ListQuery)
		}
		if len(r.DDLParams) == 0 {
			return nil, fmt.Errorf("catalog: %s: ddl_params is required", where)
		}
		for _, arg := range r.ListArgs {
			if arg != "schema" && arg != "database" {
				return nil, fmt.Errorf("catalog: %s: list_args may name only 'schema' or 'database', not %q", where, arg)
			}
		}
	}
	if err := f.checkFolds(keys); err != nil {
		return nil, err
	}
	if c := f.check; c != nil {
		if !keys[c.ListQuery] || c.MatchField == "" {
			return nil, fmt.Errorf("catalog: ddl.export.schema_check needs a list_query of the file and a match_field")
		}
		for _, arg := range c.ListArgs {
			if arg != "schema" && arg != "database" {
				return nil, fmt.Errorf("catalog: ddl.export.schema_check: list_args may name only 'schema' or 'database', not %q", arg)
			}
		}
	}
	return f, nil
}

func checkRule(where string, r ruleRow, params []param) error {
	if r.RuleOrder == nil || r.IsActive == nil {
		return fmt.Errorf("catalog: %s: rule_order and is_active are required", where)
	}
	for _, v := range []*string{r.MinNPS, r.MaxNPS} {
		if v != nil && !versionRe.MatchString(*v) {
			return fmt.Errorf("catalog: %s: min_nps and max_nps must be null or a version such as '7.2'", where)
		}
	}
	seen := map[string]bool{}
	for _, p := range params {
		if p.Name == "" || !paramKinds[p.Kind] {
			return fmt.Errorf("catalog: %s: each param needs a name and a kind (value, like, int, identifier)", where)
		}
		if seen[p.Name] {
			return fmt.Errorf("catalog: %s: param %q is listed twice", where, p.Name)
		}
		seen[p.Name] = true
	}
	return nil
}

var (
	shippedOnce sync.Once
	shipped     *File
	shippedErr  error
)

// Shipped returns the file that the driver ships.
func Shipped() (*File, error) {
	shippedOnce.Do(func() { shipped, shippedErr = Load(shippedFile) })
	return shipped, shippedErr
}

// Version is the release of an NPS server as numbers: 11.2.1.10 is
// Version{11, 2, 1, 10}.
type Version []int

func (v Version) String() string {
	s := make([]string, len(v))
	for i, n := range v {
		s[i] = strconv.Itoa(n)
	}
	return strings.Join(s, ".")
}

var versionNumbersRe = regexp.MustCompile(`\d+(?:\.\d+)*`)

// ParseVersion reads "Release 7.2.1.11-P2 [Build 7]" or "11.2.1.10".
func ParseVersion(text string) (Version, error) {
	rest := text
	if i := strings.Index(text, "Release"); i >= 0 {
		rest = text[i+len("Release"):]
	}
	m := versionNumbersRe.FindString(rest)
	if m == "" {
		return nil, fmt.Errorf("catalog: no NPS version in %q", text)
	}
	var v Version
	for _, s := range strings.Split(m, ".") {
		n, err := strconv.Atoi(s)
		if err != nil {
			return nil, fmt.Errorf("catalog: no NPS version in %q", text)
		}
		v = append(v, n)
	}
	return v, nil
}

// compareBound compares v with a bound on as many numbers as the bound
// has: the bound "7.2" holds 7.2.1.11.
func compareBound(v Version, bound string) int {
	b, _ := ParseVersion(bound) // Load checked the form
	for i, n := range b {
		if i >= len(v) {
			return -1 // (11) is below (11, 2), as a shorter tuple in the reference reader
		}
		if v[i] != n {
			if v[i] < n {
				return -1
			}
			return 1
		}
	}
	return 0
}

func (r ruleRow) holds(v Version) bool {
	if !*r.IsActive {
		return false
	}
	if r.MinNPS != nil && compareBound(v, *r.MinNPS) < 0 {
		return false
	}
	if r.MaxNPS != nil && compareBound(v, *r.MaxNPS) > 0 {
		return false
	}
	return true
}

// query returns the first active row for the key, in rule_order, whose
// version range holds v.
func (f *File) query(key string, v Version) (*queryRow, error) {
	var rows []*queryRow
	for _, q := range f.queries {
		if q.Key == key {
			rows = append(rows, q)
		}
	}
	sort.SliceStable(rows, func(i, j int) bool { return *rows[i].RuleOrder < *rows[j].RuleOrder })
	for _, q := range rows {
		if q.holds(v) {
			return q, nil
		}
	}
	if len(rows) == 0 {
		return nil, fmt.Errorf("catalog: the file has no query %q", key)
	}
	return nil, fmt.Errorf("catalog: no active row for the query %q on NPS %s", key, v)
}

func (f *File) object(name string, v Version) (*ddlObject, error) {
	var rows []*ddlObject
	for _, o := range f.objects {
		if o.Object == name {
			rows = append(rows, o)
		}
	}
	sort.SliceStable(rows, func(i, j int) bool { return *rows[i].RuleOrder < *rows[j].RuleOrder })
	for _, o := range rows {
		if o.holds(v) {
			return o, nil
		}
	}
	if len(rows) == 0 {
		return nil, fmt.Errorf("catalog: the file has no DDL object %q", name)
	}
	return nil, fmt.Errorf("catalog: no active row for the DDL object %q on NPS %s", name, v)
}
