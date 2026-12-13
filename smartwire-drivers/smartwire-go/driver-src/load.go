package smartwire

// Bulk load for NPS: LoadRows, LoadMaps and LoadCSV (CATALOG-AND-LOAD.md
// section 7). The Python driver (smartwire/load.py) is the reference.
//
// Each load runs ONE external-table statement
// INSERT INTO t SELECT * FROM EXTERNAL '<file>' (...) USING (...) from a
// private temporary client file, through the external-table code of the
// driver (xferTable, the REMOTESOURCE handling), so the load works on NPS
// 7.2 and NPS 11.2. Every rule is data in bulk-load.json (load_rules.go).
// The only list in this file is the map from a Go value to a kind
// (loadValueKind).

import (
	"bufio"
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
	"fmt"
	"math"
	"math/big"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/catalog"
)

// The error classes of the load. Use errors.Is. A failed catalog read
// keeps its own error, and a table that does not exist with
// Create "never" wraps catalog.ErrNotFound.
var (
	// ErrLoadArgument: a wrong argument, name, row shape or target; the
	// load sent no statement that changes data.
	ErrLoadArgument = errors.New("smartwire: wrong use of the load")
	// ErrLoadValue: a value cannot load; the error names the row and the
	// column, and nothing was sent.
	ErrLoadValue = errors.New("smartwire: a value cannot load")
	// ErrLoadRules: bulk-load.json is not usable, or it has no rule for a
	// case (for example no type rule for the values of a new column).
	ErrLoadRules = errors.New("smartwire: the rules of bulk-load.json")
	// ErrLoadAnswer: the answer of the server does not prove the load (no
	// read of the file, a wrong command tag, more rows than were sent).
	ErrLoadAnswer = errors.New("smartwire: the server answer does not prove the load")
)

type loadError struct {
	kind error
	msg  string
	err  error
}

func (e *loadError) Error() string        { return e.msg }
func (e *loadError) Is(target error) bool { return target == e.kind }
func (e *loadError) Unwrap() error        { return e.err }

func loadErr(kind error, format string, args ...any) error {
	return &loadError{kind: kind, msg: fmt.Sprintf(format, args...)}
}

// BadRowsError is the error of a load whose rows the server refused. With
// MaxErrors 0 one bad row fails the load, and nothing is inserted. BadRows
// lists the rows that the server logged; Sent is the number of rows sent.
type BadRowsError struct {
	Message string
	BadRows []BadRow
	Sent    int64
	Err     error // the server error, when the statement failed
}

func (e *BadRowsError) Error() string { return e.Message }
func (e *BadRowsError) Unwrap() error { return e.Err }

// BadRow is one row that the server logged as bad. Row is the 1-based
// record of the load; Line is the CSV line of the record (0 for LoadRows).
type BadRow struct {
	Row    int64
	Line   int64
	Column string
	Type   string
	Reason string
}

// LoadResult is the result of a load. Table is "SCHEMA"."TABLE". Sent is
// the number of rows written to the file; Inserted comes from the command
// tag of the INSERT, never from the rows sent; Rejected = Sent - Inserted.
// Created is true when the load created the table.
type LoadResult struct {
	Table    string
	Sent     int64
	Inserted int64
	Rejected int64
	Created  bool
	BadRows  []BadRow
}

// LoadColumn is one column of a load: a name, and for a new table an
// optional SQL type ("" takes the type from the type rules of
// bulk-load.json; every value counts). For an existing table the types of
// the table decide.
type LoadColumn struct {
	Name string
	Type string
}

// LoadOptions are the options of LoadRows, LoadMaps and LoadCSV.
//
// Names follow the SQL identifier rules: a plain name folds to the
// identifier_case of the server (upper case on default NPS), so "orders"
// loads ORDERS; a name in double quotes (`"orders"`) keeps its case, with
// "" for a double quote inside. This holds for the table, the schema, each
// column, each key of a map row and each CSV header.
type LoadOptions struct {
	// Columns names the loaded columns (and their types for a new table).
	// nil takes the names from the map keys, the CSV header or the table.
	Columns []LoadColumn
	// Schema "" is the current schema of the session.
	Schema string
	// Create is "if_missing" (the default, also for "") or "never".
	Create string
	// MaxErrors is the number of bad rows that the load may leave out.
	// 0 (the default): one bad row fails the whole load.
	MaxErrors int
}

// CSVOptions are the options of LoadCSV.
type CSVOptions struct {
	LoadOptions
	// NoHeader: the first record is data. Then Columns gives the names,
	// or the load takes the columns of an existing table in order.
	NoHeader bool
	// Delimiter is the field separator (0: ',').
	Delimiter rune
	// Quote is the quote character (0: '"'). NoQuote: no quote character.
	Quote   rune
	NoQuote bool
}

// The kinds of bulk-load.json value_kinds.
const (
	kindInteger   = "integer"
	kindFloat     = "float"
	kindDecimal   = "decimal"
	kindBoolean   = "boolean"
	kindDate      = "date"
	kindTimestamp = "timestamp"
	kindTime      = "time"
	kindText      = "text"
	kindBytes     = "bytes"
)

// Decimal is an exact decimal number for a load (the kind decimal), in
// positional form: Decimal("12.345"), Decimal("-0.5").
type Decimal string

// Date is a calendar date for a load (the kind date).
type Date struct {
	Year  int
	Month time.Month
	Day   int
}

// TimeOfDay is a time of day with no time zone for a load (the kind time).
type TimeOfDay struct {
	Hour, Minute, Second, Microsecond int
}

var decimalTextRe = regexp.MustCompile(`\A([+-]?)([0-9]*)(?:\.([0-9]*))?\z`)

// parseDecimalText reads a positional decimal. text is the form that goes
// to the server; intDigits and scale are the statistics of the value.
func parseDecimalText(s string) (text string, intDigits, scale int, err error) {
	m := decimalTextRe.FindStringSubmatch(s)
	if m == nil || m[2] == "" && m[3] == "" {
		return "", 0, 0, errors.New("the decimal is not positional digits with an optional sign and point")
	}
	whole := strings.TrimLeft(m[2], "0")
	intDigits = len(whole)
	if whole == "" {
		whole = "0"
	}
	text = whole
	if m[1] == "-" {
		text = "-" + text
	}
	if m[3] != "" {
		text += "." + m[3]
	}
	return text, intDigits, len(m[3]), nil
}

// parseLoadTime reads the text form of a date, a timestamp or a time.
func parseLoadTime(layout, s string) (time.Time, error) {
	return time.Parse(layout, s)
}

