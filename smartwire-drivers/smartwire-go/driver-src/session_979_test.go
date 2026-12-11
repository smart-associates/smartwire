package smartwire

import (
	"bytes"
	"context"
	"database/sql/driver"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"math"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/oid"
)

// #979: the session settings of docs/session-settings.md, read from the
// shared catalog that the driver embeds.

// sessionTestEnv replaces the process environment that resolveSession reads
// and makes the current user the "root" of the trust check, so the tests
// run as any user.
func sessionTestEnv(t *testing.T, kv ...string) {
	t.Helper()
	oldEnv, oldUID := sessionEnv, machineFileOwnerUID
	sessionEnv = func() []string { return kv }
	machineFileOwnerUID = os.Geteuid()
	t.Cleanup(func() { sessionEnv, machineFileOwnerUID = oldEnv, oldUID })
}

// noSessionFiles is an environment with no machine file, no user file and
// no site catalog, so the host files never reach a test.
func noSessionFiles(t *testing.T) []string {
	dir := t.TempDir()
	return []string{
		envSessionMachine + "=" + filepath.Join(dir, "none-machine.conf"),
		envSessionUser + "=" + filepath.Join(dir, "none-user.conf"),
	}
}

// writeSessionFile writes a session file with mode 0644 (the umask can not
// add group or world write).
func writeSessionFile(t *testing.T, path, text string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, 0o644); err != nil {
		t.Fatal(err)
	}
}

func shippedIndex(t *testing.T) map[string]*sessionRow {
	t.Helper()
	idx, err := loadSessionCatalog(func(string) string { return "" })
	if err != nil {
		t.Fatal(err)
	}
	return idx
}

// The CI copy gate: the embedded catalog is the shared file, byte for byte.
// A change of smartwire-drivers/session-settings.json fails this test until
// the Go copy is updated with it.
func TestSessionCatalogCopyIsTheSharedFile979(t *testing.T) {
	shared, err := os.ReadFile(filepath.Join("..", "..", "session-settings.json"))
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(shared, sessionCatalogJSON) {
		t.Fatal("driver-src/session-settings.json differs from smartwire-drivers/session-settings.json: copy the shared file")
	}
	rows, err := shippedSessionRows()
	if err != nil || len(rows) == 0 {
		t.Fatalf("the shipped catalog: %d rows, %v", len(rows), err)
	}
}

func TestSessionValueTypes979(t *testing.T) {
	idx := shippedIndex(t)
	for _, tc := range []struct {
		name, value, literal, err string
	}{
		{"show_deleted_records", " On ", "TRUE", ""},
		{"show_deleted_records", "no", "FALSE", ""},
		{"show_deleted_records", "maybe", "", "is not true/false"},
		{"inlist_threshold", "2", "2", ""},
		{"inlist_threshold", "1", "", "less than the minimum 2"},
		{"inlist_threshold", "2147483647", "2147483647", ""},
		{"inlist_threshold", "2147483648", "", "more than the maximum"},
		{"inlist_threshold", "1e3", "", "not a decimal integer"},
		{"inlist_threshold", "99999999999999999999", "", "does not fit"},
		{"query_timeout", "2147483", "2147483", ""},
		{"query_timeout", "2147484", "", "more than the maximum"},
		{"factrel_size_threshold", "1000", "1000", ""},
		{"factrel_size_threshold", "999.5", "", "less than the minimum 1000"},
		{"factrel_size_threshold", "1e15", "1e15", ""},
		{"factrel_size_threshold", "1.5e20", "1.5e20", ""},
		{"factrel_size_threshold", "123456.0", "123456", ""},
		{"factrel_size_threshold", "1e999", "", "not a finite number"},
		{"factrel_size_threshold", "0x10", "", "not a decimal number"},
		{"priority", "high", "HIGH", ""},
		{"priority", "urgent", "", "is not one of LOW, NORMAL, HIGH, CRITICAL"},
		{"client_application_name", "x'; DROP TABLE t; --", "'x''; DROP TABLE t; --'", ""},
		{"client_application_name", "café", "", "only printable ASCII"},
		{"client_application_name", "a\nb", "", "only printable ASCII"},
		{"client_application_name", strings.Repeat("a", 512), "'" + strings.Repeat("a", 512) + "'", ""},
		{"client_application_name", strings.Repeat("a", 513), "", "more than the maximum 512"},
		{"time_zone", "utc", "'UTC'", ""},
		{"time_zone", "ETC/UTC", "'Etc/UTC'", ""},
		{"time_zone", "+02:00", "", "is an offset"},
		{"time_zone", "UTC+2", "", "is an offset"},
		{"time_zone", "Etc/GMT+2", "", "is an offset"},
		{"time_zone", "local", "", "not a time zone name"},
		{"time_zone", "Mars/Olympus_Mons", "", "not a time zone name that this client knows"},
	} {
		r, err := lookupSetting(idx, tc.name, "test")
		if err != nil {
			t.Fatal(err)
		}
		_, lit, err := sessionLiteral(r, tc.value, "test")
		switch {
		case tc.err == "" && err != nil:
			t.Errorf("%s=%q: %v", tc.name, tc.value, err)
		case tc.err == "" && lit != tc.literal:
			t.Errorf("%s=%q: literal %s, want %s", tc.name, tc.value, lit, tc.literal)
		case tc.err != "" && (err == nil || !strings.Contains(err.Error(), tc.err)):
			t.Errorf("%s=%q: error %v, want %q", tc.name, tc.value, err, tc.err)
		case tc.err != "" && !strings.Contains(err.Error(), "(from test)"):
			t.Errorf("%s=%q: the error does not name the source: %v", tc.name, tc.value, err)
		}
	}
}

