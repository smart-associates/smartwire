package smartwire

// The rules of the bulk load (CATALOG-AND-LOAD.md section 7.3): the file
// bulk-load.json, a byte-equal copy of smartwire-drivers/bulk-load.json. The
// SQL text, the USING options, the type of a new column, the CSV reading of
// a value, the encoding of a column and the escaping of a value come from
// the file. The gate packaging/bulk_load.py validates the master file and
// compares every copy. The Python driver (smartwire/load.py) is the
// reference reader.

import (
	_ "embed"
	"encoding/json"
	"fmt"
	"math/big"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"unicode/utf8"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/catalog"
)

//go:embed bulk-load.json
var bulkLoadFile []byte

// loadFileVersion is the 'version' of the file layout that this reader
// knows.
const loadFileVersion = 1

// loadRow holds the selection fields of a row: rows with is_active true
// whose min_nps..max_nps range holds the server version, in rule_order.
type loadRow struct {
	RuleOrder int     `json:"rule_order"`
	IsActive  bool    `json:"is_active"`
	MinNPS    *string `json:"min_nps"`
	MaxNPS    *string `json:"max_nps"`
}

func (r loadRow) row() loadRow { return r }

type loadStatement struct {
	loadRow
	Key string `json:"key"`
	SQL string `json:"sql"`
}

type loadOption struct {
	loadRow
	Option string `json:"option"`
	Value  string `json:"value"`
}

type loadKindMerge struct {
	loadRow
	Kinds  []string `json:"kinds"`
	Result string   `json:"result"`
}

type loadLimit struct {
	Stat string       `json:"stat"`
	Min  *json.Number `json:"min"`
	Max  *json.Number `json:"max"`
}

type loadTypeRule struct {
	loadRow
	Kind     string      `json:"kind"`
	Template string      `json:"template"`
	Limits   []loadLimit `json:"limits"`
}

type loadTextRule struct {
	loadRow
	Kind    string `json:"kind"`
	Pattern string `json:"pattern"`
}

// loadTypeRow is a row of column_encodings, float_text_rules or
// value_refusals: a pattern on the column type and what it gives.
type loadTypeRow struct {
	loadRow
	FormatTypePattern string `json:"format_type_pattern"`
	Encoding          string `json:"encoding"`
	Form              string `json:"form"`
	TextPattern       string `json:"text_pattern"`
	IgnoreCase        bool   `json:"-"` // set by checkRuleKeys
	Reason            string `json:"reason"`
}

type loadEscapeRules struct {
	Delimiter         string   `json:"delimiter"`
	Escape            string   `json:"escape"`
	NullMarker        string   `json:"null_marker"`
	RecordEnd         string   `json:"record_end"`
	EscapedCharacters []string `json:"escaped_characters"`
	RefusedCharacters []string `json:"refused_characters"`
}

type loadCSVRules struct {
	Encoding       string `json:"encoding"`
	StripBOM       bool   `json:"strip_bom"`
	SkipEmptyLines bool   `json:"skip_empty_lines"`
	ConflictKind   string `json:"conflict_kind"`
}

// loadDoc is the parsed bulk-load.json.
type loadDoc struct {
	Version             *int             `json:"version"`
	Statements          []loadStatement  `json:"statements"`
	TargetRelationTypes []string         `json:"target_relation_types"`
	UsingOptions        []loadOption     `json:"using_options"`
	KindMerge           []loadKindMerge  `json:"kind_merge"`
	NullKind            string           `json:"null_kind"`
	TypeRules           []loadTypeRule   `json:"type_rules"`
	TextRules           []loadTextRule   `json:"text_rules"`
	CSVRules            *loadCSVRules    `json:"csv_rules"`
	ColumnEncodings     []loadTypeRow    `json:"column_encodings"`
	FloatTextRules      []loadTypeRow    `json:"float_text_rules"`
	ValueRefusals       []loadTypeRow    `json:"value_refusals"`
	EscapeRules         *loadEscapeRules `json:"escape_rules"`
}

