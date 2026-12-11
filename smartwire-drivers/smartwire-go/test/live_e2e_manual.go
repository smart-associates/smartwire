// Ad-hoc live E2E — the driver has no test/live_e2e.go harness (unlike the
// other smartwire drivers) so this is written fresh for this verification
// run. Exercises connect+auth, the session type and an abort from a second
// session (#11), a parameterised SELECT, typed decode, and param escaping
// against both appliance generations with password auth (Kerberos is out of
// scope for this build; see README). NZGO_CLIENT_TYPE=golang tests the old
// announcement: NPS 7 must then refuse the abort.
package main

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	smartwire "github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12"
)

func open(host string) (*sql.DB, error) {
	dsn := fmt.Sprintf("host=%s port=5480 dbname=DEVELOPMENT user=%s password=%s sslmode=disable",
		host, os.Getenv("SMARTWIRE_TEST_USER"), os.Getenv("SMARTWIRE_TEST_PASSWORD"))
	return sql.Open("smartwire", dsn)
}

// sessionAndAbort (#11): the session type that the server records, and an
// abort from a second session. NPS 7 cannot abort a session of a client type
// that it does not know (type 12), so the driver announces ODBC by default.
func sessionAndAbort(host string, db *sql.DB) error {
	ctx := context.Background()
	vdb, err := open(host)
	if err != nil {
		return err
	}
	defer vdb.Close()
	victim, err := vdb.Conn(ctx)
	if err != nil {
		return err
	}
	defer victim.Close()
	var sid int64
	var typ, version string
	if err := victim.QueryRowContext(ctx, `SELECT ID, TYPE FROM _V_SESSION WHERE ID = CURRENT_SID`).Scan(&sid, &typ); err != nil {
		return fmt.Errorf("session type: %v", err)
	}
	if err := db.QueryRow(`SELECT SYSTEM_SOFTWARE_VERSION FROM _V_SYSTEM_INFO`).Scan(&version); err != nil {
		return err
	}
	golang := smartwire.AnnouncedClientType == smartwire.NPSCLIENT_TYPE_GOLANG
	if !golang && typ != "sql-odbc" {
		return fmt.Errorf("session %d has type %q, want sql-odbc", sid, typ)
	}
	_, derr := db.Exec(fmt.Sprintf("DROP SESSION %d", sid))
	if golang && strings.Contains(version, "Release 7.") {
		// The defect that the ODBC announcement removes: the pass condition
		// with NZGO_CLIENT_TYPE=golang on NPS 7 is the refusal.
		if derr == nil || !strings.Contains(derr.Error(), "invalid client type") {
			return fmt.Errorf("type 12 on NPS 7: want 'invalid client type', got %v", derr)
		}
		fmt.Printf("[%s] [OK] session %d type=%s: NPS 7 refused DROP SESSION (type 12)\n", host, sid, typ)
		return nil
	}
	if derr != nil {
		return fmt.Errorf("DROP SESSION %d: %v", sid, derr)
	}
	t0 := time.Now()
	qerr := victim.QueryRowContext(ctx, `SELECT 1`).Scan(new(int))
	if qerr == nil {
		return fmt.Errorf("session %d still answers after DROP SESSION", sid)
	}
	fmt.Printf("[%s] [OK] session %d type=%s; DROP SESSION ok; victim failed in %.2fs: %v\n",
		host, sid, typ, time.Since(t0).Seconds(), qerr)
	return nil
}

// exttabRoundTrip (#11): unload and reload through the client-side data
// channel, with the value 'golang' in quotes and with no quotes. The driver
// rewrites it to the value that the server accepts from this session.
func exttabRoundTrip(host string) error {
	dir, err := os.MkdirTemp("", "sw_go_e2e_")
	if err != nil {
		return err
	}
	defer os.RemoveAll(dir)
	dsn := fmt.Sprintf("host=%s port=5480 dbname=DEVELOPMENT user=%s password=%s sslmode=disable localdatadir=%s",
		host, os.Getenv("SMARTWIRE_TEST_USER"), os.Getenv("SMARTWIRE_TEST_PASSWORD"), dir)
	db, err := sql.Open("smartwire", dsn)
	if err != nil {
		return err
	}
	defer db.Close()
	db.Exec(`DROP TABLE go_e2e_ext`)
	if _, err := db.Exec(`CREATE TABLE go_e2e_ext (i int, v varchar(10))`); err != nil {
		return err
	}
	defer db.Exec(`DROP TABLE go_e2e_ext`)
	if _, err := db.Exec(`INSERT INTO go_e2e_ext SELECT 1, 'a' UNION ALL SELECT 2, 'b'`); err != nil {
		return err
	}
	file := filepath.Join(dir, "unload.dat")
	if _, err := db.Exec(fmt.Sprintf(`CREATE EXTERNAL TABLE '%s' USING (REMOTESOURCE 'golang' DELIMITER '|') `+
		`AS SELECT i, v FROM go_e2e_ext`, file)); err != nil {
		return fmt.Errorf("unload with REMOTESOURCE 'golang': %v", err)
	}
	var n int
	if err := db.QueryRow(fmt.Sprintf(`SELECT COUNT(*) FROM EXTERNAL '%s' (i int, v varchar(10)) `+
		`USING (REMOTESOURCE golang DELIMITER '|')`, file)).Scan(&n); err != nil {
		return fmt.Errorf("load with REMOTESOURCE golang: %v", err)
	}
	if n != 2 {
		return fmt.Errorf("external table round trip: %d rows, want 2", n)
	}
	// With a parameter the statement takes the prepare path, which must not
	// send a describe for an external table (#11).
	if err := db.QueryRow(fmt.Sprintf(`SELECT COUNT(*) FROM EXTERNAL '%s' (i int, v varchar(10)) `+
		`USING (REMOTESOURCE 'golang' DELIMITER '|') WHERE i > ?`, file), 1).Scan(&n); err != nil {
		return fmt.Errorf("parameterised load: %v", err)
	}
	if n != 1 {
		return fmt.Errorf("parameterised load: %d rows, want 1", n)
	}
	// #29: a load from a missing client file fails at once with the file
	// error, and the pool replaces the session that the server ended.
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	t0 := time.Now()
	err = db.QueryRowContext(ctx, fmt.Sprintf(`SELECT COUNT(*) FROM EXTERNAL '%s' (i int) USING (REMOTESOURCE 'golang')`,
		filepath.Join(dir, "missing.dat"))).Scan(&n)
	if err == nil || !strings.Contains(err.Error(), "no such file") {
		return fmt.Errorf("load from a missing file: want the file error, got %v", err)
	}
	took := time.Since(t0).Seconds()
	if err := db.QueryRow(`SELECT 1`).Scan(new(int)); err != nil {
		return fmt.Errorf("query after the failed load: %v", err)
	}
	fmt.Printf("[%s] [OK] external table unload ('golang') + load (golang), 2 rows each way; parameterised load; missing file fails in %.1fs\n", host, took)
	return nil
}