// A zone name in any case gives the canonical spelling. The test needs the
// zone database of the client; Go has it in GOROOT when the host has none.
func TestSessionTimezoneCanonical979(t *testing.T) {
	if len(sessionZoneIndex()) == 0 {
		t.Skip("no time zone database on this client")
	}
	got, err := sessionTimezone("europe/warsaw")
	if err != nil || got != "Europe/Warsaw" {
		t.Fatalf("europe/warsaw: %q, %v", got, err)
	}
}

func TestSessionNumberLiteral979(t *testing.T) {
	for f, want := range map[float64]string{1e15: "1e15", 1.5e20: "1.5e20", 1e-7: "1e-7", 2000: "2000", -5: "-5", 0.25: "2.5e-1"} {
		if got := sessionNumberLiteral(f); got != want {
			t.Errorf("%v: %s, want %s", f, got, want)
		}
	}
}

func TestSessionUnknownAndInactive979(t *testing.T) {
	sessionTestEnv(t, noSessionFiles(t)...)
	_, err := resolveSession(values{"session.no_such_thing": "1"})
	if err == nil || !strings.Contains(err.Error(), "unknown session setting 'no_such_thing' (from connection string session.*)") {
		t.Fatalf("unknown: %v", err)
	}
	_, err = resolveSession(values{"session.datestyle": "ISO"})
	if err == nil || !strings.Contains(err.Error(), "session setting 'datestyle' is not enabled: ") || strings.Contains(err.Error(), "enabled: None") {
		t.Fatalf("inactive: %v", err)
	}
}

func TestSessionGivenTwice979(t *testing.T) {
	sessionTestEnv(t, noSessionFiles(t)...)
	_, err := resolveSession(values{"session.time_zone": "UTC", "session.timezone": "UTC"})
	if err == nil || !strings.Contains(err.Error(), "is given twice in connection string session.*") {
		t.Fatalf("alias and name in one source: %v", err)
	}
}