// parseLoadDoc reads a bulk-load file. A damaged or newer file is an error
// at load time, never a wrong load.
func parseLoadDoc(data []byte) (*loadDoc, error) {
	var d loadDoc
	if err := json.Unmarshal(data, &d); err != nil {
		return nil, loadErr(ErrLoadRules, "bulk-load.json cannot be read: %v", err)
	}
	if d.Version == nil || *d.Version != loadFileVersion {
		return nil, loadErr(ErrLoadRules, "bulk-load.json: the file version is not supported (this driver reads version %d)", loadFileVersion)
	}
	for name, ok := range map[string]bool{
		"statements": d.Statements != nil, "using_options": d.UsingOptions != nil,
		"kind_merge": d.KindMerge != nil, "type_rules": d.TypeRules != nil,
		"text_rules": d.TextRules != nil, "column_encodings": d.ColumnEncodings != nil,
		"float_text_rules": d.FloatTextRules != nil, "value_refusals": d.ValueRefusals != nil,
		"target_relation_types": d.TargetRelationTypes != nil,
		"escape_rules":          d.EscapeRules != nil, "csv_rules": d.CSVRules != nil,
		"null_kind": d.NullKind != "",
	} {
		if !ok {
			return nil, loadErr(ErrLoadRules, "bulk-load.json: the section %q is missing", name)
		}
	}
	e := d.EscapeRules
	if len(e.Delimiter) != 1 || len(e.Escape) != 1 || e.NullMarker == "" || e.RecordEnd == "" {
		return nil, loadErr(ErrLoadRules, "bulk-load.json: escape_rules needs a one-byte delimiter and escape, a null_marker and a record_end")
	}
	for _, c := range e.EscapedCharacters {
		if len(c) != 1 {
			return nil, loadErr(ErrLoadRules, "bulk-load.json: escape_rules.escaped_characters holds %q, not one ASCII character", c)
		}
	}
	if err := checkRuleKeys(data, &d); err != nil {
		return nil, err
	}
	return &d, nil
}

// Rule keys (contract 7.5 rule 11): every key and value of the file that
// the driver reads must be one that it implements. Before, a value that the
// driver did not know was read in silence with a fixed behaviour.
var (
	knownCSVKeys     = map[string]bool{"encoding": true, "strip_bom": true, "unquoted_empty": true, "quoted_empty": true, "record_ends": true, "skip_empty_lines": true, "conflict_kind": true, "about": true}
	knownEscapeKeys  = map[string]bool{"delimiter": true, "escape": true, "null_marker": true, "record_end": true, "escaped_characters": true, "refused_characters": true, "about": true, "proof": true}
	knownEncodings   = map[string]bool{"utf-8": true, "latin9": true, "ascii": true, "binary": true}
	knownFloatForms  = map[string]bool{"positional": true, "shortest": true}
	knownStats       = map[string]bool{"min_value": true, "max_value": true, "precision": true, "scale": true, "max_chars": true, "max_bytes": true}
	knownOptionNames = map[string]bool{"maxerrors": true, "logdir": true}
)

