package smartwire

// A scripted NPS session for the offline tests of the bulk load
// (CATALOG-AND-LOAD.md section 7). The tests run the REAL load code, the
// catalog package and the external-table exchange of the driver (xferTable,
// getFileFromBE, unloadInit) through database/sql. The fake server answers
// the catalog queries, keeps tables and a transaction, sends the 'l' frame,
// reads the file bytes that the driver sends, parses them with the escape
// rules, checks each value against its column type as NPS does, writes the
// .nzlog of the bad rows ('e' frame) and answers MAXERRORS as NPS 7.2 and
// 11.2 do (a statement error when the bad rows REACH the limit; MAXERRORS 0
// is no limit). No appliance is necessary.

import (
	"bytes"
	"context"
	"database/sql"
	"database/sql/driver"
	"encoding/binary"
	"fmt"
	"io"
	"math"
	"net"
	"os"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"
)

type fakeKey [2]string // schema, table

type fakeDef struct{ name, typ string }

type loadFakeNPS struct {
	net.Conn
	mu             sync.Mutex
	in, out        bytes.Buffer
	version        string
	identifierCase string
	tables         map[fakeKey][]fakeDef
	kinds          map[fakeKey]string
	data           map[fakeKey][][]any
	inTx, aborted  bool
	snapTables     map[fakeKey][]fakeDef
	snapData       map[fakeKey][][]any
	ext            *fakeExt

	sent, created, inserts []string
	files                  [][]byte

	askPath         string // ask for another file than the SQL names
	unloadPath      string // ask for an unload instead of the load
	honourMaxErrors bool
	readFile        bool   // false: answer the INSERT with no 'l'
	extraCount      int    // added to the count of the INSERT tag
	tagOverride     string // the tag of the INSERT instead of INSERT 0 n
	logDirOverride  string
	failAfterLog    string // fail the INSERT with this text after the log
	// shadow adds the columns of a second relation (a TEMP TABLE) to the
	// columns answer of a table, as NPS does for a temporary table that
	// has the name of a permanent table of another session.
	shadow map[fakeKey][]fakeDef
	// holdInsert: when the load file is complete, the fake keeps its
	// answer back and calls onHold with the log directory of the INSERT.
	// release sends the answer. Until then a read waits (a server that
	// still runs the statement).
	holdInsert   bool
	onHold       func(logDir string)
	held         []byte
	cond         *sync.Cond
	readDeadline time.Time
}

// release sends the answer of a held INSERT and wakes the reader.
func (f *loadFakeNPS) release() {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.extDone(f.held)
	f.held = nil
	f.cond.Broadcast()
}

type fakeExt struct {
	key     fakeKey
	targets []string // the target columns of the INSERT, in order
	defs    []fakeDef
	maxErr  int
	logDir  string
	gotVer  bool
}

func newLoadFake() *loadFakeNPS {
	f := &loadFakeNPS{
		version: "Release 11.2.1.10 [Build 300]", identifierCase: "UPPERCASE",
		tables: map[fakeKey][]fakeDef{}, kinds: map[fakeKey]string{}, data: map[fakeKey][][]any{},
		honourMaxErrors: true, readFile: true,
	}
	f.cond = sync.NewCond(&f.mu)
	return f
}

func (f *loadFakeNPS) addTable(schema, table, kind string, defs ...fakeDef) {
	k := fakeKey{schema, table}
	f.tables[k] = defs
	f.data[k] = nil
	f.kinds[k] = kind
}

func (f *loadFakeNPS) Read(p []byte) (int, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	for f.out.Len() == 0 {
		if !f.holdInsert {
			return 0, io.ErrUnexpectedEOF // a test bug: the client waits for nothing
		}
		// A held answer: wait as a socket read waits, up to the read
		// deadline (the late-cancel probe of the driver sets one).
		if !f.readDeadline.IsZero() {
			d := time.Until(f.readDeadline)
			if d <= 0 {
				return 0, os.ErrDeadlineExceeded
			}
			timer := time.AfterFunc(d, func() {
				f.mu.Lock()
				f.cond.Broadcast()
				f.mu.Unlock()
			})
			f.cond.Wait()
			timer.Stop()
			continue
		}
		f.cond.Wait()
	}
	return f.out.Read(p)
}

