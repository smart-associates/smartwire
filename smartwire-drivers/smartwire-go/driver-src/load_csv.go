package smartwire

// LoadCSV and its CSV reader (bulk-load.json csv_rules).

import (
	"bufio"
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"math/big"
	"os"
	"sort"
	"strings"
	"unicode/utf8"
)

// csvField is one CSV field. null is true for an unquoted empty field.
type csvField struct {
	s    string
	null bool
}

// csvReader reads the records of a CSV file (csv_rules): a field that
// starts with the quote character is quoted; a doubled quote inside it is
// one quote, and it may hold the delimiter and record ends. After the
// closing quote only the delimiter or a record end may follow. A quote
// inside an unquoted field is data. A record ends at CR LF, LF or CR. A
// line with no characters is skipped. The file is UTF-8; a BOM at the
// start is removed.
type csvReader struct {
	r         *bufio.Reader
	path      string
	delim     rune
	quote     rune
	hasQuote  bool
	skipEmpty bool
	stripBOM  bool
	line      int64 // the physical line of the next character
	first     bool
}

const (
	csvStart = iota
	csvUnquoted
	csvQuoted
	csvAfterQuote
)

// lineEnd consumes the LF of a CR LF pair after ch and counts the line.
func (c *csvReader) lineEnd(ch rune) {
	if ch == '\r' {
		if b, err := c.r.Peek(1); err == nil && b[0] == '\n' {
			_, _ = c.r.ReadByte()
		}
	}
	c.line++
}

// next returns the next record and the line where it starts. ok is false
// at the end of the file.
func (c *csvReader) next() (line int64, fields []csvField, ok bool, err error) {
	state := csvStart
	var buf strings.Builder
	wasQuoted := false
	recLine := c.line
	lineStart := true
	for {
		ch, size, rerr := c.r.ReadRune()
		if rerr == io.EOF {
			break
		}
		if rerr != nil {
			return 0, nil, false, fmt.Errorf("LoadCSV: cannot read %q: %w", c.path, rerr)
		}
		if ch == utf8.RuneError && size == 1 {
			return 0, nil, false, loadErr(ErrLoadValue, "LoadCSV: line %d of %q is not UTF-8", c.line, c.path)
		}
		if c.first {
			c.first = false
			if c.stripBOM && ch == '\uFEFF' {
				continue
			}
		}
		if lineStart && state == csvStart && len(fields) == 0 && !wasQuoted && buf.Len() == 0 && c.skipEmpty && (ch == '\r' || ch == '\n') {
			// A line with no characters.
			c.lineEnd(ch)
			recLine = c.line
			continue
		}
		lineStart = false
		if state == csvQuoted {
			if c.hasQuote && ch == c.quote {
				state = csvAfterQuote
				continue
			}
			buf.WriteRune(ch)
			if ch == '\n' {
				c.line++
			} else if ch == '\r' {
				if b, err := c.r.Peek(1); err != nil || b[0] != '\n' {
					c.line++
				}
			}
			continue
		}
		if state == csvAfterQuote && ch == c.quote {
			buf.WriteRune(ch) // "" inside a quoted field
			state = csvQuoted
			continue
		}
		if ch == c.delim || ch == '\r' || ch == '\n' {
			fields = append(fields, csvField{s: buf.String(), null: buf.Len() == 0 && !wasQuoted})
			buf.Reset()
			wasQuoted, state = false, csvStart
			if ch != c.delim {
				c.lineEnd(ch)
				return recLine, fields, true, nil
			}
			continue
		}
		if state == csvAfterQuote {
			return 0, nil, false, loadErr(ErrLoadArgument, "LoadCSV: line %d: the character U+%04X follows a closing quote", c.line, ch)
		}
		if state == csvStart && c.hasQuote && ch == c.quote {
			state, wasQuoted = csvQuoted, true
			continue
		}
		state = csvUnquoted
		buf.WriteRune(ch)
	}
	if state == csvQuoted {
		return 0, nil, false, loadErr(ErrLoadArgument, "LoadCSV: the quoted field that starts on line %d has no closing quote", recLine)
	}
	if buf.Len() > 0 || len(fields) > 0 || wasQuoted {
		fields = append(fields, csvField{s: buf.String(), null: buf.Len() == 0 && !wasQuoted})
		return recLine, fields, true, nil
	}
	return 0, nil, false, nil
}

// csvLineMap maps the records of a load (1-based) to their CSV lines.
// SPARSE CSV LINE MAP (review of jdbc #1117): one entry per record (8
// bytes a row) breaks a load of 200 million rows. Record r is on line
// r + d, and d changes only after a skipped empty line or a quoted line
// break. So the map keeps one entry for each change of d: from[i] is the
// first record of a run and delta[i] its d.
type csvLineMap struct {
	from, delta []int64
	n           int64 // the number of records
}

// add records the line of the next record.
func (m *csvLineMap) add(line int64) {
	m.n++
	d := line - m.n
	if k := len(m.delta); k == 0 || m.delta[k-1] != d {
		m.from = append(m.from, m.n)
		m.delta = append(m.delta, d)
	}
}

// lineOf returns the CSV line of record r, or 0 when r is not a record.
func (m *csvLineMap) lineOf(r int64) int64 {
	if m == nil || r < 1 || r > m.n {
		return 0
	}
	i := sort.Search(len(m.from), func(i int) bool { return m.from[i] > r }) - 1
	return r + m.delta[i]
}