func checkRuleKeys(data []byte, d *loadDoc) error {
	bad := func(format string, args ...any) error {
		return loadErr(ErrLoadRules, "bulk-load.json: "+format+"; this driver does not implement it", args...)
	}
	var raw struct {
		CSV     map[string]json.RawMessage   `json:"csv_rules"`
		Escape  map[string]json.RawMessage   `json:"escape_rules"`
		Types   []map[string]json.RawMessage `json:"type_rules"`
		Options []map[string]json.RawMessage `json:"using_options"`
		Refuse  []map[string]json.RawMessage `json:"value_refusals"`
	}
	if err := json.Unmarshal(data, &raw); err != nil {
		return loadErr(ErrLoadRules, "bulk-load.json cannot be read: %v", err)
	}
	for k := range raw.CSV {
		if !knownCSVKeys[k] {
			return bad("csv_rules has the key %q", k)
		}
	}
	for k, want := range map[string]string{"unquoted_empty": `"null"`, "quoted_empty": `"empty_string"`} {
		if got := string(raw.CSV[k]); got != want {
			return bad("csv_rules.%s is %s (only %s is known)", k, got, want)
		}
	}
	for k := range raw.Escape {
		if !knownEscapeKeys[k] {
			return bad("escape_rules has the key %q", k)
		}
	}
	if d.CSVRules.Encoding != "utf-8" {
		return bad("csv_rules.encoding is %q (only utf-8 is known)", d.CSVRules.Encoding)
	}
	if utf8.RuneCountInString(d.EscapeRules.Escape) != 1 {
		return bad("escape_rules.escape is not one character")
	}
	for _, r := range d.ColumnEncodings {
		if r.IsActive && !knownEncodings[r.Encoding] {
			return bad("column_encodings has the encoding %q", r.Encoding)
		}
	}
	for _, r := range d.FloatTextRules {
		if r.IsActive && !knownFloatForms[r.Form] {
			return bad("float_text_rules has the form %q", r.Form)
		}
	}
	for _, r := range d.TextRules {
		if _, ok := textChecks[r.Kind]; r.IsActive && !ok {
			return bad("text_rules has the kind %q, which cannot come from CSV text", r.Kind)
		}
	}
	isActive := func(m map[string]json.RawMessage) bool { return string(m["is_active"]) == "true" }
	for i, m := range raw.Refuse {
		if !isActive(m) {
			continue
		}
		if v := string(m["ignore_case"]); v != "true" && v != "false" {
			return bad("value_refusals.ignore_case is not true or false")
		}
		d.ValueRefusals[i].IgnoreCase = string(m["ignore_case"]) == "true"
	}
	for _, m := range raw.Types {
		if !isActive(m) {
			continue
		}
		var limits []map[string]json.RawMessage
		_ = json.Unmarshal(m["limits"], &limits)
		for _, lim := range limits {
			var stat string
			_ = json.Unmarshal(lim["stat"], &stat)
			for k := range lim {
				if k != "stat" && k != "min" && k != "max" {
					return bad("type_rules has a limit with the key %q", k)
				}
			}
			if !knownStats[stat] {
				return bad("type_rules has the limit stat %q", stat)
			}
		}
		var tmpl string
		_ = json.Unmarshal(m["template"], &tmpl)
		for _, g := range loadPlaceholderRe.FindAllStringSubmatch(tmpl, -1) {
			if !knownStats[g[1]] {
				return bad("type_rules has the template placeholder {%s}", g[1])
			}
		}
	}
	for _, m := range raw.Options {
		if !isActive(m) {
			continue
		}
		var val string
		_ = json.Unmarshal(m["value"], &val)
		for _, g := range loadPlaceholderRe.FindAllStringSubmatch(val, -1) {
			if !knownOptionNames[g[1]] {
				return bad("using_options has the placeholder {%s}", g[1])
			}
		}
	}
	return nil
}

var (
	shippedLoadOnce sync.Once
	shippedLoadDoc  *loadDoc
	shippedLoadErr  error
)

// loadDocument returns the rules of the load. A test can replace it to
// prove that a row of the file changes the behaviour.
var loadDocument = func() (*loadDoc, error) {
	shippedLoadOnce.Do(func() { shippedLoadDoc, shippedLoadErr = parseLoadDoc(bulkLoadFile) })
	return shippedLoadDoc, shippedLoadErr
}

// loadVersionCompare compares v with a bound on as many numbers as the
// bound has: the bound "7.2" holds 7.2.1.11.
func loadVersionCompare(v catalog.Version, bound string) (int, error) {
	b, err := catalog.ParseVersion(bound)
	if err != nil {
		return 0, loadErr(ErrLoadRules, "bulk-load.json: the version bound %q: %v", bound, err)
	}
	for i, n := range b {
		if i >= len(v) {
			return -1, nil
		}
		if v[i] != n {
			if v[i] < n {
				return -1, nil
			}
			return 1, nil
		}
	}
	return 0, nil
}

// activeRows returns the active rows whose version range holds v, in
// rule_order.
func activeRows[T interface{ row() loadRow }](rows []T, v catalog.Version) ([]T, error) {
	var out []T
	for _, r := range rows {
		b := r.row()
		if !b.IsActive {
			continue
		}
		if b.MinNPS != nil {
			c, err := loadVersionCompare(v, *b.MinNPS)
			if err != nil {
				return nil, err
			}
			if c < 0 {
				continue
			}
		}
		if b.MaxNPS != nil {
			c, err := loadVersionCompare(v, *b.MaxNPS)
			if err != nil {
				return nil, err
			}
			if c > 0 {
				continue
			}
		}
		out = append(out, r)
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].row().RuleOrder < out[j].row().RuleOrder })
	return out, nil
}

var loadPlaceholderRe = regexp.MustCompile(`\{([a-z_]+)\}`)