// loadValueKind returns the kind of a Go value (bulk-load.json
// value_kinds) and the value in the form that the load uses: *big.Int,
// float64, string (decimal text), bool, time.Time, Date, TimeOfDay,
// string, []byte. A nil value gives the kind "". This is the only list of
// types of the load. A driver.Valuer gives its value.
func loadValueKind(v any) (string, any, error) {
	switch x := v.(type) {
	case nil:
		return "", nil, nil
	case bool:
		return kindBoolean, x, nil
	case int:
		return kindInteger, big.NewInt(int64(x)), nil
	case int8:
		return kindInteger, big.NewInt(int64(x)), nil
	case int16:
		return kindInteger, big.NewInt(int64(x)), nil
	case int32:
		return kindInteger, big.NewInt(int64(x)), nil
	case int64:
		return kindInteger, big.NewInt(x), nil
	case uint:
		return kindInteger, new(big.Int).SetUint64(uint64(x)), nil
	case uint8:
		return kindInteger, new(big.Int).SetUint64(uint64(x)), nil
	case uint16:
		return kindInteger, new(big.Int).SetUint64(uint64(x)), nil
	case uint32:
		return kindInteger, new(big.Int).SetUint64(uint64(x)), nil
	case uint64:
		return kindInteger, new(big.Int).SetUint64(x), nil
	case *big.Int:
		if x == nil {
			return "", nil, nil
		}
		return kindInteger, new(big.Int).Set(x), nil
	case float32:
		return kindFloat, float64(x), nil
	case float64:
		return kindFloat, x, nil
	case Decimal:
		text, _, _, err := parseDecimalText(string(x))
		if err != nil {
			return "", nil, err
		}
		return kindDecimal, text, nil
	case time.Time:
		// Review 2 of PR #1113 (NOTE 1): the location decides, never the
		// offset at the instant. A named zone such as Europe/London has
		// offset 0 in January and 3600 in July, so the same code would
		// load in winter and fail in summer. Only time.UTC and a fixed
		// zone load; time.Local and a named zone are refused in every
		// season.
		off, fixed := fixedZoneOffset(x.Location())
		if !fixed {
			return "", nil, fmt.Errorf("a time.Time in the location %q: its UTC offset changes with the date (time.Local or a named zone), so the load refuses it in every season; give t.UTC()", x.Location())
		}
		// The driver gives a TIME value as a time.Time on 0000-01-01 (GH
		// #428), and a TIMETZ value on the same date in FixedZone("",
		// -zone). That date is outside the TIMESTAMP range 1 to 9999, so the
		// shape is never a timestamp: it loads as a time of day, and a
		// SELECT of a TIME or TIMETZ column copies back with LoadRows. The
		// offset goes with it; loadText writes it into a TIMETZ column and
		// refuses an offset that is not 0 elsewhere. A TIMETZ value at +00
		// and a TIME value look the same, so a new table gets TIME. A DATE
		// of 1 January 1 BC has the same shape; NPS refuses its time text
		// in a DATE or TIMESTAMP column (a bad row).
		if x.Year() == 0 && x.Month() == time.January && x.Day() == 1 {
			if x.Nanosecond()%1000 != 0 {
				return "", nil, errors.New("a time with nanoseconds: NPS keeps microseconds")
			}
			return kindTime, zonedTimeOfDay{TimeOfDay{x.Hour(), x.Minute(), x.Second(), x.Nanosecond() / 1000}, off}, nil
		}
		return kindTimestamp, x, nil
	case Date:
		return kindDate, x, nil
	case TimeOfDay:
		return kindTime, x, nil
	case string:
		if !utf8.ValidString(x) {
			return "", nil, errors.New("the text is not valid UTF-8")
		}
		return kindText, x, nil
	case []byte:
		return kindBytes, x, nil
	case driver.Valuer:
		dv, err := x.Value()
		if err != nil {
			return "", nil, fmt.Errorf("the Value method of %T failed: %v", v, err)
		}
		if _, again := dv.(driver.Valuer); again {
			return "", nil, fmt.Errorf("the Value method of %T gave another Valuer", v)
		}
		return loadValueKind(dv)
	}
	return "", nil, fmt.Errorf("a %T value cannot load; give an integer, a float, Decimal, bool, time.Time (time.UTC or a fixed zone), Date, TimeOfDay, string, []byte or a driver.Valuer", v)
}

// zonedTimeOfDay is the time of day of a time.Time on 0000-01-01 (a TIME
// or TIMETZ value of the driver) with its UTC offset in seconds.
type zonedTimeOfDay struct {
	tod TimeOfDay
	off int
}

// zoneProbes are instants over the whole range of NPS dates, in winter and
// in summer of both hemispheres. A location with the same offset at each
// of them is a fixed zone for the load.
var zoneProbes = func() []time.Time {
	var out []time.Time
	for _, y := range []int{1, 1800, 1900, 1950, 1970, 2000, 2024, 2100, 9999} {
		out = append(out, time.Date(y, time.January, 15, 12, 0, 0, 0, time.UTC), time.Date(y, time.July, 15, 12, 0, 0, 0, time.UTC))
	}
	return out
}()

// fixedZoneOffset returns the UTC offset of loc and true when loc is
// time.UTC or has one offset at every probe (time.FixedZone, Etc/UTC).
// time.Local is never fixed: its offset depends on the client host.
func fixedZoneOffset(loc *time.Location) (int, bool) {
	if loc == time.UTC {
		return 0, true
	}
	if loc == time.Local {
		return 0, false
	}
	_, off := zoneProbes[0].In(loc).Zone()
	for _, p := range zoneProbes[1:] {
		if _, o := p.In(loc).Zone(); o != off {
			return 0, false
		}
	}
	return off, true
}

// timeTZTypeRe matches the SQL type of a TIMETZ column: TIMETZ as the
// caller writes it, TIME WITH TIME ZONE as the catalog gives it.
var timeTZTypeRe = regexp.MustCompile(`(?i)^\s*TIME(TZ|\s+WITH\s+TIME\s+ZONE)\s*$`)

// offsetText is the NPS text of a UTC offset: +HH, or +HH:MM.
func offsetText(off int) (string, error) {
	sign := "+"
	if off < 0 {
		sign, off = "-", -off
	}
	if off%60 != 0 {
		return "", errors.New("the UTC offset has seconds; NPS TIMETZ text takes hours and minutes")
	}
	h, m := off/3600, off%3600/60
	if m == 0 {
		return fmt.Sprintf("%s%02d", sign, h), nil
	}
	return fmt.Sprintf("%s%02d:%02d", sign, h, m), nil
}

