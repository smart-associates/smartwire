package smartwire

// Live test for #946 part 3 on every appliance in SMARTWIRE_TEST_HOSTS (see
// tx_live_152_test.go). A table column holds '€uro Š ž œ Ÿ'. latin9 (the
// default) returns it unchanged, latin1 returns '¤uro ¦ ¸ ½ ¾', and utf8
// returns an error, after which the same connection still works. An
// unknown value fails before the login. The test creates only I946_ENC and
// drops it. It runs only small statements (NPS 7.2 rule, #188).

import (
	"database/sql"
	"errors"
	"strings"
	"testing"
)

// live946Raw is "cafÃ©": the server stores it in LATIN9 as the bytes
// c a f C3 A9, which are the UTF-8 bytes of "café". It stands for a site
// that stores UTF-8 bytes in VARCHAR.
const live946Raw = "caf\u00c3\u00a9"

func TestLive946CharVarcharEncoding(t *testing.T) {
	for _, host := range live152Hosts(t) {
		t.Run(host, func(t *testing.T) {
			base := live152DSN(host)
			db := live152OpenDSN(t, base)
			defer db.Close()
			if _, err := db.Exec("CREATE TABLE I946_ENC (V VARCHAR(20), C CHAR(12), U VARCHAR(10))"); err != nil {
				t.Fatalf("create: %v", err)
			}
			defer func() {
				if _, err := db.Exec("DROP TABLE I946_ENC"); err != nil {
					t.Errorf("drop: %v", err)
				}
			}()
			if _, err := db.Exec("INSERT INTO I946_ENC VALUES ('" + i946AsLatin9 + "', '" + i946AsLatin9 + "', '" + live946Raw + "')"); err != nil {
				t.Fatalf("insert: %v", err)
			}
			for _, tc := range []struct{ key, want string }{
				{"", i946AsLatin9},
				{" char_varchar_encoding=latin9", i946AsLatin9},
				{" char_varchar_encoding=LATIN1", i946AsLatin1},
			} {
				conn := db
				if tc.key != "" {
					conn = live152OpenDSN(t, base+tc.key)
				}
				var v, c string
				err := conn.QueryRow("SELECT V, C FROM I946_ENC").Scan(&v, &c)
				if err != nil || v != tc.want || c != tc.want {
					t.Errorf("%q: V=%q C=%q err=%v, want %q", tc.key, v, c, err, tc.want)
				} else {
					t.Logf("%q: V=%q C=%q", tc.key, v, c)
				}
				// A text row carries the session encoding (UTF-8): the key
				// does not apply to it.
				var e string
				if err := conn.QueryRow("SELECT CAST('" + i946AsLatin9 + "' AS VARCHAR(20))").Scan(&e); err != nil || e != i946AsLatin9 {
					t.Errorf("%q: expression %q err=%v", tc.key, e, err)
				}
				if conn != db {
					conn.Close()
				}
			}

			// utf8: the LATIN9 bytes are not valid UTF-8. The read must be
			// an error, never a value, and the connection must stay usable.
			u := live152OpenDSN(t, base+" char_varchar_encoding=utf8")
			defer u.Close()
			var v string
			err := u.QueryRow("SELECT V FROM I946_ENC").Scan(&v)
			if err == nil || !errors.Is(err, errCharDecode) {
				t.Errorf("utf8: value %q err=%v, want a decode error", v, err)
			} else {
				t.Logf("utf8: %v", err)
			}
			// U holds the bytes c a f C3 A9: valid UTF-8 for "café".
			var w string
			if err := u.QueryRow("SELECT U FROM I946_ENC").Scan(&w); err != nil || w != "café" {
				t.Errorf("utf8: U=%q err=%v, want %q", w, err, "café")
			} else {
				t.Logf("utf8: U=%q", w)
			}
			var one int
			if err := u.QueryRow("SELECT 1").Scan(&one); err != nil || one != 1 {
				t.Errorf("utf8: the connection does not work after the decode error: %v", err)
			}

			// An unknown value fails before the login.
			bad, err := sql.Open("smartwire", base+" char_varchar_encoding=ebcdic")
			if err == nil {
				err = bad.Ping()
				bad.Close()
			}
			if err == nil || !strings.Contains(err.Error(), "char_varchar_encoding") {
				t.Errorf("unknown value: err=%v", err)
			}
		})
	}
}
