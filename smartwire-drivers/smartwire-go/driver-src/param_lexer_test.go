package smartwire

// Offline regression tests for #80 (placeholder lexer) and #86 (Connector
// options shared across connections). No appliance, no network.

import (
	"context"
	"database/sql/driver"
	"errors"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestInterpolateLexerSkipsCommentsAndIdentifiers(t *testing.T) {
	inj := []driver.Value{"' OR 1=1 --"}
	one := []driver.Value{"x"}
	for _, tc := range []struct {
		q    string
		arg  []driver.Value
		want string
	}{
		{"SELECT * FROM t WHERE s <> 'p' -- don't\nAND o = ?", inj,
			"SELECT * FROM t WHERE s <> 'p' -- don't\nAND o = ''' OR 1=1 --'"},
		{"SELECT 1 FROM t WHERE \"o'brien\" = 1 AND d = ?", inj,
			"SELECT 1 FROM t WHERE \"o'brien\" = 1 AND d = ''' OR 1=1 --'"},
		{"SELECT 'it''s ?', ? /* ? 'q */ -- ?\n", one, "SELECT 'it''s ?', 'x' /* ? 'q */ -- ?\n"},
		{"SELECT \"a\"\"?\", ?", one, "SELECT \"a\"\"?\", 'x'"},
		{"SELECT /* ? */ ?", one, "SELECT /* ? */ 'x'"},
		{"SELECT ? -- end ?", one, "SELECT 'x' -- end ?"},
	} {
		got, err := nzInterpolate(tc.q, tc.arg)
		if err != nil || got != tc.want {
			t.Errorf("%q:\n got  %q (err %v)\n want %q", tc.q, got, err, tc.want)
		}
	}
	for _, bad := range []string{"SELECT 'open ?", "SELECT \"open ?", "SELECT /* open ?", "SELECT /* /* x */ ?", "SELECT /* /* ? */ ? */ ?"} {
		if _, err := nzInterpolate(bad, nil); err == nil {
			t.Errorf("%q: unterminated construct must fail the render", bad)
		}
	}
	if _, err := nzInterpolate("SELECT 1 -- ?", one); err == nil {
		t.Error("'?' in a comment must not count as a placeholder")
	}
}

func TestPrepareCountsOnlyRealPlaceholders(t *testing.T) {
	elog.Initialize("OFF", "", "")
	cn := &conn{}
	st, err := cn.prepareTo("UPDATE t SET a = 'why?' WHERE \"c?\" = ? -- and ?", "")
	if err != nil {
		t.Fatal(err)
	}
	if st.NumInput() != 1 {
		t.Fatalf("NumInput = %d, want 1", st.NumInput())
	}
	// PR #1034 review N1: NPS ends a -- comment at a lone '\r' too, so
	// the '?' after it is a real placeholder, and the server sees it so.
	st, err = cn.prepareTo("UPDATE t SET a = 1 -- c?\r WHERE b = ?", "")
	if err != nil {
		t.Fatal(err)
	}
	if st.NumInput() != 1 {
		t.Fatalf("CR comment: NumInput = %d, want 1", st.NumInput())
	}
	if _, err := cn.prepareTo("UPDATE t SET a = 'open", ""); err == nil {
		t.Fatal("unterminated literal must fail prepare")
	}
}

type failDialer struct{}

var errNoDial = errors.New("no network in test")

func (failDialer) Dial(string, string) (net.Conn, error) { return nil, errNoDial }
func (failDialer) DialTimeout(string, string, time.Duration) (net.Conn, error) {
	return nil, errNoDial
}

// #86: open must work on a private copy of the Connector options. Before the
// fix handlePgpass wrote the password into the shared map (and ssl() could
// delete sslrootcert from it) for every later connection.
func TestConnectorOpenDoesNotMutateSharedOpts(t *testing.T) {
	elog.Initialize("OFF", "", "")
	dir := t.TempDir()
	pass := filepath.Join(dir, "pgpass")
	if err := os.WriteFile(pass, []byte("*:*:*:*:pgpass-secret\n"), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PGPASSFILE", pass)
	// The file must exist: since the review of PR #272 (N5) open refuses a
	// missing sslrootcert before the dial.
	ca := filepath.Join(dir, "ca.pem")
	if err := os.WriteFile(ca, []byte("not read before the dial\n"), 0600); err != nil {
		t.Fatal(err)
	}
	c := &Connector{dialer: failDialer{}, opts: values{
		"host": "h", "port": "5480", "user": "u", "dbname": "d",
		"sslmode": "require", "sslrootcert": ca,
	}}
	before := len(c.opts)
	for i := 0; i < 2; i++ {
		if _, err := c.open(context.Background()); !errors.Is(err, errNoDial) {
			t.Fatalf("open %d: err = %v, want the dial error", i, err)
		}
	}
	if _, ok := c.opts["password"]; ok {
		t.Fatal("open wrote the .pgpass password into the shared Connector options")
	}
	if c.opts["sslrootcert"] == "" || len(c.opts) != before {
		t.Fatalf("shared Connector options changed: %v", c.opts)
	}
	// ssl() must not remove a missing sslrootcert (it did, and the session
	// went on with no verification); since N5 it is an error.
	o := values{"sslmode": "require", "sslrootcert": filepath.Join(dir, "missing.pem")}
	if _, err := ssl(o); err == nil || o["sslrootcert"] == "" {
		t.Fatalf("ssl() with a missing sslrootcert: err=%v opts=%v", err, o)
	}
	cn := &conn{c: newFeedConn([]byte("N")), opts: c.opts}
	if ok, err := cn.Conn_secure_session(); err == nil || ok {
		t.Fatalf("'N' accepted from a Connector whose sslrootcert was requested (ok=%v err=%v)", ok, err)
	}
}