func run(host string) error {
	db, err := open(host)
	if err != nil {
		return err
	}
	defer db.Close()

	if err := sessionAndAbort(host, db); err != nil {
		return err
	}
	// A parameterised SELECT takes the prepare path: an ODBC session sends
	// the "<select> ANALYZE" describe on every NPS generation (#11).
	var sum int
	var name string
	if err := db.QueryRow(`SELECT ?::INTEGER + 1, ?::VARCHAR(20)`, 41, "O'Brien ?").Scan(&sum, &name); err != nil {
		return fmt.Errorf("parameterised SELECT: %v", err)
	}
	if sum != 42 || name != "O'Brien ?" {
		return fmt.Errorf("parameterised SELECT: got %d, %q", sum, name)
	}
	// A trailing ';' must not reach the describe (" ANALYZE" after it is a
	// syntax error on both generations).
	if err := db.QueryRow(`SELECT ?::INTEGER;`, 7).Scan(&sum); err != nil || sum != 7 {
		return fmt.Errorf("parameterised SELECT with ';': %d, %v", sum, err)
	}
	fmt.Printf("[%s] [OK] parameterised SELECT round trip (also with a trailing ';')\n", host)
	if err := exttabRoundTrip(host); err != nil {
		return err
	}

	db.Exec(`DROP TABLE go_e2e_t`)
	if _, err := db.Exec(`CREATE TABLE go_e2e_t (id int, region nvarchar(40), amt numeric(12,2))`); err != nil {
		return err
	}
	defer db.Exec(`DROP TABLE go_e2e_t`)
	if _, err := db.Exec(`INSERT INTO go_e2e_t VALUES (1, 'caf` + "\xc3\xa9" + ` €', 100.50)`); err != nil {
		return err
	}
	// injection-safe param escaping
	if _, err := db.Exec(`INSERT INTO go_e2e_t VALUES (?, ?, ?)`, 2, "o'brien; DROP TABLE x--", 50.00); err != nil {
		return err
	}
	rows, err := db.Query(`SELECT id, region, amt FROM go_e2e_t ORDER BY id`)
	if err != nil {
		return err
	}
	defer rows.Close()
	var got []string
	for rows.Next() {
		var id int
		var region string
		var amt float64
		if err := rows.Scan(&id, &region, &amt); err != nil {
			return err
		}
		got = append(got, fmt.Sprintf("%d|%s|%.2f", id, region, amt))
	}
	if len(got) != 2 {
		return fmt.Errorf("expected 2 rows, got %d: %v", len(got), got)
	}
	if got[1] != "2|o'brien; DROP TABLE x--|50.00" {
		return fmt.Errorf("param escaping mismatch: %v", got[1])
	}
	// GH #4 -- a NUL in a parameter must be REFUSED, not silently truncate the
	// statement on the wire. Negative test: the error is the pass condition.
	if _, err := db.Exec(`INSERT INTO go_e2e_t VALUES (?, ?, ?)`, 3, "a\x00b", 1.0); err == nil {
		return fmt.Errorf("GH #4: a NUL parameter was ACCEPTED; it must be rejected")
	} else if !strings.Contains(err.Error(), "NUL byte") {
		return fmt.Errorf("GH #4: rejected but with the wrong error: %v", err)
	}
	// ... and the connection must still be usable afterwards (a rejected
	// parameter is a client-side refusal, so nothing was sent and there is
	// nothing to drain).
	if err := db.QueryRow(`SELECT 1`).Scan(new(int)); err != nil {
		return fmt.Errorf("GH #4: connection unusable after a rejected NUL: %v", err)
	}
	fmt.Printf("[%s] [OK] rows=%v\n", host, got)
	return nil
}

func main() {
	fail := false
	// Hosts come from the environment so no lab address is committed. The wider
	// sweep to convert every driver's test harness this way is tracked separately;
	// a NEW file should not add to that debt.
	//   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
	//   SMARTWIRE_TEST_PASSWORD=... go run live_e2e_manual.go
	hosts := strings.Split(os.Getenv("SMARTWIRE_TEST_HOSTS"), ",")
	if len(hosts) == 1 && hosts[0] == "" {
		fmt.Println("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances")
		os.Exit(2)
	}
	for _, h := range hosts {
		if err := run(h); err != nil {
			fmt.Printf("[%s] [FAIL] %v\n", h, err)
			fail = true
		}
	}
	if fail {
		os.Exit(1)
	}
}
