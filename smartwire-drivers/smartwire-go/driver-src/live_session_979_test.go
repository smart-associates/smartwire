package smartwire

// Live test of the session settings (#979) on every appliance in
// SMARTWIRE_TEST_HOSTS (see TESTS.md). It creates no table.

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"strings"
	"sync"
	"testing"
	"time"
)

// One value for each active "set" row of the shipped catalog, and the texts
// that one of which the SHOW notice must hold (lower case).
var live979Values = map[string]struct {
	value string
	show  []string
}{
	"time_zone":                {"europe/warsaw", []string{"europe/warsaw"}},
	"client_application_name":  {`I979 x\'y\\z`, []string{`i979 x'y\z`}},
	"client_workstation_name":  {"ws-979", []string{"ws-979"}},
	"client_user_id":           {"uid-979", []string{"uid-979"}},
	"client_accounting_string": {"acct-979", []string{"acct-979"}},
	"priority":                 {"low", nil},
	"inlist_threshold":         {"7", []string{"7"}},
	"show_deleted_records":     {"on", []string{"on", "true"}},
	"serializable":             {"on", []string{"on", "true"}},
	"max_query_restarts":       {"3", []string{"3"}},
	"enable_hashjoin":          {"off", []string{"off", "false"}},
	"enable_mergejoin":         {"off", []string{"off", "false"}},
	"enable_nestloop":          {"off", []string{"off", "false"}},
	"enable_seqscan":           {"off", []string{"off", "false"}},
	"enable_jit_stats":         {"off", []string{"off", "false"}},
	"enable_jit_join":          {"off", []string{"off", "false"}},
	"enable_factrel_planner":   {"off", []string{"off", "false"}},
	"factrel_size_threshold":   {"2e8", []string{"2e+08", "200000000"}},
}

type live979Notices struct {
	mu   sync.Mutex
	text []string
}

func (n *live979Notices) take() string {
	n.mu.Lock()
	defer n.mu.Unlock()
	s := strings.ToLower(strings.Join(n.text, " "))
	n.text = nil
	return s
}

func live979SessionDB(t *testing.T, dsn string, notices *live979Notices) (*sql.DB, error) {
	t.Helper()
	c, err := NewConnector(dsn)
	if err != nil {
		return nil, err
	}
	if notices != nil {
		c.SetNoticeHandler(func(s string) {
			notices.mu.Lock()
			notices.text = append(notices.text, s)
			notices.mu.Unlock()
		})
	}
	db := sql.OpenDB(c)
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	if err := db.Ping(); err != nil {
		db.Close()
		return nil, err
	}
	return db, nil
}

func TestLive979SessionSettings(t *testing.T) {
	sessionTestEnv(t, noSessionFiles(t)...)
	shipped, err := shippedSessionRows()
	if err != nil {
		t.Fatal(err)
	}
	var active []*sessionRow
	for _, r := range shipped {
		if *r.IsActive && r.Apply == "set" {
			active = append(active, r)
		}
	}
	if len(active) != len(live979Values) {
		t.Fatalf("the test covers %d settings, the catalog has %d active set rows", len(live979Values), len(active))
	}
	var keys []string
	for name, v := range live979Values {
		keys = append(keys, "session."+name+"='"+v.value+"'")
	}
	for _, host := range live152Hosts(t) {
		t.Run("host", func(t *testing.T) {
			notices := &live979Notices{}
			db, err := live979SessionDB(t, live152DSN(host)+" "+strings.Join(keys, " "), notices)
			if err != nil {
				t.Fatal(err)
			}
			defer db.Close()
			for _, r := range active {
				want := live979Values[r.name()]
				show := live979Show(t, r.name())
				if show == "" {
					t.Logf("%-26s applied (no SHOW)", r.name())
					continue
				}
				notices.take()
				if _, err := db.Exec("SHOW " + show); err != nil {
					t.Fatalf("SHOW %s: %v", show, err)
				}
				got := notices.take()
				ok := false
				for _, w := range want.show {
					ok = ok || strings.Contains(got, w)
				}
				if !ok {
					t.Errorf("%s: SHOW gave %q, want one of %q", r.name(), got, want.show)
				}
				t.Logf("%-26s %s", r.name(), got)
			}
		})
	}
}

// live979Show reads the "show" column of a catalog row from the embedded
// catalog (the driver itself does not use it).
func live979Show(t *testing.T, name string) string {
	var doc struct {
		Settings []struct {
			Name string  `json:"name"`
			Show *string `json:"show"`
		} `json:"settings"`
	}
	if err := json.Unmarshal(sessionCatalogJSON, &doc); err != nil {
		t.Fatal(err)
	}
	for _, s := range doc.Settings {
		if s.Name == name && s.Show != nil {
			return *s.Show
		}
	}
	return ""
}

// A SET that the server refuses fails the connection with the setting,
// the server text and the source.
func TestLive979SessionFailedSet(t *testing.T) {
	sessionTestEnv(t, noSessionFiles(t)...)
	for _, host := range live152Hosts(t) {
		t.Run("host", func(t *testing.T) {
			db, err := live979SessionDB(t, live152DSN(host)+" session.priority=critical", nil)
			if err == nil {
				db.Close()
				t.Skip("this user may set priority CRITICAL; no refused SET to observe")
			}
			if !strings.Contains(err.Error(), "session setting 'priority' failed") || !strings.Contains(err.Error(), "(from connection string session.*)") || !errors.As(err, new(*Error)) {
				t.Fatalf("error: %v", err)
			}
			t.Logf("refused: %v", err)
		})
	}
}

// query_timeout cancels a slow statement; the connection stays usable.
func TestLive979QueryTimeout(t *testing.T) {
	sessionTestEnv(t, noSessionFiles(t)...)
	const slow = "SELECT count(*) FROM _v_obj_relation a, _v_obj_relation b, _v_obj_relation c, _v_obj_relation d"
	for _, host := range live152Hosts(t) {
		t.Run("host", func(t *testing.T) {
			db, err := live979SessionDB(t, live152DSN(host)+" session.query_timeout=2", nil)
			if err != nil {
				t.Fatal(err)
			}
			defer db.Close()
			// The slow query is a heavy load, and NPS 7.2 restarts when a
			// query ends badly (#188). Run it on NPS 11 and later only.
			// live_late_cancel_1034_test.go covers 7.2 with small queries.
			if major := live1034Major(t, db); major < 11 {
				t.Skipf("NPS %d: no long query on this release", major)
			}
			start := time.Now()
			var n int64
			err = db.QueryRowContext(context.Background(), slow).Scan(&n)
			took := time.Since(start)
			if err == nil {
				t.Fatalf("the slow query finished in %v with %d", took, n)
			}
			if !strings.Contains(err.Error(), "session setting query_timeout") || !errors.Is(err, context.DeadlineExceeded) {
				t.Fatalf("error: %v", err)
			}
			if took < 1500*time.Millisecond || took > 15*time.Second {
				t.Fatalf("the timeout fired after %v", took)
			}
			t.Logf("timeout after %.1f s: %v", took.Seconds(), err)
			var one int
			if err := db.QueryRow("SELECT 1").Scan(&one); err != nil || one != 1 {
				t.Fatalf("SELECT 1 after the timeout: %d, %v", one, err)
			}
		})
	}
}