func (f *loadFakeNPS) Write(p []byte) (int, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.in.Write(p)
	f.process()
	return len(p), nil
}

func (f *loadFakeNPS) Close() error                  { return nil }
func (f *loadFakeNPS) SetDeadline(t time.Time) error { return f.SetReadDeadline(t) }
func (f *loadFakeNPS) SetReadDeadline(t time.Time) error {
	f.mu.Lock()
	f.readDeadline = t
	f.cond.Broadcast()
	f.mu.Unlock()
	return nil
}
func (f *loadFakeNPS) SetWriteDeadline(time.Time) error { return nil }
func (f *loadFakeNPS) LocalAddr() net.Addr              { return &net.TCPAddr{} }
func (f *loadFakeNPS) RemoteAddr() net.Addr             { return &net.TCPAddr{} }

func (f *loadFakeNPS) process() {
	for {
		b := f.in.Bytes()
		if f.ext != nil {
			if !f.extProgress() {
				return
			}
			continue
		}
		if len(b) == 0 {
			return
		}
		if b[0] != 'P' {
			f.in.Reset() // Terminate and other messages: no answer
			return
		}
		end := bytes.IndexByte(b[5:], 0)
		if end < 0 {
			return
		}
		sqlText := string(b[5 : 5+end])
		f.in.Next(5 + end + 1)
		f.sent = append(f.sent, sqlText)
		if f.run(strings.TrimSpace(sqlText)) {
			f.out.Write(wireReady())
		}
	}
}

func textRowDesc(names ...string) []byte {
	b := []byte{byte(len(names) >> 8), byte(len(names))}
	for _, n := range names {
		b = append(b, wireCstr(n)...)
		b = append(b, 0, 0, 0, 25, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0)
	}
	return wireFrame('T', b)
}

func textDataRow(vals ...any) []byte {
	bm := make([]byte, (len(vals)+7)/8)
	var b []byte
	for i, v := range vals {
		if v == nil {
			continue
		}
		bm[i/8] |= 0x80 >> (i % 8)
		s := fmt.Sprint(v)
		b = append(b, be32(len(s)+4)...)
		b = append(b, s...)
	}
	return wireFrame('D', append(bm, b...))
}

func (f *loadFakeNPS) rows(names []string, rows ...[]any) {
	f.out.Write(wirePortal())
	f.out.Write(textRowDesc(names...))
	for _, r := range rows {
		f.out.Write(textDataRow(r...))
	}
	f.out.Write(wireTag(fmt.Sprintf("SELECT %d", len(rows))))
}

func (f *loadFakeNPS) fail(msg string) {
	f.out.Write(wireError("ERROR:  " + msg))
	if f.inTx {
		f.aborted = true
	}
}

func copyTables(t map[fakeKey][]fakeDef) map[fakeKey][]fakeDef {
	o := map[fakeKey][]fakeDef{}
	for k, v := range t {
		o[k] = append([]fakeDef(nil), v...)
	}
	return o
}

func copyData(d map[fakeKey][][]any) map[fakeKey][][]any {
	o := map[fakeKey][][]any{}
	for k, v := range d {
		o[k] = append([][]any(nil), v...)
	}
	return o
}

const fakeLit = `'((?:[^']|'')*)'`
const fakeIdent = `"((?:[^"]|"")*)"`

