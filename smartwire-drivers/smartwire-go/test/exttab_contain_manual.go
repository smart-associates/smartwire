//go:build ignore

// Live proof of external-table path containment (GH #5), both generations.
//
// Negative-paired: an allowed unload must still work, and a path outside the
// allowlist must be REFUSED with nothing written. The traversal and
// sibling-sharing-the-prefix cases are explicit, because a naive string-prefix
// check passes both.
//
//   SMARTWIRE_TEST_HOSTS="a,b" go run exttab_contain_manual.go
package main

import (
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	_ "github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12"
)

func main() {
	hosts := strings.Split(os.Getenv("SMARTWIRE_TEST_HOSTS"), ",")
	if len(hosts) == 0 || hosts[0] == "" {
		fmt.Println("set SMARTWIRE_TEST_HOSTS")
		os.Exit(2)
	}
	pid := os.Getpid()
	failures := 0

	for _, host := range hosts {
		tag := strings.ReplaceAll(host, ".", "_")
		allowed := filepath.Join(os.TempDir(), fmt.Sprintf("sw_allowed_%d_%s", pid, tag))
		sibling := allowed + "evil" // shares the prefix, is NOT inside
		os.MkdirAll(allowed, 0o755)
		os.MkdirAll(sibling, 0o755)
		inside := filepath.Join(allowed, "unload.dat")

		dsn := fmt.Sprintf("host=%s port=5480 dbname=DEVELOPMENT user=admin password=password "+
			"sslmode=disable securityLevel=1 localdatadir=%s", host, allowed)
		db, err := sql.Open("smartwire", dsn)
		if err != nil {
			fmt.Printf("[%s] [FAIL] open -> %v\n", host, err)
			failures++
			continue
		}

		db.Exec(`DROP TABLE go_contain_t`)
		if _, err := db.Exec(`CREATE TABLE go_contain_t (i int, v varchar(10))`); err != nil {
			fmt.Printf("[%s] [FAIL] create -> %v\n", host, err)
			failures++
			db.Close()
			continue
		}
		db.Exec(`INSERT INTO go_contain_t VALUES (1, 'a')`)

		unload := func(p string) string {
			return fmt.Sprintf("CREATE EXTERNAL TABLE '%s' USING (REMOTESOURCE 'odbc' "+
				"DELIMITER '|' ENCODING 'internal') AS SELECT i, v FROM go_contain_t", p)
		}

		if _, err := db.Exec(unload(inside)); err != nil {
			fmt.Printf("[%s] [FAIL] unload inside -> %v\n", host, err)
			failures++
		} else if st, e := os.Stat(inside); e != nil || st.Size() == 0 {
			fmt.Printf("[%s] [FAIL] unload inside -> no data written\n", host)
			failures++
		} else {
			fmt.Printf("[%s] [OK] unload inside localdatadir -> written normally\n", host)
		}

		for _, c := range []struct{ label, path string }{
			{"outside localdatadir", filepath.Join(os.TempDir(), fmt.Sprintf("sw_escape_%d.dat", pid))},
			{"sibling sharing the prefix", filepath.Join(sibling, "unload.dat")},
			{"..-traversal", filepath.Join(allowed, "..", fmt.Sprintf("sw_trav_%d.dat", pid))},
		} {
			os.Remove(c.path)
			_, err := db.Exec(unload(c.path))
			switch {
			case err == nil:
				fmt.Printf("[%s] [FAIL] %s -> the unload was ALLOWED\n", host, c.label)
				failures++
			case strings.Contains(err.Error(), "outside the configured localdatadir"):
				if _, e := os.Stat(c.path); e == nil {
					fmt.Printf("[%s] [FAIL] %s -> refused but file created\n", host, c.label)
					failures++
				} else {
					fmt.Printf("[%s] [OK] %s -> refused, nothing written\n", host, c.label)
				}
			default:
				fmt.Printf("[%s] [FAIL] %s -> wrong error: %v\n", host, c.label, err)
				failures++
			}
		}

		// the connection must still be in sync after refusals
		var n int
		if err := db.QueryRow(`SELECT 1`).Scan(&n); err != nil || n != 1 {
			fmt.Printf("[%s] [FAIL] connection unusable after refusals -> %v\n", host, err)
			failures++
		} else {
			fmt.Printf("[%s] [OK] connection still in sync after refusals\n", host)
		}

		db.Exec(`DROP TABLE go_contain_t`)
		db.Close()
		os.Remove(inside)
		os.RemoveAll(allowed)
		os.RemoveAll(sibling)
	}

	if failures == 0 {
		fmt.Println("\nall checks passed")
		return
	}
	fmt.Printf("\n%d CHECK(S) FAILED\n", failures)
	os.Exit(1)
}