// loadText returns the text form of a value of a kind (bulk-load.json
// value_kinds), or []byte for the kind bytes. The error says why the
// value cannot load.
func loadText(kind string, v any, col *loadCol) (any, error) {
	floatForm := col.floatForm
	switch kind {
	case kindBoolean:
		if v.(bool) {
			return "1", nil
		}
		return "0", nil
	case kindInteger:
		return v.(*big.Int).String(), nil
	case kindDecimal:
		return v.(string), nil
	case kindFloat:
		f := v.(float64)
		if floatForm == "positional" {
			if math.IsNaN(f) || math.IsInf(f, 0) {
				return nil, errors.New("NaN or infinity cannot load into a NUMERIC column")
			}
			return strconv.FormatFloat(f, 'f', -1, 64), nil
		}
		switch {
		case math.IsNaN(f):
			return "nan", nil
		case math.IsInf(f, 1):
			return "inf", nil
		case math.IsInf(f, -1):
			return "-inf", nil
		}
		return strconv.FormatFloat(f, 'g', -1, 64), nil
	case kindTimestamp:
		t := v.(time.Time)
		// loadValueKind let only time.UTC and a fixed zone through. The
		// driver gives DATE and TIMESTAMP values in time.FixedZone("", 0)
		// (dbosTime428, ParseTimestamp), and they must copy back. A fixed
		// zone with another offset is refused: NPS TIMESTAMP has no time
		// zone, and the load must not shift the value in silence.
		if _, off := t.Zone(); off != 0 {
			return nil, fmt.Errorf("a time.Time with a UTC offset that is not 0 (location %q): NPS TIMESTAMP has no time zone; give the time in UTC", t.Location())
		}
		if t.Nanosecond()%1000 != 0 {
			return nil, errors.New("a timestamp with nanoseconds: NPS keeps microseconds")
		}
		if t.Year() < 1 || t.Year() > 9999 {
			return nil, errors.New("the year is outside 1 to 9999")
		}
		if strings.EqualFold(col.sqlType, "DATE") {
			// NPS refuses timestamp text in a DATE column (a bad row, live
			// on 11.2). The driver gives a DATE as a time.Time at midnight:
			// that loads as the date. A time of day would be lost, so it is
			// refused on the client.
			if t.Hour() != 0 || t.Minute() != 0 || t.Second() != 0 || t.Nanosecond() != 0 {
				return nil, errors.New("a time.Time with a time of day cannot load into a DATE column; give Date or a time at midnight")
			}
			return t.Format("2006-01-02"), nil
		}
		s := t.Format("2006-01-02 15:04:05")
		if us := t.Nanosecond() / 1000; us != 0 {
			s += fmt.Sprintf(".%06d", us)
		}
		return s, nil
	case kindDate:
		d := v.(Date)
		t := time.Date(d.Year, d.Month, d.Day, 0, 0, 0, 0, time.UTC)
		if d.Year < 1 || d.Year > 9999 || t.Year() != d.Year || t.Month() != d.Month || t.Day() != d.Day {
			return nil, errors.New("the value is not a valid date")
		}
		return fmt.Sprintf("%04d-%02d-%02d", d.Year, int(d.Month), d.Day), nil
	case kindTime:
		var x TimeOfDay
		off, zoned := 0, false
		switch tv := v.(type) {
		case TimeOfDay:
			x = tv
		case zonedTimeOfDay:
			x, off, zoned = tv.tod, tv.off, true
		}
		if x.Hour < 0 || x.Hour > 23 || x.Minute < 0 || x.Minute > 59 || x.Second < 0 || x.Second > 59 || x.Microsecond < 0 || x.Microsecond > 999999 {
			return nil, errors.New("the value is not a valid time of day")
		}
		s := fmt.Sprintf("%02d:%02d:%02d", x.Hour, x.Minute, x.Second)
		if x.Microsecond != 0 {
			s += fmt.Sprintf(".%06d", x.Microsecond)
		}
		if timeTZTypeRe.MatchString(col.sqlType) {
			// Review 2 of PR #1113 (S1): a TIMETZ value at +00 has the
			// shape of a TIME. Without its offset a TIMETZ column would
			// take the zone of the session, so the offset is written. A
			// TimeOfDay has no zone and loads as it is.
			if zoned {
				ot, err := offsetText(off)
				if err != nil {
					return nil, err
				}
				s += ot
			}
			return s, nil
		}
		if off != 0 {
			return nil, fmt.Errorf("a time of day with a UTC offset that is not 0 (a TIMETZ value) cannot load into a %s column: the zone would be lost; load it into a TIMETZ column", col.sqlType)
		}
		return s, nil
	case kindBytes:
		return v.([]byte), nil
	}
	return v.(string), nil
}

// loadCol is one loaded column: its name, its SQL type, how its values
// are written, and (for a new column) the statistics of its values.
type loadCol struct {
	name      string // as NPS stores it
	key       string // as the caller gave it (a key of a map row)
	sqlType   string
	kinds     map[string]bool
	minValue  *big.Int
	maxValue  *big.Int
	intDigits int
	scale     int
	maxChars  int
	maxBytes  int
	encoding  string
	floatForm string
	refusals  []loadRefusal
}

type loadRefusal struct {
	re     *regexp.Regexp
	reason string
}

// observe collects the kind and the statistics of one value (pass 1).
// csvText is set for a CSV value: a conflict of kinds makes the column
// text, so the length of every value counts.
func (c *loadCol) observe(kind string, v any, csvText *string) {
	c.kinds[kind] = true
	if csvText != nil {
		if n := utf8.RuneCountInString(*csvText); n > c.maxChars {
			c.maxChars = n
		}
	}
	switch kind {
	case kindInteger:
		n := v.(*big.Int)
		if c.minValue == nil || n.Cmp(c.minValue) < 0 {
			c.minValue = new(big.Int).Set(n)
		}
		if c.maxValue == nil || n.Cmp(c.maxValue) > 0 {
			c.maxValue = new(big.Int).Set(n)
		}
		if d := len(new(big.Int).Abs(n).String()); d > c.intDigits {
			c.intDigits = d
		}
	case kindDecimal:
		_, digits, scale, _ := parseDecimalText(v.(string))
		if digits > c.intDigits {
			c.intDigits = digits
		}
		if scale > c.scale {
			c.scale = scale
		}
	case kindText:
		if n := utf8.RuneCountInString(v.(string)); n > c.maxChars {
			c.maxChars = n
		}
	case kindBytes:
		if n := len(v.([]byte)); n > c.maxBytes {
			c.maxBytes = n
		}
	}
}

func (c *loadCol) stats() map[string]*big.Int {
	atLeast1 := func(n int) *big.Int { return big.NewInt(int64(max(1, n))) }
	return map[string]*big.Int{
		"min_value": c.minValue, "max_value": c.maxValue,
		"precision": atLeast1(c.intDigits + c.scale), "scale": big.NewInt(int64(c.scale)),
		"max_chars": atLeast1(c.maxChars), "max_bytes": atLeast1(c.maxBytes),
	}
}

// bindRules sets the write rules of the column type (column_encodings,
// float_text_rules, value_refusals).
func (c *loadCol) bindRules(d *loadDoc, v catalog.Version) error {
	t := strings.ToUpper(c.sqlType)
	enc, err := firstTypeRow(d.ColumnEncodings, v, t, "column_encodings")
	if err != nil {
		return err
	}
	ff, err := firstTypeRow(d.FloatTextRules, v, t, "float_text_rules")
	if err != nil {
		return err
	}
	c.encoding, c.floatForm = enc.Encoding, ff.Form
	refusals, err := activeRows(d.ValueRefusals, v)
	if err != nil {
		return err
	}
	c.refusals = nil
	for _, r := range refusals {
		typeRe, err := loadRegexp(r.FormatTypePattern, "start", false)
		if err != nil {
			return err
		}
		if !typeRe.MatchString(t) {
			continue
		}
		re, err := loadRegexp(r.TextPattern, "full", r.IgnoreCase)
		if err != nil {
			return err
		}
		c.refusals = append(c.refusals, loadRefusal{re, r.Reason})
	}
	return nil
}