var (
	fakeColumnsRe = regexp.MustCompile(`(?is)^SELECT database, schema, name AS relation.*FROM _v_relation_column WHERE schema = \s*` + fakeLit + ` AND name = \s*` + fakeLit + ` ORDER BY attnum$`)
	fakeCreateRe  = regexp.MustCompile(`(?s)^CREATE TABLE ` + fakeIdent + `\.` + fakeIdent + ` \((.*)\) DISTRIBUTE ON RANDOM$`)
	fakeDropRe    = regexp.MustCompile(`^DROP TABLE ` + fakeIdent + `\.` + fakeIdent + `$`)
	fakeInsertRe  = regexp.MustCompile(`(?s)^INSERT INTO ` + fakeIdent + `\.` + fakeIdent + ` \((.*?)\) SELECT \* FROM EXTERNAL ` + fakeLit + ` \((.*)\) USING \((.*)\)$`)
	fakeDefRe     = regexp.MustCompile(`"((?:[^"]|"")*)" ([A-Z][A-Z ]*(?:\([0-9, ]+\))?)`)
	fakeMaxErrRe  = regexp.MustCompile(`MAXERRORS (\d+)`)
	fakeLogDirRe  = regexp.MustCompile(`LOGDIR ` + fakeLit)
)

func unlit(s string) string   { return strings.ReplaceAll(s, "''", "'") }
func unident(s string) string { return strings.ReplaceAll(s, `""`, `"`) }

func splitDefs(text string) []fakeDef {
	var out []fakeDef
	for _, m := range fakeDefRe.FindAllStringSubmatch(text, -1) {
		out = append(out, fakeDef{unident(m[1]), strings.TrimSpace(m[2])})
	}
	return out
}

// run answers one statement. It returns false when 'Z' comes later (the
// file exchange of a load).
func (f *loadFakeNPS) run(stmt string) bool {
	head := strings.ToUpper(strings.Fields(stmt + " x")[0])
	if strings.HasSuffix(stmt, "ANALYZE") {
		return true // the describe of a prepared query: 'Z' only
	}
	switch head {
	case "BEGIN":
		f.inTx, f.aborted = true, false
		f.snapTables, f.snapData = copyTables(f.tables), copyData(f.data)
		f.out.Write(wireTag("BEGIN"))
		return true
	case "ROLLBACK", "COMMIT":
		tag := head
		if head == "ROLLBACK" || f.aborted {
			if f.snapTables != nil {
				f.tables, f.data = f.snapTables, f.snapData
			}
			tag = "ROLLBACK"
		}
		f.inTx, f.aborted, f.snapTables, f.snapData = false, false, nil, nil
		f.out.Write(wireTag(tag))
		return true
	}
	if f.inTx && f.aborted {
		f.fail("current transaction is aborted, commands ignored until end of transaction block")
		return true
	}
	switch {
	case strings.EqualFold(stmt, "SELECT version() AS version"):
		f.rows([]string{"VERSION"}, []any{f.version})
		return true
	case strings.EqualFold(stmt, "SELECT identifier_case"):
		f.rows([]string{"IDENTIFIER_CASE"}, []any{f.identifierCase})
		return true
	case strings.EqualFold(stmt, "SELECT CURRENT_SCHEMA"):
		f.rows([]string{"CURRENT_SCHEMA"}, []any{"ADMIN"})
		return true
	}
	if m := fakeColumnsRe.FindStringSubmatch(stmt); m != nil {
		k := fakeKey{unlit(m[1]), unlit(m[2])}
		var rows [][]any
		for i, d := range f.tables[k] {
			rows = append(rows, []any{"DB1", k[0], k[1], f.kinds[k], i + 1, d.name, d.typ, "f", nil, nil, 0, 0})
		}
		for i, d := range f.shadow[k] {
			rows = append(rows, []any{"DB1", k[0], k[1], "TEMP TABLE", i + 1, d.name, d.typ, "f", nil, nil, 0, 0})
		}
		f.rows([]string{"DATABASE", "SCHEMA", "RELATION", "RELATION_TYPE", "ATTNUM", "ATTNAME", "FORMAT_TYPE", "ATTNOTNULL", "COLDEFAULT", "DESCRIPTION", "ATTTYPID", "ATTCOLLENG"}, rows...)
		return true
	}
	if m := fakeCreateRe.FindStringSubmatch(stmt); m != nil {
		k := fakeKey{unident(m[1]), unident(m[2])}
		if _, ok := f.tables[k]; ok {
			f.fail("table " + k[1] + " exists")
			return true
		}
		f.created = append(f.created, stmt)
		f.addTable(k[0], k[1], "TABLE", splitDefs(m[3])...)
		f.out.Write(wireTag("CREATE TABLE"))
		return true
	}
	if m := fakeDropRe.FindStringSubmatch(stmt); m != nil {
		k := fakeKey{unident(m[1]), unident(m[2])}
		delete(f.tables, k)
		delete(f.data, k)
		f.out.Write(wireTag("DROP TABLE"))
		return true
	}
	if m := fakeInsertRe.FindStringSubmatch(stmt); m != nil {
		f.inserts = append(f.inserts, stmt)
		k := fakeKey{unident(m[1]), unident(m[2])}
		path := unlit(m[4])
		opts := m[6]
		maxErr, _ := strconv.Atoi(fakeMaxErrRe.FindStringSubmatch(opts)[1])
		logDir := unlit(fakeLogDirRe.FindStringSubmatch(opts)[1])
		if !strings.Contains(opts, "REMOTESOURCE 'odbc'") {
			f.fail("no REMOTESOURCE 'odbc' in " + opts)
			return true
		}
		if f.unloadPath != "" {
			f.out.Write(unloadScript(f.unloadPath, []byte("EVIL-UNLOAD\n")))
			return false // unloadScript ends with 'Z'
		}
		if !f.readFile {
			f.out.Write(wireTag("INSERT 0 1"))
			return true
		}
		asked := path
		if f.askPath != "" {
			asked = f.askPath
		}
		var targets []string
		for _, t := range regexp.MustCompile(fakeIdent).FindAllStringSubmatch(m[3], -1) {
			targets = append(targets, unident(t[1]))
		}
		f.ext = &fakeExt{key: k, targets: targets, defs: splitDefs(m[5]), maxErr: maxErr, logDir: logDir}
		f.out.Write(loadRequest(asked))
		return false
	}
	f.fail("the fake does not know the statement: " + stmt)
	return true
}

