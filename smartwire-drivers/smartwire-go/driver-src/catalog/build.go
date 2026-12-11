package catalog

import (
	"encoding/json"
	"fmt"
	"math"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

// Params holds the parameters of a query or a DDL object, by the names
// that the file gives. A name is the name as NPS stores it: an unquoted
// name is upper case, and a quoted name keeps its case. Do not fold the
// case and do not add quotes. A parameter that is absent or nil takes its
// default.
type Params map[string]interface{}

// QuoteIdent returns name as a quoted SQL identifier. A double quote in
// the name is doubled.
func QuoteIdent(name string) string {
	return `"` + strings.ReplaceAll(name, `"`, `""`) + `"`
}

// QuoteLiteral returns text as an SQL string literal. A single quote in
// the text is doubled. NPS reads a backslash in a literal as itself.
func QuoteLiteral(text string) string {
	return "'" + strings.ReplaceAll(text, "'", "''") + "'"
}

// sqlPlaceholderRe finds {FROM}, {FROM:_v_view} and {IDENT:name} in ONE
// pass. A value that one placeholder put in is never scanned again, so a
// database with the name "{IDENT:schema}" stays inside its quotes.
var sqlPlaceholderRe = regexp.MustCompile(`\{FROM(?::(_v_[a-z0-9_]+))?\}|\{IDENT:([a-z_][a-z0-9_]*)\}`)

// build returns the SQL of the row with {FROM} and {IDENT:x} filled and
// each :name replaced by "?", and the values of the "?" in order. The
// driver puts each value in as a safe literal. useXdb selects the
// cross-database view of the row.
func (q *queryRow) build(params Params, useXdb bool) (string, []interface{}, error) {
	defs := map[string]param{}
	for _, p := range q.Params {
		defs[p.Name] = p
	}
	var unknown []string
	for name := range params {
		if _, ok := defs[name]; !ok {
			unknown = append(unknown, name)
		}
	}
	if len(unknown) > 0 {
		sort.Strings(unknown)
		return "", nil, fmt.Errorf("catalog: the query %q has no parameter %s", q.Key, strings.Join(unknown, ", "))
	}
	values := map[string]interface{}{}
	for _, p := range q.Params {
		// nil means "not given". A NULL bind would give "schema LIKE NULL":
		// zero rows, which reads as "no tables".
		v := params[p.Name]
		if v == nil {
			v = p.Default
		}
		if v == nil {
			if p.Required {
				return "", nil, fmt.Errorf("catalog: the query %q needs the parameter %q", q.Key, p.Name)
			}
			values[p.Name] = nil
			continue
		}
		switch p.Kind {
		case "int":
			n, err := toInt64(v)
			if err != nil {
				return "", nil, fmt.Errorf("catalog: the query %q: the parameter %q must be an integer: %v", q.Key, p.Name, err)
			}
			values[p.Name] = n
		default:
			s, ok := v.(string)
			if !ok {
				return "", nil, fmt.Errorf("catalog: the query %q: the parameter %q must be a string, not %T", q.Key, p.Name, v)
			}
			if p.Kind == "identifier" && s == "" {
				// An empty database name must not mean "the current
				// database" in silence.
				return "", nil, fmt.Errorf("catalog: the query %q: the identifier %q is empty", q.Key, p.Name)
			}
			if strings.ContainsRune(s, 0) {
				// The wire message ends at the first NUL byte, so the
				// server would run a prefix of the statement.
				return "", nil, fmt.Errorf("catalog: the query %q: the parameter %q holds a NUL byte", q.Key, p.Name)
			}
			values[p.Name] = s
		}
	}
	var ferr error
	sql := sqlPlaceholderRe.ReplaceAllStringFunc(q.SQL, func(m string) string {
		sub := sqlPlaceholderRe.FindStringSubmatch(m)
		if sub[2] == "" { // {FROM} or {FROM:_v_view}
			view := sub[1]
			if view == "" {
				switch {
				case useXdb && q.XdbView != nil:
					view = *q.XdbView
				case q.View != nil:
					view = *q.View
				default:
					ferr = fmt.Errorf("catalog: the query %q uses {FROM} but has no view", q.Key)
					return ""
				}
			}
			if db, _ := values["database"].(string); db != "" && !useXdb {
				return QuoteIdent(db) + ".." + view
			}
			return view
		}
		v, ok := values[sub[2]].(string)
		if !ok {
			ferr = fmt.Errorf("catalog: the query %q needs the identifier %q", q.Key, sub[2])
			return ""
		}
		return QuoteIdent(v)
	})
	if ferr != nil {
		return "", nil, ferr
	}
	var out strings.Builder
	var ordered []interface{}
	last := 0
	for _, np := range namedParams(sql) {
		if _, ok := defs[np.name]; !ok {
			return "", nil, fmt.Errorf("catalog: the query %q uses :%s, which is not in its params", q.Key, np.name)
		}
		if defs[np.name].Kind == "identifier" {
			return "", nil, fmt.Errorf("catalog: the query %q binds the identifier %q as a value", q.Key, np.name)
		}
		out.WriteString(sql[last:np.start])
		out.WriteString("?")
		ordered = append(ordered, values[np.name])
		last = np.end
	}
	out.WriteString(sql[last:])
	return out.String(), ordered, nil
}

type namedParam struct {
	start, end int
	name       string
}

func isNameStart(c byte) bool {
	return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

// namedParams finds each :name outside literals, quoted names and ::
// casts.
func namedParams(sql string) []namedParam {
	var out []namedParam
	n := len(sql)
	for i := 0; i < n; {
		ch := sql[i]
		if ch == '\'' || ch == '"' {
			j := i + 1
			for j < n {
				if sql[j] == ch {
					if j+1 < n && sql[j+1] == ch { // '' or "" inside the text
						j += 2
						continue
					}
					break
				}
				j++
			}
			i = j + 1
			continue
		}
		if ch == ':' {
			if i+1 < n && sql[i+1] == ':' { // a cast such as '0'::NUMERIC
				i += 2
				continue
			}
			j := i + 1
			if j < n && isNameStart(sql[j]) {
				for j < n && (isNameStart(sql[j]) || (sql[j] >= '0' && sql[j] <= '9')) {
					j++
				}
				out = append(out, namedParam{i, j, sql[i+1 : j]})
				i = j
				continue
			}
		}
		i++
	}
	return out
}

func toInt64(v interface{}) (int64, error) {
	switch n := v.(type) {
	case int:
		return int64(n), nil
	case int8:
		return int64(n), nil
	case int16:
		return int64(n), nil
	case int32:
		return int64(n), nil
	case int64:
		return n, nil
	case uint8:
		return int64(n), nil
	case uint16:
		return int64(n), nil
	case uint32:
		return int64(n), nil
	case uint:
		if uint64(n) > math.MaxInt64 {
			return 0, fmt.Errorf("%d is too large", n)
		}
		return int64(n), nil
	case uint64:
		if n > math.MaxInt64 {
			return 0, fmt.Errorf("%d is too large", n)
		}
		return int64(n), nil
	case json.Number:
		return strconv.ParseInt(n.String(), 10, 64)
	case string:
		return strconv.ParseInt(n, 10, 64)
	}
	return 0, fmt.Errorf("%T is not an integer", v)
}