// Environment and connection string, with the rule_order of the result and
// the source in each setting.
func TestSessionEnvAndDSN979(t *testing.T) {
	env := append(noSessionFiles(t),
		"SMARTWIRE_SESSION_PRIORITY=low",
		"SMARTWIRE_SESSION_CLIENT_USER_ID=from-env",
		"OTHER=1")
	sessionTestEnv(t, env...)
	got, err := resolveSession(values{"session.priority": "high", "session.application-name": "app", "session.time_zone": "utc"})
	if err != nil {
		t.Fatal(err)
	}
	var stmts, srcs []string
	for _, s := range got {
		stmts = append(stmts, s.statement())
		srcs = append(srcs, s.source)
	}
	want := []string{"SET TIME ZONE 'UTC'", "SET CLIENT_APPLICATION_NAME TO 'app'", "SET CLIENT_USER_ID TO 'from-env'", "ALTER SESSION SET PRIORITY TO HIGH"}
	if strings.Join(stmts, "|") != strings.Join(want, "|") {
		t.Fatalf("statements %q, want %q", stmts, want)
	}
	if srcs[2] != "environment SMARTWIRE_SESSION_*" || srcs[3] != "connection string session.*" {
		t.Fatalf("sources %q", srcs)
	}
}

// A site catalog switches a shipped row off and adds a row: the behaviour
// changes with a data change only.
func TestSessionSiteCatalog979(t *testing.T) {
	var doc struct {
		Settings []map[string]interface{} `json:"settings"`
	}
	if err := json.Unmarshal(sessionCatalogJSON, &doc); err != nil {
		t.Fatal(err)
	}
	for _, r := range doc.Settings {
		if r["name"] == "time_zone" {
			r["is_active"] = false
			r["reason_excluded"] = "this site keeps the server zone"
		}
	}
	doc.Settings = append(doc.Settings, map[string]interface{}{
		"rule_order": 300, "name": "site_threshold", "aliases": []string{}, "apply": "set",
		"sql_template": "SET SITE_THRESHOLD TO {value}", "type": "int", "min": 1, "max": 9, "is_active": true,
	})
	dir := t.TempDir()
	site := filepath.Join(dir, "site.json")
	data, _ := json.Marshal(doc)
	writeSessionFile(t, site, string(data))
	sessionTestEnv(t, append(noSessionFiles(t), envSessionCatalog+"="+site)...)

	_, err := resolveSession(values{"session.time_zone": "UTC"})
	if err == nil || !strings.Contains(err.Error(), "is not enabled: this site keeps the server zone") {
		t.Fatalf("switched-off row: %v", err)
	}
	got, err := resolveSession(values{"session.site_threshold": "5"})
	if err != nil || len(got) != 1 || got[0].statement() != "SET SITE_THRESHOLD TO 5" {
		t.Fatalf("added row: %v, %v", got, err)
	}
}

func TestSessionCatalogLoadRules979(t *testing.T) {
	row := func(extra string) string {
		return `{"settings":[{"rule_order":1,"name":"x","apply":"set","type":"int","is_active":true` + extra + `}]}`
	}
	for _, tc := range []struct{ src, err string }{
		{row(`,"sql_template":"SET X TO {value}; DROP TABLE t"`), `must not contain ";"`},
		{row(`,"sql_template":"SET X TO '{value}'"`), `must not contain "'"`},
		{row(`,"sql_template":"SET X TO {value} {value}"`), "exactly once"},
		{row(`,"sql_template":"DROP TABLE {value}"`), "must start with SET"},
		{row(`,"sql_template":"SET X TO {value} -- c"`), `must not contain "--"`},
		{`{"settings":[{"rule_order":1,"name":"y","apply":"client","type":"int","is_active":true}]}`, "apply=client is not implemented"},
		{`{"settings":[{"rule_order":1,"name":"e","apply":"set","sql_template":"SET E TO {value}","type":"enum","allowed":["A B"],"is_active":true}]}`, "is not a plain word"},
		{`{"settings":[{"name":"z","apply":"set","is_active":true}]}`, "needs name, rule_order"},
		{`{"other":[]}`, "has no 'settings' list"},
	} {
		if _, err := parseSessionCatalog([]byte(tc.src), "t"); err == nil || !strings.Contains(err.Error(), tc.err) {
			t.Errorf("%s: %v, want %q", tc.src, err, tc.err)
		}
	}
}