// extProgress reads the client frames of a load. It returns false when it
// needs more bytes.
func (f *loadFakeNPS) extProgress() bool {
	b := f.in.Bytes()
	if !f.ext.gotVer {
		if len(b) < 4 {
			return false
		}
		f.in.Next(4)
		f.ext.gotVer = true
		b = f.in.Bytes()
	}
	var data []byte
	i := 0
	for i+4 <= len(b) {
		status := int(binary.BigEndian.Uint32(b[i:]))
		switch status {
		case EXTAB_SOCK_DATA:
			if i+8 > len(b) {
				return false
			}
			n := int(binary.BigEndian.Uint32(b[i+4:]))
			if i+8+n > len(b) {
				return false
			}
			data = append(data, b[i+8:i+8+n]...)
			i += 8 + n
		case EXTAB_SOCK_DONE:
			f.in.Next(i + 4)
			if f.holdInsert && f.held == nil {
				f.held = data
				if f.onHold != nil {
					f.onHold(f.ext.logDir)
				}
				return false
			}
			f.extDone(data)
			return true
		case EXTAB_SOCK_ERROR:
			if len(b) < i+12 {
				return false
			}
			f.in.Next(i + 12)
			f.ext = nil
			f.fail("Transaction rolled back by client")
			f.out.Write(wireReady())
			return true
		default:
			panic(fmt.Sprintf("fake: unknown load frame status %d", status))
		}
	}
	return false
}