// ---------------------------------------------------------------- names

// checkStoredName refuses an empty name and a name with a NUL character.
// It also checks a name as NPS stores it (after the fold), which may hold
// a dot.
func checkStoredName(what, name string) error {
	if name == "" || strings.IndexByte(name, 0) >= 0 {
		return loadErr(ErrLoadArgument, "%s must be a non-empty name with no NUL character (got %q)", what, name)
	}
	return nil
}

// checkLoadName checks a name as the caller gave it: checkStoredName, and
// a plain name must not hold a dot.
func checkLoadName(what, name string) error {
	if err := checkStoredName(what, name); err != nil {
		return err
	}
	// A plain name with a dot (sales.orders) is not one identifier. The
	// load quotes each name it sends, so it would load a table named
	// "SALES.ORDERS", not ORDERS in the schema SALES. Refuse it before
	// any statement: give the schema in Schema, or quote the whole name
	// ("a.b") when the dot is part of it.
	if !strings.HasPrefix(name, `"`) && strings.Contains(name, ".") {
		return loadErr(ErrLoadArgument, `%s %q: a plain name must not hold a dot; give the schema in LoadOptions.Schema, or write the name in double quotes when the dot is part of it`, what, name)
	}
	return nil
}

// resolveLoadName returns the name as NPS stores it. ONE parser: the fold
// of the catalog (Catalog.FoldName) folds a plain name and reads a name in
// double quotes. The load is stricter than the catalog on four inputs
// and refuses them before the call: a plain name with a dot
// (checkLoadName), an empty quoted name (""), a plain
// name with a double quote inside (a"b, abc"), and a quoted name that is
// not complete (a lone quote).
func resolveLoadName(ctx context.Context, cat *catalog.Catalog, what, name string) (string, error) {
	if err := checkLoadName(what, name); err != nil {
		return "", err
	}
	if strings.HasPrefix(name, `"`) {
		if len(name) < 2 || !strings.HasSuffix(name, `"`) || strings.Contains(strings.ReplaceAll(name[1:len(name)-1], `""`, ""), `"`) {
			return "", loadErr(ErrLoadArgument, `%s %q: a quoted name must start and end with a double quote, with "" for a double quote inside`, what, name)
		}
		if len(name) == 2 {
			return "", loadErr(ErrLoadArgument, "%s %q: a quoted name must not be empty", what, name)
		}
	} else if strings.Contains(name, `"`) {
		return "", loadErr(ErrLoadArgument, `%s %q: a plain name must not hold a double quote; write the name in double quotes, with "" for a double quote inside`, what, name)
	}
	return cat.FoldName(ctx, name)
}

var loadSQLTypeRe = regexp.MustCompile(`\A[A-Za-z][A-Za-z0-9_]*(?: [A-Za-z][A-Za-z0-9_]*)*(?:\(\s*[0-9]+\s*(?:,\s*[0-9]+\s*)?\))?\z`)

// checkColumns checks the Columns option: names, types and no name twice.
// The types go into the SQL text: words, and an optional (n) or (n,m).
func checkColumns(cols []LoadColumn) ([]LoadColumn, error) {
	if len(cols) == 0 {
		return nil, nil
	}
	out := make([]LoadColumn, 0, len(cols))
	seen := map[string]bool{}
	for _, c := range cols {
		if err := checkLoadName("a column name", c.Name); err != nil {
			return nil, err
		}
		t := strings.Join(strings.Fields(c.Type), " ")
		if t != "" {
			if !loadSQLTypeRe.MatchString(t) {
				return nil, loadErr(ErrLoadArgument, "Columns: %q is not a column type such as INTEGER, NUMERIC(12,2) or NVARCHAR(40)", c.Type)
			}
			t = strings.ToUpper(t)
		}
		if seen[c.Name] {
			return nil, loadErr(ErrLoadArgument, "Columns: %q is given twice", c.Name)
		}
		seen[c.Name] = true
		out = append(out, LoadColumn{c.Name, t})
	}
	return out, nil
}

// ---------------------------------------------------------------- the load

// loadJob is one load: the arguments and the two passes over the rows.
type loadJob struct {
	label        string
	table        string
	opts         LoadOptions
	given        []LoadColumn // checked Columns, nil when not given
	names        []string     // names from the rows, nil when unknown
	conflictKind string       // "" makes a kind conflict an error
	// pass1 collects the statistics of every value and returns the number
	// of rows; pass2 writes the records and returns the count.
	pass1   func(cols []*loadCol) (int64, error)
	pass2   func(cols []*loadCol, w *loadWriter, out *bufio.Writer) (int64, error)
	lineOf  *csvLineMap     // the CSV line of each record (LoadCSV)
	version catalog.Version // the release of the server, set by run
}

func checkLoadOptions(o *LoadOptions) error {
	switch o.Create {
	case "":
		o.Create = "if_missing"
	case "if_missing", "never":
	default:
		return loadErr(ErrLoadArgument, "Create must be if_missing or never (got %q)", o.Create)
	}
	if o.MaxErrors < 0 {
		return loadErr(ErrLoadArgument, "MaxErrors must be 0 or more (got %d)", o.MaxErrors)
	}
	if o.Schema != "" {
		if err := checkLoadName("the schema", o.Schema); err != nil {
			return err
		}
	}
	return nil
}

// LoadRows loads rows from memory into a table (CATALOG-AND-LOAD.md 7.1)
// through one external-table INSERT. Each row has one value for each
// column. opts may be nil.
//
// The columns are opts.Columns, or for an existing table every column of
// the table in order. For a new table Columns is required; a column with
// no type takes its type from the type rules of bulk-load.json, from every
// value.
//
// c must be a connection of this driver. In autocommit mode the load runs
// CREATE TABLE and the INSERT in one transaction of its own. When a
// transaction is open on c (c.BeginTx, or BEGIN as SQL), the load runs in
// it and never commits it; a table that the load created does not stay
// after a failed load. After an error in your transaction, rows of the
// load may stay in it (for example when the INSERT ran but its answer
// failed a check): roll the transaction back.
func LoadRows(ctx context.Context, c *sql.Conn, table string, rows [][]any, opts *LoadOptions) (*LoadResult, error) {
	const label = "LoadRows"
	job, err := newLoadJob(label, table, opts)
	if err != nil {
		return nil, err
	}
	values := func(k int64, row []any, cols []*loadCol) ([]any, error) {
		if len(row) != len(cols) {
			return nil, loadErr(ErrLoadArgument, "%s: row %d has %d values, and %d columns are loaded", label, k, len(row), len(cols))
		}
		return row, nil
	}
	job.setPasses(int64(len(rows)), func(i int64, cols []*loadCol) ([]any, error) { return values(i+1, rows[i], cols) })
	return job.run(ctx, c)
}