func TestSessionINIRules979(t *testing.T) {
	for _, tc := range []struct{ text, err string }{
		{"[default]\npriority = low\nPRIORITY = high\n", "key 'priority' is given again"},
		{"[default]\n[default]\n", "section [default] is given again"},
		{"priority = low\n", "no [section] header"},
		{"[default]\npriority low\n", "not 'key = value'"},
	} {
		if _, err := parseSessionINI(tc.text, "/f", "user"); err == nil || !strings.Contains(err.Error(), tc.err) {
			t.Errorf("%q: %v, want %q", tc.text, err, tc.err)
		}
	}
	secs, err := parseSessionINI("# c\n; c\n[H:5480/DB]\nclient_user_id = a:b = c\n", "/f", "user")
	if err != nil || len(secs) != 1 || secs[0].keys[0].value != "a:b = c" {
		t.Fatalf("%+v %v", secs, err)
	}
	if !sectionMatches("nps.example.test:05480/salesdb", "NPS.example.test", "5480", "SALESDB") || sectionMatches("h:5481/db", "h", "5480", "db") {
		t.Fatal("sectionMatches")
	}
}

func TestSessionWindowsACLVerdict979(t *testing.T) {
	const admins, system, users, me = "S-1-5-32-544", "S-1-5-18", "S-1-5-32-545", "S-1-5-21-1-2-3-1001"
	read := uint32(0x120089)
	write := uint32(0x2)
	for _, tc := range []struct {
		name, trust, owner string
		aces               []aceInfo
		null               bool
		want               string
	}{
		{"admin owned, users read", "machine", admins, []aceInfo{{aceAllowed, 0, system, 0x1f01ff, true}, {aceAllowed, 0, users, read, true}}, false, ""},
		{"users may write", "machine", admins, []aceInfo{{aceAllowed, 0, users, write, true}}, false, "S-1-5-32-545 may write"},
		{"generic write", "machine", admins, []aceInfo{{aceAllowed, 0, users, 0x40000000, true}}, false, "may write"},
		{"user owned machine file", "machine", me, nil, false, "is owned by " + me},
		{"null DACL", "machine", admins, nil, true, "no DACL"},
		{"deny entry is no grant", "machine", admins, []aceInfo{{aceDenied, 0, users, write, true}}, false, ""},
		{"inherit-only entry", "machine", admins, []aceInfo{{aceAllowed, aceInheritOnly, users, write, true}}, false, ""},
		{"unknown entry type", "machine", admins, []aceInfo{{9, 0, "", 0, false}}, false, "cannot check"},
		{"user file of the user", "user", me, []aceInfo{{aceAllowed, 0, me, 0x1f01ff, true}}, false, ""},
		{"user file, other user writes", "user", me, []aceInfo{{aceAllowed, 0, users, write, true}}, false, "may write"},
	} {
		got := windowsACLVerdict(tc.trust, tc.owner, tc.aces, tc.null, me)
		if (tc.want == "") != (got == "") || !strings.Contains(got, tc.want) {
			t.Errorf("%s: %q, want %q", tc.name, got, tc.want)
		}
	}
}

func TestSessionPosixTrustVerdict979(t *testing.T) {
	defer func(u int) { machineFileOwnerUID = u }(machineFileOwnerUID)
	machineFileOwnerUID = 0
	for _, tc := range []struct {
		trust   string
		regular bool
		perm    os.FileMode
		uid     int
		want    string
	}{
		{"machine", true, 0o644, 0, ""},
		{"machine", true, 0o664, 0, "group-writable"},
		{"machine", true, 0o646, 0, "world-writable"},
		{"machine", true, 0o644, 1000, "owned by uid 1000, not root"},
		{"user", true, 0o600, 1000, ""},
		{"user", true, 0o600, 0, ""},
		{"user", true, 0o600, 1001, "not the current user"},
		{"user", false, 0o600, 1000, "not a regular file"},
	} {
		got := posixTrustVerdict(tc.trust, tc.regular, tc.perm, tc.uid, 1000)
		if (tc.want == "") != (got == "") || !strings.Contains(got, tc.want) {
			t.Errorf("%+v: %q", tc, got)
		}
	}
}

// closeConn records Close on top of a scripted server answer.
type closeConn struct {
	*feedConn
	closed bool
}

func (c *closeConn) Close() error { c.closed = true; return nil }

