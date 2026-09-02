// Ad-hoc live E2E — the driver has no test/live_e2e.go harness (unlike the
// other smartwire drivers) so this is written fresh for this verification
// run. Exercises connect+auth, typed decode, and param escaping against
// both appliance generations with password auth (Kerberos is out of scope
// for this build; see README).
package main

import (
	"database/sql"
	"fmt"
	"os"
	"strings"

	_ "biz.smartassociates/smartwire-go/v12"
)

func run(host string) error {
	dsn := fmt.Sprintf("host=%s port=5480 dbname=DEVELOPMENT user=admin password=password sslmode=disable", host)
	db, err := sql.Open("smartwire", dsn)
	if err != nil {
		return err
	}
	defer db.Close()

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
	//   SMARTWIRE_TEST_HOSTS="hostA,hostB" go run live_e2e_manual.go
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