// LoadMaps is LoadRows for rows that map a column name to a value. Every
// row must have exactly the same keys. Without opts.Columns the keys of
// the first row name the columns; a new table then gets them in sorted
// order. opts may be nil.
func LoadMaps(ctx context.Context, c *sql.Conn, table string, rows []map[string]any, opts *LoadOptions) (*LoadResult, error) {
	const label = "LoadMaps"
	job, err := newLoadJob(label, table, opts)
	if err != nil {
		return nil, err
	}
	if job.given == nil && len(rows) > 0 {
		for k := range rows[0] {
			// The name checks run before any statement, also for the keys.
			if err := checkLoadName("a column name", k); err != nil {
				return nil, err
			}
			job.names = append(job.names, k)
		}
		sort.Strings(job.names)
	}
	job.setPasses(int64(len(rows)), func(i int64, cols []*loadCol) ([]any, error) {
		row := rows[i]
		if len(row) != len(cols) {
			return nil, keysError(label, i+1, row, cols)
		}
		out := make([]any, len(cols))
		for j, col := range cols {
			v, ok := row[col.key]
			if !ok {
				// An extra key would be a value that the load drops.
				return nil, keysError(label, i+1, row, cols)
			}
			out[j] = v
		}
		return out, nil
	})
	return job.run(ctx, c)
}

func keysError(label string, k int64, row map[string]any, cols []*loadCol) error {
	have := make([]string, 0, len(row))
	for key := range row {
		have = append(have, key)
	}
	sort.Strings(have)
	want := make([]string, len(cols))
	for i, c := range cols {
		want[i] = c.key
	}
	return loadErr(ErrLoadArgument, "%s: row %d has the keys %q, and the loaded columns are %q", label, k, have, want)
}

func newLoadJob(label, table string, opts *LoadOptions) (*loadJob, error) {
	var o LoadOptions
	if opts != nil {
		o = *opts
	}
	if err := checkLoadName("the table", table); err != nil {
		return nil, err
	}
	if err := checkLoadOptions(&o); err != nil {
		return nil, err
	}
	given, err := checkColumns(o.Columns)
	if err != nil {
		return nil, err
	}
	return &loadJob{label: label, table: table, opts: o, given: given}, nil
}

// setPasses sets the passes of LoadRows and LoadMaps over n rows.
func (j *loadJob) setPasses(n int64, rowAt func(i int64, cols []*loadCol) ([]any, error)) {
	kindOf := func(k int64, col *loadCol, v any) (string, any, error) {
		kind, val, err := loadValueKind(v)
		if err != nil {
			return "", nil, &loadError{kind: ErrLoadValue, msg: fmt.Sprintf("%s: row %d, column %s: %v", j.label, k, col.name, err)}
		}
		return kind, val, nil
	}
	j.pass1 = func(cols []*loadCol) (int64, error) {
		for i := int64(0); i < n; i++ {
			row, err := rowAt(i, cols)
			if err != nil {
				return 0, err
			}
			for c, col := range cols {
				kind, val, err := kindOf(i+1, col, row[c])
				if err != nil {
					return 0, err
				}
				if kind != "" {
					col.observe(kind, val, nil)
				}
			}
		}
		return n, nil
	}
	j.pass2 = func(cols []*loadCol, w *loadWriter, out *bufio.Writer) (int64, error) {
		var rec []byte
		for i := int64(0); i < n; i++ {
			row, err := rowAt(i, cols)
			if err != nil {
				return 0, err
			}
			rec = rec[:0]
			for c, col := range cols {
				kind, val, err := kindOf(i+1, col, row[c])
				if err != nil {
					return 0, err
				}
				var text any
				if kind != "" {
					if text, err = loadText(kind, val, col); err != nil {
						return 0, &loadError{kind: ErrLoadValue, msg: fmt.Sprintf("%s: row %d, column %s: %v", j.label, i+1, col.name, err)}
					}
				}
				if c > 0 {
					rec = append(rec, w.delim...)
				}
				if rec, err = w.field(rec, col, text); err != nil {
					if errors.Is(err, ErrLoadRules) {
						return 0, err
					}
					return 0, &loadError{kind: ErrLoadValue, msg: fmt.Sprintf("%s: row %d, column %s: %v", j.label, i+1, col.name, err)}
				}
			}
			rec = append(rec, w.end...)
			if _, err := out.Write(rec); err != nil {
				return 0, err
			}
		}
		return n, nil
	}
}

// run is the common load.
func (j *loadJob) run(ctx context.Context, c *sql.Conn) (_ *LoadResult, err error) {
	if c == nil {
		return nil, loadErr(ErrLoadArgument, "%s: the connection is nil", j.label)
	}
	doc, err := loadDocument()
	if err != nil {
		return nil, err
	}
	var root, identCase string
	var known catalog.Version
	if err := c.Raw(func(dc any) error {
		cn, ok := dc.(*conn)
		if !ok {
			return loadErr(ErrLoadArgument, "%s needs a connection of the smartwire driver, not %T", j.label, dc)
		}
		root, identCase = cn.opts["localdatadir"], cn.identCase
		known = append(known, cn.loadVersion...)
		return nil
	}); err != nil {
		return nil, err
	}
	// The release and the identifier_case are read once for each
	// connection (CATALOG-AND-LOAD.md section 5.1).
	var cat *catalog.Catalog
	if known != nil {
		cat, err = catalog.OpenKnown(c, known, identCase)
	} else {
		cat, err = catalog.Open(ctx, c)
	}
	if err != nil {
		return nil, err
	}
	defer func() {
		v, ic := cat.Version(), cat.KnownIdentifierCase()
		_ = c.Raw(func(dc any) error {
			cn := dc.(*conn)
			cn.loadVersion = v
			if ic != "" {
				cn.identCase = ic
			}
			return nil
		})
	}()
	version := cat.Version()
	j.version = version
	// Owner rule: names follow the SQL identifier rules. Every name is
	// resolved before any statement of the load.
	table, err := resolveLoadName(ctx, cat, "the table", j.table)
	if err != nil {
		return nil, err
	}
	schema := ""
	if j.opts.Schema != "" {
		if schema, err = resolveLoadName(ctx, cat, "the schema", j.opts.Schema); err != nil {
			return nil, err
		}
	}
	givenBy := map[string]string{}
	column := func(n string) (string, error) {
		r, err := resolveLoadName(ctx, cat, "a column name", n)
		if err != nil {
			return "", err
		}
		if prev, ok := givenBy[r]; ok && prev != n {
			return "", loadErr(ErrLoadArgument, "%s: the column names %q and %q are the same name %s", j.label, prev, n, catalog.QuoteIdent(r))
		}
		givenBy[r] = n
		return r, nil
	}
	given := j.given
	names := j.names
	if given != nil {
		resolved := make([]LoadColumn, len(given))
		for i, g := range given {
			r, err := column(g.Name)
			if err != nil {
				return nil, err
			}
			resolved[i] = LoadColumn{r, g.Type}
		}
		given = resolved
	} else if names != nil {
		resolved := make([]string, len(names))
		for i, n := range names {
			r, err := column(n)
			if err != nil {
				return nil, err
			}
			resolved[i] = r
		}
		names = resolved
	}
	schema, existing, err := resolveLoadTarget(ctx, c, cat, doc, version, schema, table, j.label)
	if err != nil {
		return nil, err
	}
	if existing == nil && j.opts.Create == "never" {
		return nil, fmt.Errorf("%s: the table %s.%s does not exist and Create is \"never\": %w", j.label, schema, table, catalog.ErrNotFound)
	}
	cols, err := planLoad(j.label, names, given, existing, schema, table)
	if err != nil {
		return nil, err
	}
	for _, col := range cols {
		if k, ok := givenBy[col.name]; ok {
			col.key = k
		}
	}
	qualified := catalog.QuoteIdent(schema) + "." + catalog.QuoteIdent(table)
	createSQL := ""
	if existing == nil {
		untyped := false
		for _, col := range cols {
			untyped = untyped || col.sqlType == ""
		}
		if untyped {
			// Every value of the rows or of the file, never a sample.
			seen, err := j.pass1(cols)
			if err != nil {
				return nil, err
			}
			for _, col := range cols {
				if col.sqlType == "" && seen == 0 {
					// The load has no row, so no rule can choose the type.
					return nil, loadErr(ErrLoadArgument, "%s: the load has no row, so column %s has no value to take its type from; give its type in Columns, for example {Name: %q, Type: \"INTEGER\"}", j.label, col.name, col.name)
				}
			}
			for _, col := range cols {
				if col.sqlType != "" {
					continue
				}
				kind, err := doc.mergeKind(version, col, j.conflictKind, j.label)
				if err != nil {
					return nil, err
				}
				if col.sqlType, err = doc.typeFor(version, col, kind, j.label); err != nil {
					return nil, err
				}
			}
		}
		defs := make([]string, len(cols))
		for i, col := range cols {
			defs[i] = catalog.QuoteIdent(col.name) + " " + col.sqlType
		}
		if createSQL, err = doc.statement("create_table", version, map[string]string{"table": qualified, "columns": strings.Join(defs, ", ")}); err != nil {
			return nil, err
		}
	}
	for _, col := range cols {
		if err := col.bindRules(doc, version); err != nil {
			return nil, err
		}
	}
	return j.writeAndRun(ctx, c, doc, version, root, qualified, cols, createSQL)
}

