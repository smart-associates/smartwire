package smartwire

// Offline tests for the announced client type (#11). No appliance is
// necessary.

import (
	"bufio"
	"bytes"
	"io"
	"net"
	"strings"
	"testing"
)

func TestClientTypeFromEnv(t *testing.T) {
	cases := map[string]int{
		"":       NPSCLIENT_TYPE_ODBC,
		"odbc":   NPSCLIENT_TYPE_ODBC,
		" ODBC ": NPSCLIENT_TYPE_ODBC,
		"2":      NPSCLIENT_TYPE_ODBC,
		"golang": NPSCLIENT_TYPE_GOLANG,
		"Go":     NPSCLIENT_TYPE_GOLANG,
		"12":     NPSCLIENT_TYPE_GOLANG,
		"pyhton": NPSCLIENT_TYPE_ODBC, // unknown: warns, announces ODBC
		"13":     NPSCLIENT_TYPE_ODBC,
	}
	for value, want := range cases {
		if got := clientTypeFromEnv(value); got != want {
			t.Errorf("clientTypeFromEnv(%q) = %d, want %d", value, got, want)
		}
	}
}

func TestDefaultAnnouncementIsODBC(t *testing.T) {
	// go test runs without NZGO_CLIENT_TYPE in CI; a developer's own setting
	// must not hide a wrong default.
	if got := clientTypeFromEnv(""); got != 2 {
		t.Fatalf("default client type = %d, want ODBC (2)", got)
	}
}

const extSQL = "CREATE EXTERNAL TABLE '/tmp/x' USING (REMOTESOURCE 'golang' DELIMITER '|') AS SELECT 1"

func TestRemoteSourceIsODBCForAnODBCSession(t *testing.T) {
	// npsMajor 0 means "not probed": an ODBC session needs no probe.
	for _, maj := range []int{0, 7, 11} {
		cn := &conn{announcedClientType: NPSCLIENT_TYPE_ODBC, npsMajor: maj}
		got := cn.adaptRemoteSource(extSQL)
		want := "CREATE EXTERNAL TABLE '/tmp/x' USING (REMOTESOURCE 'odbc' DELIMITER '|') AS SELECT 1"
		if got != want {
			t.Errorf("npsMajor %d: got %q", maj, got)
		}
	}
}

func TestRemoteSourceForms(t *testing.T) {
	cn := &conn{announcedClientType: NPSCLIENT_TYPE_ODBC}
	cases := []struct{ in, want string }{
		{"select * from external '/tmp/x' using (remotesource golang)",
			"select * from external '/tmp/x' using (remotesource odbc)"},
		{"INSERT INTO EXTERNAL '/tmp/x' USING (REMOTESOURCE  JDBC) SELECT 1",
			"INSERT INTO EXTERNAL '/tmp/x' USING (REMOTESOURCE  odbc) SELECT 1"},
		{"CREATE EXTERNAL TABLE e '/x' USING (REMOTESOURCE 'JDBC')",
			"CREATE EXTERNAL TABLE e '/x' USING (REMOTESOURCE 'odbc')"},
		// Not the option: no EXTERNAL keyword, a longer word, one quote.
		{"INSERT INTO log VALUES ('use REMOTESOURCE JDBC here')",
			"INSERT INTO log VALUES ('use REMOTESOURCE JDBC here')"},
		{"CREATE EXTERNAL TABLE e '/x' USING (REMOTESOURCE GOLANGX)",
			"CREATE EXTERNAL TABLE e '/x' USING (REMOTESOURCE GOLANGX)"},
		{"SELECT 'golang' AS REMOTESOURCE_NAME FROM EXTERNAL_T",
			"SELECT 'golang' AS REMOTESOURCE_NAME FROM EXTERNAL_T"},
		// B2: the words in a literal or a comment of an external-table
		// statement stay as they are; the option itself is rewritten.
		{"INSERT INTO EXTERNAL '/x' USING (REMOTESOURCE 'golang') SELECT 'see REMOTESOURCE JDBC'",
			"INSERT INTO EXTERNAL '/x' USING (REMOTESOURCE 'odbc') SELECT 'see REMOTESOURCE JDBC'"},
		{"INSERT INTO EXTERNAL '/x' USING (REMOTESOURCE golang) SELECT 1 -- REMOTESOURCE jdbc\n",
			"INSERT INTO EXTERNAL '/x' USING (REMOTESOURCE odbc) SELECT 1 -- REMOTESOURCE jdbc\n"},
		{"INSERT INTO EXTERNAL '/x' USING (REMOTESOURCE golang) SELECT 1 /* REMOTESOURCE 'jdbc' */",
			"INSERT INTO EXTERNAL '/x' USING (REMOTESOURCE odbc) SELECT 1 /* REMOTESOURCE 'jdbc' */"},
		{`SELECT 1 AS "REMOTESOURCE golang" FROM EXTERNAL '/x' USING (REMOTESOURCE 'jdbc')`,
			`SELECT 1 AS "REMOTESOURCE golang" FROM EXTERNAL '/x' USING (REMOTESOURCE 'odbc')`},
		// NPS ends a '--' comment at CR: the option after it is code.
		{"INSERT INTO EXTERNAL '/x' -- note\rUSING (REMOTESOURCE golang) SELECT 1",
			"INSERT INTO EXTERNAL '/x' -- note\rUSING (REMOTESOURCE odbc) SELECT 1"},
	}
	for _, c := range cases {
		if got := cn.adaptRemoteSource(c.in); got != c.want {
			t.Errorf("%q:\n got  %q\n want %q", c.in, got, c.want)
		}
	}
}

