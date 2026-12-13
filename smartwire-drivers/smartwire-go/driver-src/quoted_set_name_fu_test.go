package smartwire

// QUOTED SET NAME (review of #1126): NPS accepts SET "DATESTYLE" TO 'SQL'
// and SET "datestyle" TO 'SQL' (proven live on 7.2 and 11.2). The guard of
// #488 must read a double-quoted parameter name by its content, without
// case, as well as the plain word, and refuse it before the send.

import (
	"bytes"
	"testing"
)

func TestSetDatestyleQuotedNameRefused_FU(t *testing.T) {
	elog.Initialize("OFF", "", "")
	yes := []string{
		`SET "DATESTYLE" TO 'SQL'`,
		`SET "datestyle" TO 'SQL'`,
		`set "DateStyle" = 'GERMAN'`,
		`SET SESSION "DATESTYLE" TO 'SQL'`,
		`SET LOCAL "datestyle" TO 'SQL'`,
		"/* c */ SET \"datestyle\" TO 'SQL'",
		"-- c\r SET \"DATESTYLE\" TO 'SQL'",
		`select 1; SET "datestyle" TO 'SQL'`,
	}
	no := []string{
		`SET "DATE""STYLE" TO 'SQL'`,       // the name is DATE"STYLE
		`SET "SESSION" TO 'x'`,             // a parameter named SESSION
		`SET "SESSION" "DATESTYLE" TO 'x'`, // not the keyword SESSION
		`SET "datestyl" TO 'SQL'`,
		`SET "datestyle`, // unterminated: the server refuses it
		`select 'SET "DATESTYLE" TO SQL'`,
		`SET TIME ZONE 'UTC'`,
	}
	for _, q := range yes {
		if !setsDatestyle(q) {
			t.Errorf("not detected: %q", q)
		}
	}
	for _, q := range no {
		if setsDatestyle(q) {
			t.Errorf("false refusal: %q", q)
		}
	}
	// The entry points refuse before any byte goes to the server.
	rc := &scriptConn{in: &bytes.Buffer{}}
	cn := &conn{c: rc, opts: values{}}
	if _, err := cn.Exec(`SET "DATESTYLE" TO 'SQL'`, nil); err != errSetDatestyle {
		t.Fatalf("Exec: %v", err)
	}
	if _, err := cn.Query(`SET "datestyle" TO 'SQL'`, nil); err != errSetDatestyle {
		t.Fatalf("Query: %v", err)
	}
	if _, err := cn.Prepare(`SET SESSION "datestyle" TO 'SQL'`); err != errSetDatestyle {
		t.Fatalf("Prepare: %v", err)
	}
	if rc.written.Len() != 0 {
		t.Fatalf("bytes sent: %q", rc.written.Bytes())
	}
}