// resolveLoadTarget returns the schema and the columns of the table
// ([name, FORMAT_TYPE] pairs), or nil columns when the table does not
// exist. The columns come from the catalog query "columns".
func resolveLoadTarget(ctx context.Context, c *sql.Conn, cat *catalog.Catalog, doc *loadDoc, v catalog.Version, schema, table, label string) (string, [][2]string, error) {
	if schema == "" {
		q, err := doc.statement("current_schema", v, nil)
		if err != nil {
			return "", nil, err
		}
		var s sql.NullString
		if err := c.QueryRowContext(ctx, q).Scan(&s); err != nil {
			return "", nil, fmt.Errorf("%s: the read of the current schema failed: %w", label, err)
		}
		if !s.Valid || s.String == "" {
			return "", nil, loadErr(ErrLoadAnswer, "%s: the server gave no current schema", label)
		}
		schema = s.String
	}
	rows, err := cat.Query(ctx, "columns", catalog.Params{"schema": schema, "relation": table})
	if errors.Is(err, catalog.ErrNotFound) {
		return schema, nil, nil
	}
	if err != nil {
		return "", nil, err
	}
	kind := rows[0].String("relation_type")
	// A temporary table of this session and a permanent table of the same
	// name (made by another session) both answer the columns query (live
	// on 11.2). The rows then hold two relation types, or an attnum twice.
	// The load cannot tell which table the INSERT reaches, so it refuses.
	seen := map[string]bool{}
	for _, r := range rows {
		attnum := r.String("attnum")
		if t := r.String("relation_type"); t != kind || seen[attnum] {
			return "", nil, loadErr(ErrLoadArgument, "%s: %s.%s names two relations, a %s and a %s (a temporary table of this session has the name of a permanent table); the load cannot tell which one the INSERT reaches: rename or drop one", label, schema, table, kind, t)
		}
		seen[attnum] = true
	}
	ok := false
	for _, t := range doc.TargetRelationTypes {
		ok = ok || t == kind
	}
	if !ok {
		return "", nil, loadErr(ErrLoadArgument, "%s: %s.%s is a %s, not a table", label, schema, table, kind)
	}
	out := make([][2]string, len(rows))
	for i, r := range rows {
		out[i] = [2]string{r.String("attname"), strings.ToUpper(r.String("format_type"))}
	}
	return schema, out, nil
}

// planLoad returns the loaded columns in order. names is nil when only the
// table or Columns can give them.
func planLoad(label string, names []string, given []LoadColumn, existing [][2]string, schema, table string) ([]*loadCol, error) {
	givenTypes := map[string]string{}
	if given != nil {
		names = make([]string, len(given))
		for i, g := range given {
			names[i] = g.Name
			givenTypes[g.Name] = g.Type
		}
	}
	// Two names that are one column never reach the server: the same
	// check for a new and an existing table, before any temporary file.
	seen := map[string]bool{}
	for _, n := range names {
		if err := checkStoredName("a column name", n); err != nil {
			return nil, err
		}
		if seen[n] {
			return nil, loadErr(ErrLoadArgument, "%s: the column %q is given twice", label, n)
		}
		seen[n] = true
	}
	newCol := func(name, sqlType string) *loadCol {
		return &loadCol{name: name, key: name, sqlType: sqlType, kinds: map[string]bool{}}
	}
	if existing != nil {
		byName := map[string]string{}
		var all []string
		for _, e := range existing {
			byName[e[0]] = e[1]
			all = append(all, e[0])
		}
		if names == nil {
			names = all
		}
		cols := make([]*loadCol, 0, len(names))
		for _, n := range names {
			t, ok := byName[n]
			if !ok {
				return nil, loadErr(ErrLoadArgument, "%s: %s.%s has no column %q (a plain name folds to the case of the server; the columns are %s)", label, schema, table, n, strings.Join(all, ", "))
			}
			// The type of the table decides, also when Columns gives one.
			cols = append(cols, newCol(n, t))
		}
		return cols, nil
	}
	if names == nil {
		return nil, loadErr(ErrLoadArgument, "%s: %s.%s does not exist, and the rows give no column names: give Columns", label, schema, table)
	}
	cols := make([]*loadCol, len(names))
	for i, n := range names {
		cols[i] = newCol(n, givenTypes[n])
	}
	return cols, nil
}