func TestRemoteSourceForAGolangSession(t *testing.T) {
	for maj, want := range map[int]string{
		11: "REMOTESOURCE 'golang'",
		7:  "REMOTESOURCE 'odbc'",
		0:  "REMOTESOURCE 'golang'", // unknown version: untouched
	} {
		cn := &conn{announcedClientType: NPSCLIENT_TYPE_GOLANG, npsMajor: maj}
		if got := cn.adaptRemoteSource(extSQL); !bytes.Contains([]byte(got), []byte(want)) {
			t.Errorf("npsMajor %d: got %q, want %s", maj, got, want)
		}
	}
}

// recordConn is a net.Conn that records each write and is at end of file
// for each read, so prepareTo sends its describe and then fails.
type recordConn struct {
	net.Conn
	written bytes.Buffer
}

func (r *recordConn) Read(p []byte) (int, error)  { return 0, io.EOF }
func (r *recordConn) Write(p []byte) (int, error) { return r.written.Write(p) }
func (r *recordConn) RemoteAddr() net.Addr        { return nil }

func sendsAnalyze(t *testing.T, announced, maj int) bool {
	t.Helper()
	elog.Initialize("OFF", "", "") // discard the log; no file is made
	rc := &recordConn{}
	cn := &conn{announcedClientType: announced, npsMajor: maj, c: rc}
	cn.prepareTo("select a from t where b = ?", "")
	return bytes.Contains(rc.written.Bytes(), []byte(" ANALYZE "))
}

func TestAnalyzeFollowsTheAnnouncedClientType(t *testing.T) {
	// Live, 2026-11-03: NPS 7.2.1.11 and 11.2.1.10 accept "<select> ANALYZE"
	// from an ODBC session; NPS 7.2 refuses it from a non-ODBC session.
	for _, maj := range []int{0, 7, 11} {
		if !sendsAnalyze(t, NPSCLIENT_TYPE_ODBC, maj) {
			t.Errorf("ODBC session, npsMajor %d: no ANALYZE describe", maj)
		}
	}
	if sendsAnalyze(t, NPSCLIENT_TYPE_GOLANG, 7) {
		t.Error("GOLANG session on NPS 7: ANALYZE describe sent")
	}
	if !sendsAnalyze(t, NPSCLIENT_TYPE_GOLANG, 11) {
		t.Error("GOLANG session on NPS 11: no ANALYZE describe")
	}
}

func TestDescribeSkipsExternalTablesAndDropsASemicolon(t *testing.T) {
	elog.Initialize("OFF", "", "")
	rc := &recordConn{}
	cn := &conn{announcedClientType: NPSCLIENT_TYPE_ODBC, npsMajor: 7, c: rc}
	cn.prepareTo("SELECT * FROM EXTERNAL '/tmp/x' (i int) USING (REMOTESOURCE 'golang') WHERE i = ?", "")
	if rc.written.Len() != 0 {
		t.Fatalf("an external table statement sent a describe: %q", rc.written.String())
	}
	rc = &recordConn{}
	cn = &conn{announcedClientType: NPSCLIENT_TYPE_ODBC, npsMajor: 7, c: rc}
	cn.prepareTo("SELECT ?::INTEGER ; \n", "")
	if sent := rc.written.String(); !strings.Contains(sent, "SELECT NULL::INTEGER ANALYZE ") {
		t.Fatalf("describe sent %q, want the statement with no ';'", sent)
	}
}

// ackConn answers 'N' to each read, so that a handshake runs to its end.
type ackConn struct{ recordConn }

func (a *ackConn) Read(p []byte) (int, error) {
	for i := range p {
		p[i] = 'N'
	}
	return len(p), nil
}

// The client type frame is opcode 8 (HSV2_CLIENT_TYPE) and an int16 value.
func handshakeClientType(t *testing.T, announced int, version4 bool) []byte {
	t.Helper()
	elog.Initialize("OFF", "", "")
	ac := &ackConn{}
	cn := &conn{announcedClientType: announced, c: ac}
	cn.buf = bufio.NewReader(ac)
	o := values{"user": "u", "dbname": "d"}
	var err error
	if version4 {
		cn.hsVersion = CP_VERSION_4
		_, err = cn.Conn_send_handshake_version4(o)
	} else {
		cn.hsVersion = CP_VERSION_3
		_, err = cn.Conn_send_handshake_version2(o)
	}
	if err != nil {
		t.Fatalf("handshake: %v", err)
	}
	return ac.written.Bytes()
}

func TestHandshakeSendsTheAnnouncedClientType(t *testing.T) {
	odbc := []byte{0, HSV2_CLIENT_TYPE, 0, NPSCLIENT_TYPE_ODBC}
	golang := []byte{0, HSV2_CLIENT_TYPE, 0, NPSCLIENT_TYPE_GOLANG}
	for _, v4 := range []bool{false, true} {
		if w := handshakeClientType(t, NPSCLIENT_TYPE_ODBC, v4); !bytes.Contains(w, odbc) || bytes.Contains(w, golang) {
			t.Errorf("version4=%v: the default handshake does not send client type 2", v4)
		}
		if w := handshakeClientType(t, NPSCLIENT_TYPE_GOLANG, v4); !bytes.Contains(w, golang) {
			t.Errorf("version4=%v: NZGO_CLIENT_TYPE=golang does not send client type 12", v4)
		}
	}
}