// A failed SET fails the connection: the error names the setting, the
// server text and the source, and the driver closes the socket.
func TestSessionFailedSetFailsTheConnection979(t *testing.T) {
	sessionTestEnv(t, noSessionFiles(t)...)
	settings, err := resolveSession(values{"session.priority": "critical", "session.time_zone": "UTC"})
	if err != nil {
		t.Fatal(err)
	}
	elog.Initialize("OFF", "", "")
	fc := &closeConn{feedConn: newFeedConn(wireJoin(wireTagReady("SET VARIABLE"),
		wireError("ERROR:  permission denied for PRIORITY CRITICAL\n"), wireReady()))}
	cn := &conn{c: fc}
	err = cn.startSession(settings)
	if err == nil || !strings.Contains(err.Error(), "session setting 'priority' failed") ||
		!strings.Contains(err.Error(), "permission denied") || !strings.Contains(err.Error(), "(from connection string session.*)") {
		t.Fatalf("error: %v", err)
	}
	var se *Error
	if !errors.As(err, &se) || !strings.Contains(se.Message, "permission denied") {
		t.Fatalf("the server error is not kept: %#v", err)
	}
	if !cn.bad || !fc.closed {
		t.Fatalf("bad=%v closed=%v: the failed connection stays open", cn.bad, fc.closed)
	}
	sent := fc.written.String()
	if i, j := strings.Index(sent, "SET TIME ZONE 'UTC'"), strings.Index(sent, "ALTER SESSION SET PRIORITY TO CRITICAL"); i < 0 || j < i {
		t.Fatalf("the statements are not sent in rule_order: %q", sent)
	}
}

// No setting means no round trip; query_timeout is a client setting and
// sends nothing.
func TestSessionClientSettingSendsNothing979(t *testing.T) {
	sessionTestEnv(t, noSessionFiles(t)...)
	settings, err := resolveSession(values{"session.statement_timeout": "7"})
	if err != nil {
		t.Fatal(err)
	}
	cn, fc := scriptedConn()
	if err := cn.startSession(settings); err != nil {
		t.Fatal(err)
	}
	if fc.written.Len() != 0 || cn.queryTimeout != 7*time.Second {
		t.Fatalf("sent %q, queryTimeout %v", fc.written.String(), cn.queryTimeout)
	}
}

func TestSessionDSNKeys979(t *testing.T) {
	if _, err := NewConnector("host=h port=5480 dbname=db user=u password=pw session.time_zone=UTC"); err != nil {
		t.Fatalf("session key after a bare password: %v", err)
	}
	if _, err := NewConnector("postgres://u:pw@h:5480/db?session.priority=low"); err != nil {
		t.Fatalf("session key in a URL: %v", err)
	}
	if _, err := NewConnector("host=h dbname=db user=u session.=1"); err == nil || !strings.Contains(err.Error(), "names no session setting") {
		t.Fatalf("empty session key: %v", err)
	}
	if !isDriverSetting("session.time_zone") {
		t.Fatal("a session key reaches the startup packet")
	}
}

// query_timeout with no cancel key: the statement fails before it is sent.
func TestQueryTimeoutNeedsTheCancelKey979(t *testing.T) {
	cn, fc := scriptedConn()
	cn.queryTimeout = time.Second
	if _, err := cn.QueryContext(context.Background(), "SELECT 1", nil); err == nil || !strings.Contains(err.Error(), "no cancel key") {
		t.Fatalf("QueryContext: %v", err)
	}
	if _, err := cn.ExecContext(context.Background(), "SELECT 1", nil); err == nil || !strings.Contains(err.Error(), "no cancel key") {
		t.Fatalf("ExecContext: %v", err)
	}
	st := &stmt{cn: cn, query: "SELECT ?", paramTyps: make([]oid.Oid, 1)}
	if _, err := st.ExecContext(context.Background(), []driver.NamedValue{{Ordinal: 1, Value: int64(1)}}); err == nil || !strings.Contains(err.Error(), "no cancel key") {
		t.Fatalf("stmt.ExecContext: %v", err)
	}
	if fc.written.Len() != 0 {
		t.Fatalf("sent %q", fc.written.String())
	}
}

