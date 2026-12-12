package smartwire

// Live tests for #979 and #999 on every appliance in SMARTWIRE_TEST_HOSTS
// (see TESTS.md). They create only I979_* tables in SMARTWIRE_TEST_DB and
// drop them. The Kerberos test also needs a FILE ticket cache in
// SMARTWIRE_TEST_KRB5CCNAME (or KRB5CCNAME) for SMARTWIRE_TEST_KRB_USER.

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"strings"
	"testing"
)

func live979KrbDSN(t *testing.T, host string) string {
	cc := os.Getenv("SMARTWIRE_TEST_KRB5CCNAME")
	if cc == "" {
		cc = os.Getenv("KRB5CCNAME")
	}
	if cc == "" {
		t.Skip("no ticket cache: set SMARTWIRE_TEST_KRB5CCNAME")
	}
	user := os.Getenv("SMARTWIRE_TEST_KRB_USER")
	if user == "" {
		user = "adam"
	}
	db := os.Getenv("SMARTWIRE_TEST_DB")
	if db == "" {
		db = "DEVELOPMENT"
	}
	return fmt.Sprintf("host=%s port=5480 dbname=%s user=%s kerberos=true krb5ccache=%s sslmode=disable logLevel=OFF",
		host, db, user, strings.TrimPrefix(cc, "FILE:"))
}

func TestLive979KerberosLogin(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run("host", func(t *testing.T) {
			db := live152OpenDSN(t, live979KrbDSN(t, host))
			defer db.Close()
			var user string
			if err := db.QueryRow("SELECT CURRENT_USER").Scan(&user); err != nil {
				t.Fatal(err)
			}
			t.Logf("Kerberos login done; CURRENT_USER=%s", user)
			if user == "" {
				t.Fatal("empty CURRENT_USER")
			}
		})
	}
}

// A password user with kerberos=true: the server asks for a password, and
// the driver refuses before it sends one.
func TestLive979KerberosRefusesPasswordUser(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run("host", func(t *testing.T) {
			dsn := live152DSN(host) + " kerberos=true krb5ccache=/nonexistent/i979"
			db, err := sql.Open("smartwire", dsn)
			if err != nil {
				t.Fatal(err)
			}
			defer db.Close()
			err = db.Ping()
			if err == nil || !strings.Contains(err.Error(), "asks for a password") || !strings.Contains(err.Error(), "sent no password") {
				t.Fatalf("err = %v, want the downgrade refusal", err)
			}
		})
	}
}

func TestLive979Batch(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run("host", func(t *testing.T) {
			db := live152Open(t, host)
			defer db.Close()
			db.Exec("DROP TABLE I979_BATCH")
			if _, err := db.Exec("CREATE TABLE I979_BATCH (A INT, B VARCHAR(40)) DISTRIBUTE ON RANDOM"); err != nil {
				t.Fatal(err)
			}
			defer func() {
				if _, err := db.Exec("DROP TABLE I979_BATCH"); err != nil {
					t.Errorf("drop: %v", err)
				}
			}()
			ctx := context.Background()
			c, err := db.Conn(ctx)
			if err != nil {
				t.Fatal(err)
			}
			defer c.Close()
			sets := make([][]any, 1500)
			for i := range sets {
				sets[i] = []any{i + 1, fmt.Sprintf("O'Brien %d; DROP TABLE I979_BATCH; --", i+1)}
			}
			res, err := ExecBatch(ctx, c, "INSERT INTO I979_BATCH VALUES (?, ?)", sets)
			if err != nil || res.Sets != 1500 || res.RowsAffected != 1500 {
				t.Fatalf("batch: res=%+v err=%v", res, err)
			}
			var n int
			var b string
			if err := c.QueryRowContext(ctx, "SELECT COUNT(*), MAX(B) FROM I979_BATCH WHERE B LIKE 'O''Brien %'").Scan(&n, &b); err != nil || n != 1500 {
				t.Fatalf("count %d %v", n, err)
			}
			t.Logf("1500 sets in one batch; MAX(B)=%q", b)
			// All or nothing: set 3 of a new batch fails, so no set stays.
			bad := [][]any{{9001, "a"}, {9002, "b"}, {9003, strings.Repeat("x", 41)}, {9004, "d"}}
			if _, err := ExecBatch(ctx, c, "INSERT INTO I979_BATCH VALUES (?, ?)", bad); err == nil || !strings.Contains(err.Error(), "none is committed") {
				t.Fatalf("failing batch: err = %v", err)
			} else {
				t.Logf("failing batch: %v", err)
			}
			if err := c.QueryRowContext(ctx, "SELECT COUNT(*) FROM I979_BATCH WHERE A > 9000").Scan(&n); err != nil || n != 0 {
				t.Fatalf("rows of the failed batch: %d %v", n, err)
			}
		})
	}
}

// Streams a few thousand narrow rows (NPS 7.2 must stay light).
func TestLive979Stream(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run("host", func(t *testing.T) {
			db := live152Open(t, host)
			defer db.Close()
			db.Exec("DROP TABLE I979_STREAM")
			if _, err := db.Exec("CREATE TABLE I979_STREAM (A INT, N NVARCHAR(20)) DISTRIBUTE ON RANDOM"); err != nil {
				t.Fatal(err)
			}
			defer func() {
				if _, err := db.Exec("DROP TABLE I979_STREAM"); err != nil {
					t.Errorf("drop: %v", err)
				}
			}()
			// 5 rows, then 5 * 2^9 = 2560 rows by doubling.
			if _, err := db.Exec("INSERT INTO I979_STREAM VALUES (1, '€uro Š ž œ Ÿ'); INSERT INTO I979_STREAM VALUES (2, 'café ż €'); INSERT INTO I979_STREAM VALUES (3, 'x'); INSERT INTO I979_STREAM VALUES (4, 'y'); INSERT INTO I979_STREAM VALUES (5, 'z')"); err != nil {
				t.Fatal(err)
			}
			for i := 0; i < 9; i++ {
				if _, err := db.Exec("INSERT INTO I979_STREAM SELECT A, N FROM I979_STREAM"); err != nil {
					t.Fatal(err)
				}
			}
			rows, err := db.Query("SELECT A, N FROM I979_STREAM")
			if err != nil {
				t.Fatal(err)
			}
			n := 0
			seen := map[string]bool{}
			for rows.Next() {
				var a int
				var s string
				if err := rows.Scan(&a, &s); err != nil {
					t.Fatal(err)
				}
				seen[s] = true
				n++
			}
			if err := rows.Err(); err != nil {
				t.Fatal(err)
			}
			if n != 2560 || !seen["€uro Š ž œ Ÿ"] || !seen["café ż €"] {
				t.Fatalf("rows=%d seen=%v", n, seen)
			}
			t.Logf("streamed %d rows; NVARCHAR values unchanged", n)
		})
	}
}