// LoadCSV loads a CSV file into a table (CATALOG-AND-LOAD.md 7.1) through
// one external-table INSERT. opts may be nil.
//
// The file is UTF-8. By default the first record names the columns;
// opts.Columns replaces those names. An unquoted empty field is NULL and a
// quoted empty field ("") is the empty string. For a new table the type of
// each column comes from the text rules and the type rules of
// bulk-load.json: the load reads EVERY row of the file before it decides.
// The values go to the server as their CSV text. A bad row names its CSV
// line. The transaction rules are those of LoadRows.
func LoadCSV(ctx context.Context, c *sql.Conn, table, path string, opts *CSVOptions) (*LoadResult, error) {
	const label = "LoadCSV"
	var o CSVOptions
	if opts != nil {
		o = *opts
	}
	job, err := newLoadJob(label, table, &o.LoadOptions)
	if err != nil {
		return nil, err
	}
	if o.Delimiter == 0 {
		o.Delimiter = ','
	}
	if o.Quote == 0 {
		o.Quote = '"'
	}
	for what, ch := range map[string]rune{"Delimiter": o.Delimiter, "Quote": o.Quote} {
		if what == "Quote" && o.NoQuote {
			continue
		}
		if !utf8.ValidRune(ch) || ch == '\r' || ch == '\n' {
			return nil, loadErr(ErrLoadArgument, "%s: %s must be one character, not CR or LF (got %q)", label, what, ch)
		}
	}
	if !o.NoQuote && o.Quote == o.Delimiter {
		return nil, loadErr(ErrLoadArgument, "%s: the quote and the delimiter must differ", label)
	}
	doc, err := loadDocument()
	if err != nil {
		return nil, err
	}
	rules := doc.CSVRules
	if !strings.EqualFold(rules.Encoding, "utf-8") {
		return nil, loadErr(ErrLoadRules, "bulk-load.json: csv_rules.encoding %q is not supported (this driver reads utf-8)", rules.Encoding)
	}
	// records calls fn for each data record of the file. Each pass reads
	// the file again: no record is kept in memory.
	records := func(fn func(line int64, fields []csvField) error) error {
		f, err := os.Open(path)
		if err != nil {
			return fmt.Errorf("%s: cannot open %q: %w", label, path, err)
		}
		defer f.Close()
		r := &csvReader{r: bufio.NewReaderSize(f, 1<<16), path: path, delim: o.Delimiter, quote: o.Quote,
			hasQuote: !o.NoQuote, skipEmpty: rules.SkipEmptyLines, stripBOM: rules.StripBOM, line: 1, first: true}
		header := !o.NoHeader
		for {
			line, fields, ok, err := r.next()
			if err != nil {
				return err
			}
			if !ok {
				if header {
					return loadErr(ErrLoadArgument, "%s: %q has no header line", label, path)
				}
				return nil
			}
			if header {
				header = false
				if err := fn(-line, fields); err != nil {
					return err
				}
				continue
			}
			if err := fn(line, fields); err != nil {
				return err
			}
		}
	}
	if !o.NoHeader {
		// Read the header once to name the columns.
		errStop := errors.New("stop")
		err := records(func(line int64, fields []csvField) error {
			if line > 0 {
				return errStop
			}
			if job.given == nil {
				for _, f := range fields {
					if f.null || f.s == "" {
						return loadErr(ErrLoadArgument, "%s: the header on line %d has an empty name", label, -line)
					}
					// The name checks run before any statement.
					if err := checkLoadName("a column name", f.s); err != nil {
						return err
					}
					job.names = append(job.names, f.s)
				}
			}
			return errStop
		})
		if err != nil && err != errStop {
			return nil, err
		}
	}
	job.conflictKind = rules.ConflictKind
	checked := func(line int64, fields []csvField, cols []*loadCol) error {
		if len(fields) != len(cols) {
			return loadErr(ErrLoadArgument, "%s: line %d has %d fields, and %d columns are loaded", label, line, len(fields), len(cols))
		}
		return nil
	}
	job.pass1 = func(cols []*loadCol) (int64, error) {
		tr, err := doc.textRules(job.version)
		if err != nil {
			return 0, err
		}
		var n int64
		err = records(func(line int64, fields []csvField) error {
			if line < 0 {
				return nil // the header
			}
			n++
			if err := checked(line, fields, cols); err != nil {
				return err
			}
			for i, col := range cols {
				f := fields[i]
				if f.null {
					continue
				}
				kind, err := tr.kind(f.s)
				if err != nil {
					return err
				}
				var val any = f.s
				switch kind {
				case kindInteger:
					v, _ := new(big.Int).SetString(f.s, 10)
					val = v
				case kindDecimal:
					val, _, _, _ = parseDecimalText(f.s)
				}
				text := f.s
				col.observe(kind, val, &text)
			}
			return nil
		})
		return n, err
	}
	job.pass2 = func(cols []*loadCol, w *loadWriter, out *bufio.Writer) (int64, error) {
		var n int64
		var rec []byte
		job.lineOf = &csvLineMap{}
		err := records(func(line int64, fields []csvField) error {
			if line < 0 {
				return nil
			}
			if err := checked(line, fields, cols); err != nil {
				return err
			}
			rec = rec[:0]
			for i, col := range cols {
				var v any
				if !fields[i].null {
					v = fields[i].s
				}
				if i > 0 {
					rec = append(rec, w.delim...)
				}
				var err error
				if rec, err = w.field(rec, col, v); err != nil {
					if errors.Is(err, ErrLoadRules) {
						return err
					}
					return &loadError{kind: ErrLoadValue, msg: fmt.Sprintf("%s: row %d (line %d), column %s: %v", label, n+1, line, col.name, err)}
				}
			}
			rec = append(rec, w.end...)
			if _, err := out.Write(rec); err != nil {
				return err
			}
			job.lineOf.add(line)
			n++
			return nil
		})
		return n, err
	}
	return job.run(ctx, c)
}