// query_timeout fires: the driver sends the cancel request, reads the
// answer to 'Z', names the timeout in the error, and keeps the connection.
// The prepared statement path gets the same timeout.
func TestQueryTimeoutCancelsTheStatement979(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, tc := range []struct {
		name string
		run  func(cn *conn) error
	}{
		{"conn exec", func(cn *conn) error {
			_, err := cn.ExecContext(context.Background(), "CALL long_proc()", nil)
			return err
		}},
		{"stmt exec", func(cn *conn) error {
			st := &stmt{cn: cn, query: "CALL long_proc(?)", paramTyps: make([]oid.Oid, 1)}
			_, err := st.ExecContext(context.Background(), []driver.NamedValue{{Ordinal: 1, Value: int64(1)}})
			return err
		}},
		{"stmt query", func(cn *conn) error {
			st := &stmt{cn: cn, query: "CALL long_proc(?)", paramTyps: make([]oid.Oid, 1)}
			r, err := st.QueryContext(context.Background(), []driver.NamedValue{{Ordinal: 1, Value: int64(1)}})
			if err != nil {
				return err
			}
			defer r.Close()
			return r.Next(make([]driver.Value, 1))
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cancelled := make(chan []byte, 1)
			d := pipeDialer{serve: func(c net.Conn) {
				defer c.Close()
				b := make([]byte, 16)
				io.ReadFull(c, b)
				cancelled <- b
			}}
			cli, srv := net.Pipe()
			serverDone := make(chan error, 1)
			go func() {
				buf := make([]byte, 4096)
				srv.Read(buf) // the long statement; no answer until the cancel
				b := <-cancelled
				if binary.BigEndian.Uint32(b[8:]) != 5 || binary.BigEndian.Uint32(b[12:]) != 6 {
					serverDone <- errors.New("cancel request with the wrong key")
					return
				}
				_, err := srv.Write(wireJoin(wireError("ERROR:  Query was cancelled.\n"), wireReady()))
				serverDone <- err
			}()
			cn := &conn{c: cli, dialer: d, opts: values{}, processID: 5, secretKey: 6, haveCancelKey: true, queryTimeout: 200 * time.Millisecond}
			start := time.Now()
			// A path that ignores the timeout blocks for ever on the pipe:
			// the watchdog ends it, so the test fails instead of hanging.
			ran := make(chan error, 1)
			go func() { ran <- tc.run(cn) }()
			var err error
			select {
			case err = <-ran:
			case <-time.After(10 * time.Second):
				srv.Close()
				t.Fatal("the query timeout did not fire in 10 s")
			}
			if err == nil || !strings.Contains(err.Error(), "session setting query_timeout") || !errors.Is(err, context.DeadlineExceeded) {
				t.Fatalf("error: %v", err)
			}
			if el := time.Since(start); el < 200*time.Millisecond || el > 5*time.Second {
				t.Fatalf("the timeout fired after %v", el)
			}
			if cn.bad {
				t.Fatal("the connection was closed although the answer reached 'Z'")
			}
			if err := <-serverDone; err != nil {
				t.Fatal(err)
			}
		})
	}
}

// A caller deadline that is earlier than query_timeout stays in force, and
// its error does not name query_timeout.
func TestQueryTimeoutKeepsAnEarlierDeadline979(t *testing.T) {
	cn := &conn{queryTimeout: time.Hour, haveCancelKey: true}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	got, stop, err := cn.withQueryTimeout(ctx)
	defer stop()
	if err != nil || got != ctx {
		t.Fatalf("the earlier caller deadline was replaced: %v", err)
	}
	if e := cn.timeoutErr(got, context.DeadlineExceeded); strings.Contains(e.Error(), "query_timeout") {
		t.Fatalf("a caller deadline is reported as query_timeout: %v", e)
	}
}