// plainPath removes the Windows verbatim prefix from a path: \\?\C:\x
// gives C:\x, and \\?\UNC\srv\share gives \\srv\share. The server
// cannot read a verbatim path in the SQL text of the load. Other paths
// stay as they are (no Unix path starts with the prefix).
func plainPath(p string) string {
	if rest, ok := strings.CutPrefix(p, `\\?\UNC\`); ok {
		return `\\` + rest
	}
	if rest, ok := strings.CutPrefix(p, `\\?\`); ok {
		return rest
	}
	return p
}

// writeAndRun writes the private temporary file, runs the load statement
// and deletes the file and its directory in every case.
func (j *loadJob) writeAndRun(ctx context.Context, c *sql.Conn, doc *loadDoc, v catalog.Version, root, qualified string, cols []*loadCol, createSQL string) (_ *LoadResult, err error) {
	parent := ""
	if root != "" {
		// Inside localdatadir when it is set, so that the containment
		// checks of the driver pass unchanged.
		if parent, err = filepath.EvalSymlinks(root); err != nil {
			return nil, fmt.Errorf("%s: localdatadir %q cannot be resolved: %w", j.label, root, err)
		}
	}
	// A private directory: os.MkdirTemp makes it with mode 0700.
	work, err := os.MkdirTemp(parent, "smartwire-load-")
	if err != nil {
		return nil, fmt.Errorf("%s: cannot create the temporary directory: %w", j.label, err)
	}
	defer func() {
		if rerr := os.RemoveAll(work); rerr != nil {
			loadWarn("%s: cannot remove the temporary directory %q: %v", j.label, work, rerr)
		}
	}()
	realWork, err := filepath.EvalSymlinks(work)
	if err != nil {
		return nil, fmt.Errorf("%s: cannot resolve the temporary directory: %w", j.label, err)
	}
	// The path goes into the SQL text and comes back from the server, so
	// it must be in the plain form, also on Windows.
	realWork = plainPath(realWork)
	data := filepath.Join(realWork, "rows.txt")
	// O_EXCL: a new file, never a link that is there already.
	f, err := openNoFollow(data, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return nil, fmt.Errorf("%s: cannot create the data file: %w", j.label, err)
	}
	out := bufio.NewWriterSize(f, 1<<16)
	sent, werr := j.pass2(cols, newLoadWriter(doc.EscapeRules), out)
	if werr == nil {
		werr = out.Flush()
	}
	if cerr := f.Close(); werr == nil && cerr != nil {
		werr = cerr
	}
	if werr != nil {
		var le *loadError
		if errors.As(werr, &le) {
			return nil, werr
		}
		return nil, fmt.Errorf("%s: cannot write the data file: %w", j.label, werr)
	}
	targets := make([]string, len(cols))
	externals := make([]string, len(cols))
	for i, col := range cols {
		targets[i] = catalog.QuoteIdent(col.name)
		externals[i] = targets[i] + " " + col.sqlType
	}
	options, err := doc.usingOptions(v, map[string]string{
		"maxerrors": strconv.Itoa(j.opts.MaxErrors + 1),
		"logdir":    catalog.QuoteLiteral(realWork),
	})
	if err != nil {
		return nil, err
	}
	insertSQL, err := doc.statement("insert", v, map[string]string{
		"table": qualified, "target_columns": strings.Join(targets, ", "),
		"file": catalog.QuoteLiteral(data), "external_columns": strings.Join(externals, ", "),
		"options": options,
	})
	if err != nil {
		return nil, err
	}
	dropSQL, err := doc.statement("drop_table", v, map[string]string{"table": qualified})
	if err != nil {
		return nil, err
	}
	var res *LoadResult
	err = c.Raw(func(dc any) error {
		var rerr error
		res, rerr = dc.(*conn).runLoad(ctx, &loadRun{
			label: j.label, qualified: qualified, cols: cols, createSQL: createSQL,
			insertSQL: insertSQL, dropSQL: dropSQL, data: data, work: realWork,
			sent: sent, maxErrors: int64(j.opts.MaxErrors), lineOf: j.lineOf,
		})
		return rerr
	})
	if err != nil {
		return nil, err
	}
	return res, nil
}

// loadWarn writes a WARNING line to the driver log. The level check comes
// first: with logging off the call costs no caller lookup and no
// formatting.
func loadWarn(format string, args ...any) {
	if logEnabled(&Info) {
		elog.Infof(chopPath(funName()), "WARNING: "+format, args...)
	}
}

// loadRun is the statement part of one load.
type loadRun struct {
	label, qualified     string
	cols                 []*loadCol
	createSQL, insertSQL string
	dropSQL, data, work  string
	sent, maxErrors      int64
	lineOf               *csvLineMap
}

var loadTagRe = regexp.MustCompile(`\AINSERT [0-9]+ ([0-9]+)\z`)

// kept is the end of an error message that tells where the rows of a
// failed load are. With a transaction of the caller the INSERT already
// ran in it: the text says so and names the rollback.
func kept(ownTx bool) string {
	if ownTx {
		return "; the load is rolled back"
	}
	return "; the INSERT ran in your open transaction: roll it back"
}

// runLoad runs the statements of a load on the connection (CREATE TABLE,
// the INSERT and the transaction statements). It runs inside sql.Conn.Raw.
func (cn *conn) runLoad(ctx context.Context, r *loadRun) (_ *LoadResult, err error) {
	// With no open transaction (autocommit) the load owns one transaction
	// for CREATE TABLE and the INSERT, so that a failure leaves neither a
	// table nor rows. In the caller's transaction it never commits.
	ownTx := !cn.isInTransaction()
	if ownTx {
		if _, err := cn.begin(false); err != nil {
			return nil, err
		}
	}
	created := false
	var bad []BadRow
	var inserted int64
	insertRan := false
	defer func() {
		if err == nil {
			return
		}
		if ownTx {
			if cn.isInTransaction() && !cn.bad {
				if rerr := cn.Rollback(); rerr != nil {
					loadWarn("%s: the ROLLBACK after the failed load failed: %v", r.label, rerr)
				}
			}
			return
		}
		if created {
			cn.dropCreated(r)
		}
		// Failed load in the caller's transaction (contract 7.5 rule 18):
		// once the INSERT may have run, a driver-side failure (log outside
		// the work directory, MAXERRORS ignored, file never read, count
		// above the rows sent) leaves rows of unknown state in the caller's
		// transaction. Mark it failed so that only ROLLBACK can end it and
		// COMMIT cannot keep a doubtful load.
		if insertRan && cn.isInTransaction() && !cn.bad {
			cn.txnStatus = txnStatusInFailedTransaction
		}
	}()
	if r.createSQL != "" {
		if _, err := cn.ExecContext(ctx, r.createSQL, nil); err != nil {
			return nil, err
		}
		created = true
	}
	if r.sent > 0 {
		cn.loadFile, cn.loadDir, cn.loadServed = r.data, r.work, false
		insertRan = true
		_, xerr := cn.ExecContext(ctx, r.insertSQL, nil)
		served := cn.loadServed
		tag := cn.lastTag
		cn.loadFile, cn.loadDir, cn.loadServed = "", "", false
		if xerr != nil {
			bad = readBadRows(r.work, r.cols, r.lineOf)
			debugBad(r.label, r.qualified, bad)
			// The bad-rows error only when the logged bad rows are more
			// than MaxErrors: then MAXERRORS failed the statement. Any other
			// failure (a cancel, a lost disk) keeps the server error and
			// its SQLSTATE; the bad rows go into the text only.
			if int64(len(bad)) > r.maxErrors {
				return nil, &BadRowsError{
					Message: fmt.Sprintf("%s: the server refused %d of %d rows, and MaxErrors is %d, so nothing is loaded: %s (%v)", r.label, len(bad), r.sent, r.maxErrors, describeBad(bad), xerr),
					BadRows: bad, Sent: r.sent, Err: xerr}
			}
			if len(bad) > 0 {
				return nil, fmt.Errorf("%s: the INSERT failed: %w (the server also logged %d bad rows, within MaxErrors %d: %s)", r.label, xerr, len(bad), r.maxErrors, describeBad(bad))
			}
			return nil, xerr
		}
		if !served {
			// A count from a file that the driver did not send is no proof
			// of a load.
			return nil, loadErr(ErrLoadAnswer, "%s: the server did not read the client file of the load%s", r.label, kept(ownTx))
		}
		m := loadTagRe.FindStringSubmatch(tag)
		if m == nil {
			return nil, loadErr(ErrLoadAnswer, "%s: the INSERT gave the command tag %q, not 'INSERT 0 <rows>'%s", r.label, tag, kept(ownTx))
		}
		if inserted, err = strconv.ParseInt(m[1], 10, 64); err != nil {
			return nil, loadErr(ErrLoadAnswer, "%s: the INSERT gave the command tag %q%s", r.label, tag, kept(ownTx))
		}
		if inserted > r.sent {
			return nil, loadErr(ErrLoadAnswer, "%s: the server inserted %d rows, but %d were sent%s", r.label, inserted, r.sent, kept(ownTx))
		}
		bad = readBadRows(r.work, r.cols, r.lineOf)
		debugBad(r.label, r.qualified, bad)
		if r.sent-inserted > r.maxErrors {
			// MAXERRORS should have failed the statement; a load never
			// drops a row in silence.
			shown := describeBad(bad)
			if shown == "" {
				shown = "no bad row is logged"
			}
			return nil, &BadRowsError{
				Message: fmt.Sprintf("%s: the server inserted %d of %d rows, and MaxErrors is %d: %s%s", r.label, inserted, r.sent, r.maxErrors, shown, kept(ownTx)),
				BadRows: bad, Sent: r.sent}
		}
	}
	if ownTx {
		if err := cn.Commit(); err != nil {
			return nil, err
		}
	}
	res := &LoadResult{Table: r.qualified, Sent: r.sent, Inserted: inserted, Rejected: r.sent - inserted, Created: created, BadRows: bad}
	if logEnabled(&Info) {
		elog.Infof(chopPath(funName()), "%s: %s: %d rows sent, %d inserted, %d rejected", r.label, r.qualified, res.Sent, res.Inserted, res.Rejected)
	}
	if res.Rejected > 0 {
		shown := describeBad(bad)
		if shown == "" {
			shown = "no bad row is logged"
		}
		loadWarn("%s: %s: %d rows rejected (MaxErrors %d): %s", r.label, r.qualified, res.Rejected, r.maxErrors, shown)
	}
	return res, nil
}

// dropCreated drops the table that the load created in the caller's
// transaction after a failed load. In an aborted transaction no statement
// can run: the caller's rollback removes the table.
func (cn *conn) dropCreated(r *loadRun) {
	if cn.bad {
		return // the server rolls back the transaction of a closed session
	}
	if cn.txnStatus == txnStatusInFailedTransaction {
		loadWarn("%s: the load failed and the transaction is aborted; the rollback removes the table %s that the load created (it cannot commit)", r.label, r.qualified)
		return
	}
	if !cn.isInTransaction() {
		return
	}
	if _, err := cn.ExecContext(context.Background(), r.dropSQL, nil); err != nil {
		loadWarn("%s: DROP TABLE %s after the failed load failed: %v; the rollback removes it", r.label, r.qualified, err)
	}
}

// badRowErrorClass is the error class of an NPS bad-row reason: the text
// before the quoted field content ('month greater than 12, "2024-13-45"'
// gives 'month greater than 12').
func badRowErrorClass(reason string) string {
	if i := strings.IndexAny(reason, "\"'["); i >= 0 {
		reason = reason[:i]
	}
	return strings.TrimRight(reason, " ,:")
}

// debugBad writes the full server reason of each bad row to the DEBUG log
// only (LOG PRIVACY, review of jdbc #1117).
func debugBad(label, qualified string, bad []BadRow) {
	if len(bad) == 0 || !logEnabled(&Debug) {
		return
	}
	for _, b := range bad {
		elog.Debugf(chopPath(funName()), "%s: %s: bad row %d line %d column %s (%s): %s", label, qualified, b.Row, b.Line, b.Column, b.Type, b.Reason)
	}
}

// loadBadRe reads a line of the "Found bad records" list of an .nzlog
// file:  1: 6(16) [3, DATE] month greater than 12, "2024-13-45"[|]
var loadBadRe = regexp.MustCompile(`^\s*\d+:\s+(\d+)\(\d+\)\s+\[(\d+),\s*([^\]]*)\]\s*(.*)$`)

// readBadRows reads the bad rows that the server logged in the .nzlog
// files of the work directory. Row is the 1-based record of the file.
func readBadRows(work string, cols []*loadCol, lineOf *csvLineMap) []BadRow {
	entries, err := os.ReadDir(work)
	if err != nil {
		return nil
	}
	var names []string
	for _, e := range entries {
		if n := e.Name(); strings.HasSuffix(n, ".nzlog") || strings.Contains(n, ".nzlog.") {
			names = append(names, n)
		}
	}
	sort.Strings(names)
	var bad []BadRow
	for _, n := range names {
		data, err := os.ReadFile(filepath.Join(work, n))
		if err != nil {
			loadWarn("cannot read the load log %q: %v", n, err)
			continue
		}
		for _, line := range strings.Split(strings.ReplaceAll(string(data), "\r\n", "\n"), "\n") {
			m := loadBadRe.FindStringSubmatch(line)
			if m == nil {
				continue
			}
			row, _ := strconv.ParseInt(m[1], 10, 64)
			colno, _ := strconv.Atoi(m[2])
			b := BadRow{Row: row, Column: m[2], Type: strings.TrimSpace(m[3]), Reason: strings.TrimSpace(m[4])}
			if colno > 0 && colno <= len(cols) {
				b.Column = cols[colno-1].name
			}
			b.Line = lineOf.lineOf(row)
			bad = append(bad, b)
		}
	}
	return bad
}

// describeBad gives the bad rows for an error message or a WARNING line:
// the row, the CSV line, the column, the type and the error class, never
// the field content. LOG PRIVACY and EXCEPTION PRIVACY (review of jdbc
// #1117): the server reason can quote the field ('bad integer, "4111..."'),
// so the full reason goes only to BadRows and to the DEBUG log.
func describeBad(bad []BadRow) string {
	var parts []string
	for i, b := range bad {
		if i == 10 {
			break
		}
		line := ""
		if b.Line > 0 {
			line = fmt.Sprintf(" line %d", b.Line)
		}
		part := fmt.Sprintf("row %d%s (column %s, %s)", b.Row, line, b.Column, b.Type)
		if k := badRowErrorClass(b.Reason); k != "" {
			part += ": " + k
		}
		parts = append(parts, part)
	}
	s := strings.Join(parts, "; ")
	if len(bad) > 10 {
		s += fmt.Sprintf("; and %d more", len(bad)-10)
	}
	return s
}