// fillPlaceholders fills each {name} of template in ONE pass: a value that
// holds "{x}" is never read again.
func fillPlaceholders(template, where string, values map[string]string) (string, error) {
	var missing string
	out := loadPlaceholderRe.ReplaceAllStringFunc(template, func(m string) string {
		name := m[1 : len(m)-1]
		v, ok := values[name]
		if !ok && missing == "" {
			missing = name
		}
		return v
	})
	if missing != "" {
		return "", loadErr(ErrLoadRules, "bulk-load.json: %s: unknown placeholder {%s}", where, missing)
	}
	return out, nil
}

// statement returns the SQL of the first active statement row with key.
func (d *loadDoc) statement(key string, v catalog.Version, values map[string]string) (string, error) {
	rows, err := activeRows(d.Statements, v)
	if err != nil {
		return "", err
	}
	for _, r := range rows {
		if r.Key == key {
			return fillPlaceholders(r.SQL, "statement "+strconv.Quote(key), values)
		}
	}
	return "", loadErr(ErrLoadRules, "bulk-load.json has no active statement %q for NPS %s", key, v)
}

// usingOptions returns the USING clause: the first active row of each
// option, with {maxerrors} and {logdir} filled.
func (d *loadDoc) usingOptions(v catalog.Version, values map[string]string) (string, error) {
	rows, err := activeRows(d.UsingOptions, v)
	if err != nil {
		return "", err
	}
	seen := map[string]bool{}
	var parts []string
	for _, r := range rows {
		if seen[r.Option] {
			continue
		}
		seen[r.Option] = true
		val, err := fillPlaceholders(r.Value, "using option "+r.Option, values)
		if err != nil {
			return "", err
		}
		parts = append(parts, r.Option+" "+val)
	}
	return strings.Join(parts, " "), nil
}

var (
	loadReMu    sync.Mutex
	loadReCache = map[string]*regexp.Regexp{}
)

// loadRegexp compiles a pattern of the file once. prefix says how it
// matches: "start" (at the start of the text, as re.match) or "full" (the
// whole text). '.' matches a newline too.
func loadRegexp(pattern, how string, ignoreCase bool) (*regexp.Regexp, error) {
	flags := "s"
	if ignoreCase {
		flags += "i"
	}
	src := `\A(?` + flags + `:` + pattern + `)`
	if how == "full" {
		src += `\z`
	}
	loadReMu.Lock()
	defer loadReMu.Unlock()
	if re, ok := loadReCache[src]; ok {
		return re, nil
	}
	re, err := regexp.Compile(src)
	if err != nil {
		return nil, loadErr(ErrLoadRules, "bulk-load.json: the pattern %q does not compile: %v", pattern, err)
	}
	loadReCache[src] = re
	return re, nil
}

// firstTypeRow returns the first active row whose format_type_pattern
// matches the start of the column type.
func firstTypeRow(rows []loadTypeRow, v catalog.Version, sqlType, what string) (loadTypeRow, error) {
	active, err := activeRows(rows, v)
	if err != nil {
		return loadTypeRow{}, err
	}
	for _, r := range active {
		re, err := loadRegexp(r.FormatTypePattern, "start", false)
		if err != nil {
			return loadTypeRow{}, err
		}
		if re.MatchString(sqlType) {
			return r, nil
		}
	}
	return loadTypeRow{}, loadErr(ErrLoadRules, "bulk-load.json has no active %s row for %q", what, sqlType)
}

// mergeKind gives the kind of a new column from the kinds of its values
// (kind_merge). conflictKind "" makes a conflict an error.
func (d *loadDoc) mergeKind(v catalog.Version, col *loadCol, conflictKind, label string) (string, error) {
	var kinds []string
	for k := range col.kinds {
		kinds = append(kinds, k)
	}
	if len(kinds) == 0 {
		return d.NullKind, nil
	}
	sort.Strings(kinds)
	rows, err := activeRows(d.KindMerge, v)
	if err != nil {
		return "", err
	}
	kind := kinds[0]
	for _, other := range kinds[1:] {
		merged := ""
		for _, r := range rows {
			if len(r.Kinds) == 2 && (r.Kinds[0] == kind && r.Kinds[1] == other || r.Kinds[0] == other && r.Kinds[1] == kind) {
				merged = r.Result
				break
			}
		}
		if merged == "" {
			if conflictKind == "" {
				return "", loadErr(ErrLoadArgument, "%s: column %s holds %s and %s values; give its type in Columns", label, col.name, kind, other)
			}
			return conflictKind, nil
		}
		kind = merged
	}
	return kind, nil
}