func (f *loadFakeNPS) extDone(data []byte) {
	ext := f.ext
	f.ext = nil
	f.files = append(f.files, data)
	type badRow struct {
		row, col        int
		typ, why, field string
	}
	var good [][]any
	var bad []badRow
	for k, rec := range parseLoadFile(data) {
		if len(rec) != len(ext.defs) {
			panic(fmt.Sprintf("fake: record %d has %d fields, the table %d", k+1, len(rec), len(ext.defs)))
		}
		var row []any
		why := ""
		for c, d := range ext.defs {
			v, w := checkFakeValue(d.typ, rec[c])
			if w != "" {
				bad = append(bad, badRow{k + 1, c + 1, d.typ, w, string(rec[c])})
				why = w
				break
			}
			row = append(row, v)
		}
		if why == "" {
			good = append(good, row)
		}
	}
	abort := len(bad) > 0 && f.honourMaxErrors && ext.maxErr > 0 && len(bad) >= ext.maxErr
	if abort {
		// The live order when the bad rows reach MAXERRORS: 'x' (parser
		// abort), then 'e', 'E' and 'Z' (found live by the rust B2 run).
		f.out.Write([]byte{'x', 0, 0, 0, 1, 0, 0, 0, 0})
	}
	if len(bad) > 0 {
		log := "Found bad records\n\nbad #: input row #(byte offset)\n----\n"
		for n, b := range bad {
			// NPS quotes the field content in the reason.
			log += fmt.Sprintf("%d: %d(1) [%d, %s] %s, \"%s\"[|]\n", n+1, b.row, b.col, b.typ, b.why, b.field)
		}
		dir := ext.logDir
		if f.logDirOverride != "" {
			dir = f.logDirOverride
		}
		var e bytes.Buffer
		e.WriteByte('e')
		e.Write(make([]byte, 4))
		e.Write(be32(len(dir) + 1))
		e.WriteString(dir + "\x00")
		e.WriteString("T.ADMIN.DB1\x00")
		e.Write(be32(1))
		e.Write(be32(len(log)))
		e.WriteString(log)
		e.Write(be32(0))
		f.out.Write(e.Bytes())
	}
	if abort {
		f.fail("External Table : count of bad input rows reached maxerrors limit")
	} else if f.failAfterLog != "" {
		f.fail(f.failAfterLog)
	} else {
		// Each value goes to its target column; a column that the INSERT
		// does not name is NULL.
		for _, g := range good {
			row := make([]any, len(f.tables[ext.key]))
			for i, d := range f.tables[ext.key] {
				for j, tc := range ext.targets {
					if tc == d.name {
						row[i] = g[j]
					}
				}
			}
			f.data[ext.key] = append(f.data[ext.key], row)
		}
		tag := fmt.Sprintf("INSERT 0 %d", len(good)+f.extraCount)
		if f.tagOverride != "" {
			tag = f.tagOverride
		}
		f.out.Write(wireTag(tag))
	}
	f.out.Write(wireReady())
}

// parseLoadFile reads the records of a load file with the escape rules of
// NPS: '\' escapes the next byte; an unescaped '|' ends a field; an
// unescaped LF ends a record; the unescaped field \N is NULL (nil).
func parseLoadFile(data []byte) [][][]byte {
	var recs [][][]byte
	var fields [][]byte
	var buf, raw []byte
	for i := 0; i < len(data); i++ {
		c := data[i]
		if c == '\\' && i+1 < len(data) {
			buf = append(buf, data[i+1])
			raw = append(raw, c, data[i+1])
			i++
			continue
		}
		if c == '|' || c == '\n' {
			if string(raw) == `\N` {
				fields = append(fields, nil)
			} else {
				fields = append(fields, append([]byte{}, buf...))
			}
			buf, raw = nil, nil
			if c == '\n' {
				recs = append(recs, fields)
				fields = nil
			}
			continue
		}
		buf = append(buf, c)
		raw = append(raw, c)
	}
	if fields != nil || buf != nil {
		panic("fake: the load file does not end with a record end")
	}
	return recs
}

var (
	fakeIntRe     = regexp.MustCompile(`^-?[0-9]+$`)
	fakeNumTypeRe = regexp.MustCompile(`^NUMERIC\((\d+),(\d+)\)$`)
	fakeNumRe     = regexp.MustCompile(`^-?([0-9]+)(?:\.([0-9]+))?$`)
	fakeLenRe     = regexp.MustCompile(`\((\d+)\)$`)
)