// PR #1034 review S1: a site catalog row that gives query_timeout another
// type than int fails at catalog load, like the other load rules. Before,
// the row loaded and applySession panicked on the type assertion.
func TestSessionClientSettingNeedsInt1034(t *testing.T) {
	for _, typ := range []string{"number", "bool", "string", "enum", "timezone"} {
		src := `{"settings":[{"rule_order":70,"name":"query_timeout","apply":"client","type":"` + typ + `","is_active":true,"min":0,"max":100}]}`
		if _, err := parseSessionCatalog([]byte(src), "t"); err == nil || !strings.Contains(err.Error(), "apply=client needs type 'int'") {
			t.Errorf("type %s: %v", typ, err)
		}
	}
	src := `{"settings":[{"rule_order":70,"name":"query_timeout","apply":"client","type":"int","is_active":true,"min":0,"max":100}]}`
	if _, err := parseSessionCatalog([]byte(src), "t"); err != nil {
		t.Fatalf("type int: %v", err)
	}
}

// The second line of defence: applySession returns an error, never a
// panic, a negative duration or an overflow, for a bad checked value.
func TestSessionQueryTimeoutApplyChecks1034(t *testing.T) {
	name := "query_timeout"
	row := &sessionRow{Name: &name, Apply: "client", Type: "int"}
	for _, v := range []interface{}{float64(5), true, "5", int64(-1), int64(math.MaxInt64)} {
		cn := &conn{}
		func() {
			defer func() {
				if r := recover(); r != nil {
					t.Errorf("%T %v: panic %v", v, v, r)
				}
			}()
			err := cn.applySession([]sessionSetting{{row: row, checked: v, source: "test"}})
			if err == nil || !strings.Contains(err.Error(), "is not a number of seconds") || cn.queryTimeout != 0 {
				t.Errorf("%T %v: err=%v timeout=%v", v, v, err, cn.queryTimeout)
			}
		}()
	}
	cn := &conn{}
	if err := cn.applySession([]sessionSetting{{row: row, checked: int64(5), source: "test"}}); err != nil || cn.queryTimeout != 5*time.Second {
		t.Fatalf("5 s: err=%v timeout=%v", err, cn.queryTimeout)
	}
}

// The end-to-end path of the review: a site catalog with a number row
// fails in resolveSession, before any dial.
func TestSessionSiteCatalogNumberQueryTimeout1034(t *testing.T) {
	dir := t.TempDir()
	cat := filepath.Join(dir, "cat.json")
	if err := os.WriteFile(cat, []byte(`{"settings":[{"rule_order":70,"name":"query_timeout","apply":"client","type":"number","is_active":true,"min":0,"max":100}]}`), 0o644); err != nil {
		t.Fatal(err)
	}
	sessionTestEnv(t, "SMARTWIRE_SESSION_CATALOG="+cat, "SMARTWIRE_SESSION_MACHINE_FILE=", "SMARTWIRE_SESSION_USER_FILE=")
	_, err := resolveSession(values{"host": "h", "port": "5480", "dbname": "d", "session.query_timeout": "5"})
	if err == nil || !strings.Contains(err.Error(), "apply=client needs type 'int'") {
		t.Fatalf("resolveSession: %v", err)
	}
}

// PR #1034 review N2: a zone name from the zone database (ZONEINFO can name
// any folder) with a quote or another character outside the IANA set is
// refused, so it can never end the SQL literal.
func TestSessionTimezoneLiteralChars1034(t *testing.T) {
	idx := sessionZoneIndex()
	if idx == nil {
		t.Skip("no zone index")
	}
	zone := "timezone"
	row := &sessionRow{Name: &zone, Apply: "set", Type: "timezone"}
	for _, name := range []string{"Evil/x'; DROP TABLE t; --", "Evil/a b", "Evil/a\\b"} {
		key := strings.ToLower(name)
		idx[key] = name
		_, lit, err := sessionLiteral(row, name, "test")
		delete(idx, key)
		if err == nil || !strings.Contains(err.Error(), "characters outside") {
			t.Errorf("%q: literal %q, err %v", name, lit, err)
		}
	}
	idx["good/zone_1-2"] = "Good/Zone_1-2"
	defer delete(idx, "good/zone_1-2")
	if _, lit, err := sessionLiteral(row, "good/zone_1-2", "test"); err != nil || lit != "'Good/Zone_1-2'" {
		t.Fatalf("a valid name: %q %v", lit, err)
	}
}