// typeFor gives the SQL type of a new column of a kind: the first active
// type rule of the kind whose limits all hold.
func (d *loadDoc) typeFor(v catalog.Version, col *loadCol, kind, label string) (string, error) {
	stats := col.stats()
	rows, err := activeRows(d.TypeRules, v)
	if err != nil {
		return "", err
	}
	for _, r := range rows {
		if r.Kind != kind {
			continue
		}
		ok := true
		for _, lim := range r.Limits {
			val := stats[lim.Stat]
			if val == nil {
				ok = false
				break
			}
			if lim.Min != nil && val.Cmp(jsonInt(*lim.Min)) < 0 || lim.Max != nil && val.Cmp(jsonInt(*lim.Max)) > 0 {
				ok = false
				break
			}
		}
		if !ok {
			continue
		}
		values := map[string]string{}
		for k, n := range stats {
			if n != nil {
				values[k] = n.String()
			}
		}
		return fillPlaceholders(r.Template, "type rule "+r.Kind, values)
	}
	var parts []string
	for _, k := range sortedKeys(stats) {
		s := "None"
		if stats[k] != nil {
			s = stats[k].String()
		}
		parts = append(parts, k+"="+s)
	}
	return "", loadErr(ErrLoadRules, "%s: no type rule of bulk-load.json fits the %s values of column %s (%s); give its type in Columns", label, kind, col.name, strings.Join(parts, ", "))
}

// jsonInt reads a limit of the file. A limit that is no integer holds no
// value (an impossible bound), so the rule does not fire.
func jsonInt(n json.Number) *big.Int {
	b, ok := new(big.Int).SetString(n.String(), 10)
	if !ok {
		f, err := strconv.ParseFloat(n.String(), 64)
		if err != nil {
			return big.NewInt(0)
		}
		b, _ = new(big.Float).SetFloat64(f).Int(nil)
	}
	return b
}

func sortedKeys(m map[string]*big.Int) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

// textRules reads a CSV value of a new column as a kind: the first active
// rule whose pattern matches the whole value AND whose kind converts it.
type textRules struct {
	res   []*regexp.Regexp
	kinds []string
}

func (d *loadDoc) textRules(v catalog.Version) (*textRules, error) {
	rows, err := activeRows(d.TextRules, v)
	if err != nil {
		return nil, err
	}
	t := &textRules{}
	for _, r := range rows {
		if _, ok := textChecks[r.Kind]; !ok {
			return nil, loadErr(ErrLoadRules, "bulk-load.json: text_rules: the kind %q cannot come from CSV text", r.Kind)
		}
		re, err := loadRegexp(r.Pattern, "full", false)
		if err != nil {
			return nil, err
		}
		t.res = append(t.res, re)
		t.kinds = append(t.kinds, r.Kind)
	}
	return t, nil
}

func (t *textRules) kind(text string) (string, error) {
	for i, re := range t.res {
		if re.MatchString(text) && textChecks[t.kinds[i]](text) {
			return t.kinds[i], nil
		}
	}
	return "", loadErr(ErrLoadRules, "bulk-load.json: text_rules: no rule reads a value of %d characters", utf8.RuneCountInString(text))
}

// textChecks: after a text rule matches, the value must also convert to
// its kind; otherwise the next rule is tried ("2024-13-45" is text).
var textChecks = map[string]func(string) bool{
	kindInteger: func(s string) bool { _, ok := new(big.Int).SetString(strings.TrimPrefix(s, "+"), 10); return ok },
	kindDecimal: func(s string) bool { _, _, _, err := parseDecimalText(s); return err == nil },
	kindFloat: func(s string) bool {
		_, err := strconv.ParseFloat(s, 64)
		return err == nil || err.(*strconv.NumError).Err == strconv.ErrRange
	},
	kindBoolean:   func(s string) bool { return s == "1" || s == "0" },
	kindDate:      func(s string) bool { _, err := parseLoadTime("2006-01-02", s); return err == nil },
	kindTimestamp: func(s string) bool { _, err := parseLoadTime("2006-01-02 15:04:05", s); return err == nil },
	kindTime:      func(s string) bool { _, err := parseLoadTime("15:04:05", s); return err == nil },
	kindText:      func(string) bool { return true },
}

// loadWriter escapes and encodes the fields of one record (escape_rules).
type loadWriter struct {
	null, delim, end []byte
	escape           byte
	escaped          [256]bool
	refused          []string
}