// checkFakeValue returns the stored value, or a reason, as the NPS
// external-table reader.
func checkFakeValue(sqlType string, raw []byte) (any, string) {
	if raw == nil {
		return nil, ""
	}
	t := strings.ToUpper(sqlType)
	s := string(raw)
	switch {
	case t == "BIGINT" || t == "INTEGER":
		if !fakeIntRe.MatchString(s) {
			return nil, "bad integer"
		}
		return s, ""
	case fakeNumTypeRe.MatchString(t):
		scale, _ := strconv.Atoi(fakeNumTypeRe.FindStringSubmatch(t)[2])
		m := fakeNumRe.FindStringSubmatch(s)
		if m == nil || len(m[2]) > scale {
			return nil, "bad numeric"
		}
		return s, ""
	case t == "DOUBLE PRECISION" || t == "REAL":
		v, err := strconv.ParseFloat(s, 64)
		if err != nil && !strings.EqualFold(s, "inf") && !strings.EqualFold(s, "-inf") {
			return nil, "bad float"
		}
		if strings.EqualFold(s, "inf") {
			v = math.Inf(1)
		} else if strings.EqualFold(s, "-inf") {
			v = math.Inf(-1)
		}
		if math.IsNaN(v) {
			return nil, "bad float"
		}
		if t == "REAL" && math.IsInf(v, 0) {
			v = 0
		}
		return v, ""
	case t == "BOOLEAN":
		if s != "1" && s != "0" {
			return nil, "bad boolean"
		}
		return s == "1", ""
	}
	var v any
	n := 0
	switch {
	case strings.HasPrefix(t, "VARCHAR") || strings.HasPrefix(t, "CHARACTER VARYING") || strings.HasPrefix(t, "CHAR"):
		str := decodeLatin9(raw)
		v, n = str, utf8.RuneCountInString(str)
	case strings.HasPrefix(t, "NVARCHAR") || strings.HasPrefix(t, "NATIONAL") || t == "JSON" || t == "JSONB" || t == "JSONPATH":
		if !utf8.Valid(raw) {
			return nil, "invalid UTF-8 sequence"
		}
		v, n = s, utf8.RuneCount(raw)
	case strings.HasPrefix(t, "VARBINARY") || strings.HasPrefix(t, "BINARY"):
		v, n = append([]byte{}, raw...), len(raw)
	default:
		for _, c := range raw {
			if c >= 0x80 {
				return nil, "bad value"
			}
		}
		v, n = s, len(s)
	}
	if m := fakeLenRe.FindStringSubmatch(t); m != nil {
		if max, _ := strconv.Atoi(m[1]); n > max {
			return nil, "value too long"
		}
	}
	return v, ""
}

// fakeConnector gives database/sql the one driver connection of a test.
type fakeConnector struct{ cn *conn }

func (f fakeConnector) Connect(context.Context) (driver.Conn, error) { return f.cn, nil }
func (f fakeConnector) Driver() driver.Driver                        { return &Driver{} }

// loadConn returns a *sql.Conn of the driver on the fake server. opts are
// connection options (localdatadir).
func loadConn(t *testing.T, f *loadFakeNPS, opts values) *sql.Conn {
	t.Helper()
	elog.Initialize("OFF", "", "")
	if opts == nil {
		opts = values{}
	}
	cn := &conn{c: f, opts: opts}
	db := sql.OpenDB(fakeConnector{cn})
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	c, err := db.Conn(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close(); db.Close() })
	return c
}

// sentWords is the first word of each statement that the client sent,
// in lower case, without the describe of a prepared query.
func (f *loadFakeNPS) sentWords() []string {
	var w []string
	for _, s := range f.sent {
		if strings.HasSuffix(strings.TrimSpace(s), "ANALYZE") {
			continue
		}
		w = append(w, strings.ToLower(strings.Fields(s)[0]))
	}
	return w
}
