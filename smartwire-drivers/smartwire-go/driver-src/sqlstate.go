package smartwire

import (
	_ "embed"
	"encoding/json"
	"fmt"
	"sort"
	"strings"
)

// (#817) The SQLSTATE of a server error.
//
// NPS sends no SQLSTATE in its error frame: the frame is only the text
// "ERROR:  ...". The rows of error-rules.json map the text to a code. The
// file is a copy of the sync Python driver's table (#337), so both drivers
// give the same code; a test fails when the two copies differ. The first
// active row in rule_order whose match is a case-insensitive substring of the
// text wins. A text that no row matches has no code: the driver never guesses.

//go:embed error-rules.json
var errorRulesJSON []byte

type errorRule struct {
	order    int
	needle   string
	sqlstate string
}

// serverErrorRules are the active rows in rule_order. A broken file is a build
// defect that a test catches; at run time it panics at start-up instead of
// giving every error "no code" in silence.
var serverErrorRules = mustParseErrorRules(errorRulesJSON)

func mustParseErrorRules(src []byte) []errorRule {
	rules, err := parseErrorRules(src)
	if err != nil {
		panic("smartwire: error-rules.json is invalid: " + err.Error())
	}
	return rules
}

func parseErrorRules(src []byte) ([]errorRule, error) {
	var doc struct {
		Rules []struct {
			RuleOrder *int    `json:"rule_order"`
			IsActive  *bool   `json:"is_active"`
			Match     string  `json:"match"`
			SQLState  *string `json:"sqlstate"`
		} `json:"rules"`
	}
	if err := json.Unmarshal(src, &doc); err != nil {
		return nil, err
	}
	if len(doc.Rules) == 0 {
		return nil, fmt.Errorf("no rules")
	}
	var out []errorRule
	for i, r := range doc.Rules {
		if r.RuleOrder == nil || r.IsActive == nil || r.SQLState == nil || r.Match == "" {
			return nil, fmt.Errorf("rule %d: rule_order, is_active, match and sqlstate are required", i)
		}
		if len(*r.SQLState) != 5 {
			return nil, fmt.Errorf("rule %d: sqlstate %q is not 5 characters", *r.RuleOrder, *r.SQLState)
		}
		if *r.IsActive {
			out = append(out, errorRule{*r.RuleOrder, strings.ToLower(r.Match), *r.SQLState})
		}
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].order < out[j].order })
	return out, nil
}

// sqlStateForText returns the SQLSTATE for a server error text, or "" when no
// rule matches.
func sqlStateForText(text string) string {
	return sqlStateFor(text, serverErrorRules)
}

func sqlStateFor(text string, rules []errorRule) string {
	low := strings.ToLower(text)
	for _, r := range rules {
		if strings.Contains(low, r.needle) {
			return r.sqlstate
		}
	}
	return ""
}

// newServerError is the error for a server 'E' frame. The text stays exactly
// as the server sent it (raw), so Error() is unchanged; the code is a
// separate field. Before #817 the error was errors.New(text), so a caller
// had to parse English.
func newServerError(text string) *Error {
	return &Error{Severity: "ERROR", Code: ErrorCode(sqlStateForText(text)), Message: text, raw: text, hasRaw: true}
}

// SQLState returns the five-character SQLSTATE of the error, or "" when
// there is none. For a server error it comes from error-rules.json (#817).
func (err *Error) SQLState() string {
	return string(err.Code)
}