func newLoadWriter(e *loadEscapeRules) *loadWriter {
	w := &loadWriter{null: []byte(e.NullMarker), delim: []byte(e.Delimiter), end: []byte(e.RecordEnd), escape: e.Escape[0], refused: e.RefusedCharacters}
	for _, c := range e.EscapedCharacters {
		w.escaped[c[0]] = true
	}
	return w
}

// escapeBytes puts the escape byte before each escaped byte, in one pass.
// Every escaped character is ASCII, so a byte of a multi-byte UTF-8 or a
// LATIN9 character never matches.
func (w *loadWriter) escapeBytes(dst, b []byte) []byte {
	for _, c := range b {
		if w.escaped[c] {
			dst = append(dst, w.escape)
		}
		dst = append(dst, c)
	}
	return dst
}

// field appends the bytes of one field to dst. value is nil (NULL), a
// string or []byte. The error says why the value cannot load.
func (w *loadWriter) field(dst []byte, col *loadCol, value any) ([]byte, error) {
	if value == nil {
		return append(dst, w.null...), nil
	}
	if col.encoding == "binary" {
		b, ok := value.([]byte)
		if !ok {
			return nil, fmt.Errorf("the column type %s takes bytes, not text", col.sqlType)
		}
		for _, c := range w.refused {
			// The refused characters are bytes of their Latin-1 code point.
			if r := []rune(c); len(r) == 1 && r[0] < 0x100 && strings.IndexByte(string(b), byte(r[0])) >= 0 {
				return nil, fmt.Errorf("the byte 0x%02x cannot load (the server refuses it)", r[0])
			}
		}
		return w.escapeBytes(dst, b), nil
	}
	s, ok := value.(string)
	if !ok {
		return nil, fmt.Errorf("bytes cannot load into the column type %s", col.sqlType)
	}
	for _, c := range w.refused {
		if strings.Contains(s, c) {
			return nil, fmt.Errorf("the character U+%04X cannot load (the server refuses it)", []rune(c)[0])
		}
	}
	for _, r := range col.refusals {
		if r.re.MatchString(s) {
			return nil, fmt.Errorf("the value cannot load into %s: %s", col.sqlType, r.reason)
		}
	}
	var enc []byte
	switch col.encoding {
	case "utf-8":
		enc = []byte(s)
	case "latin9":
		b, bad, ok := encodeLatin9(s)
		if !ok {
			// Never replace a character: the caller must see the value.
			return nil, fmt.Errorf("LATIN9 cannot hold the character %s", describeChar(s, bad))
		}
		enc = b
	case "ascii":
		for _, r := range s {
			if r >= 0x80 {
				return nil, fmt.Errorf("ASCII cannot hold the character %s", describeChar(s, r))
			}
		}
		enc = []byte(s)
	default:
		return nil, loadErr(ErrLoadRules, "bulk-load.json: the encoding %q is unknown", col.encoding)
	}
	return w.escapeBytes(dst, enc), nil
}

// describeChar names a character of a value by its code point and its
// position. EXCEPTION PRIVACY (review of jdbc #1117): the text of the
// value stays out of the message.
func describeChar(s string, r rune) string {
	pos := 0
	for _, c := range s {
		pos++
		if c == r {
			break
		}
	}
	return fmt.Sprintf("U+%04X at character %d of the value", r, pos)
}

// latin9Special are the eight LATIN9 (ISO 8859-15) bytes that differ from
// Latin-1, as decodeLatin9 reads them.
var latin9Special = map[rune]byte{'€': 0xA4, 'Š': 0xA6, 'š': 0xA8, 'Ž': 0xB4, 'ž': 0xB8, 'Œ': 0xBC, 'œ': 0xBD, 'Ÿ': 0xBE}

// encodeLatin9 converts s to LATIN9 bytes. ok is false when a character
// has no LATIN9 byte; bad is that character.
func encodeLatin9(s string) (out []byte, bad rune, ok bool) {
	out = make([]byte, 0, len(s))
	for _, r := range s {
		if b, special := latin9Special[r]; special {
			out = append(out, b)
			continue
		}
		if r >= 0x100 {
			return nil, r, false
		}
		switch r {
		case 0xA4, 0xA6, 0xA8, 0xB4, 0xB8, 0xBC, 0xBD, 0xBE:
			// The Latin-1 characters of these bytes are not in LATIN9.
			return nil, r, false
		}
		out = append(out, byte(r))
	}
	return out, 0, true
}
