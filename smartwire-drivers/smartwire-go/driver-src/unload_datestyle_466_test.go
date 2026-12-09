//go:build !windows
// +build !windows

package smartwire

// Offline tests for #466 (an unload replaces the file; a relative name
// resolves against localdatadir), #488 (SET DATESTYLE is refused before the
// send) and #450 (tcp_keepalive values). No appliance, no network.

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestUnloadReplacesFile466(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, withRoot := range []bool{true, false} {
		root := t.TempDir()
		target := filepath.Join(root, "out.txt")
		if err := os.WriteFile(target, bytes.Repeat([]byte("OLD-ROW\n"), 5), 0644); err != nil {
			t.Fatal(err)
		}
		for i := 0; i < 2; i++ {
			opts := values{"unloadoverwrite": "true"} // #656: replace only on request
			if withRoot {
				opts["localdatadir"] = root
			}
			cn := &conn{c: newFeedConn(unloadScript(target, []byte("ROW\n"))), opts: opts}
			if _, _, err := cn.simpleExec("select 1"); err != nil {
				t.Fatalf("root=%v unload %d: %v", withRoot, i, err)
			}
		}
		if got, _ := os.ReadFile(target); string(got) != "ROW\n" {
			t.Fatalf("root=%v: file %q, want one ROW (append or old content kept)", withRoot, got)
		}
	}
}

func TestRelativeUnloadNameUnderRoot466(t *testing.T) {
	elog.Initialize("OFF", "", "")
	root := t.TempDir()
	if err := runUnload(t, root, "rel466.txt"); err != nil {
		t.Fatalf("relative unload refused: %v", err)
	}
	if got, _ := os.ReadFile(filepath.Join(root, "rel466.txt")); string(got) != "SECRET-ROW\n" {
		t.Fatalf("file under localdatadir: %q", got)
	}
	if _, err := os.Stat("rel466.txt"); err == nil {
		os.Remove("rel466.txt")
		t.Fatal("the unload wrote to the working directory")
	}
}

func TestSetDatestyleRefused488(t *testing.T) {
	elog.Initialize("OFF", "", "")
	yes := []string{"SET DATESTYLE TO 'GERMAN'", "set datestyle='SQL, DMY'",
		"  /* c */ Set  DateStyle = ISO", "select 1; SET DATESTYLE TO SQL",
		"SET SESSION DATESTYLE TO 'SQL'", "-- x\nset datestyle to german"}
	no := []string{"select 'SET DATESTYLE TO SQL'", "-- SET DATESTYLE TO SQL\nselect 1",
		"SET TIME ZONE 'UTC'", "select datestyle from t", `select 1 as "x;set datestyle"`,
		"SHOW DATESTYLE", "select ';'; select 'set datestyle'"}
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
	if _, err := cn.Exec("SET DATESTYLE TO 'GERMAN'", nil); !errors.Is(err, errSetDatestyle) && err != errSetDatestyle {
		t.Fatalf("Exec: %v", err)
	}
	if _, err := cn.Query("set datestyle to sql", nil); err != errSetDatestyle {
		t.Fatalf("Query: %v", err)
	}
	if _, err := cn.Prepare("set datestyle to sql"); err != errSetDatestyle {
		t.Fatalf("Prepare: %v", err)
	}
	if rc.written.Len() != 0 {
		t.Fatalf("bytes sent: %q", rc.written.Bytes())
	}
}

func TestKeepaliveValues450(t *testing.T) {
	for _, v := range []string{"no", "NO", "off", "false", "0", " Off "} {
		if c, err := keepaliveFromOpts(values{"tcp_keepalive": v}); err != nil || c.enabled {
			t.Errorf("%q: enabled=%v err=%v", v, c.enabled, err)
		}
	}
	for _, v := range []string{"yes", "On", "TRUE", "1"} {
		if c, err := keepaliveFromOpts(values{"tcp_keepalive": v}); err != nil || !c.enabled {
			t.Errorf("%q: enabled=%v err=%v", v, c.enabled, err)
		}
	}
	for _, v := range []string{"maybe", "2", "", "nein"} {
		if _, err := keepaliveFromOpts(values{"tcp_keepalive": v}); err == nil {
			t.Errorf("%q accepted", v)
		}
	}
}
