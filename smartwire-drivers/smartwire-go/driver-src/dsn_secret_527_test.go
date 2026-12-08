package smartwire

import (
	"strings"
	"testing"
)

// #527 / #509: an error about a malformed DSN or URL must never contain the
// password. The canary stands in for a real password.
const canary527 = "Cx9secretCANARY527"

func TestDSNErrorsDoNotEchoPassword527(t *testing.T) {
	for _, dsn := range []string{
		"postgres://u:" + canary527 + "@host:abc/db",
		"postgres://u:" + canary527 + "@%zz:5480/db",
		"postgresql://u:" + canary527 + "@host:99x/db?sslmode=require",
		"netezza://u:" + canary527 + "@host:5480/db",
		"host=h sslmode=bad=" + canary527,
		"host=h securityLevel=9=" + canary527,
	} {
		_, err := NewConnector(dsn)
		if err == nil {
			t.Errorf("case %d: expected an error", len(dsn))
			continue
		}
		if strings.Contains(err.Error(), canary527) {
			t.Errorf("the error echoes the password: case with scheme %q", strings.SplitN(dsn, ":", 2)[0])
		}
	}
}

// An empty value followed by a space is empty. Before, the parser skipped the
// space and took the next "key=value" word (the password) as the value.
func TestEmptyValueDoesNotSwallowNextKey527(t *testing.T) {
	for _, key := range []string{"sslmode", "securityLevel"} {
		dsn := "host=h port=5480 dbname=db user=u " + key + "= password=" + canary527
		c, err := NewConnector(dsn)
		if err != nil {
			if strings.Contains(err.Error(), canary527) {
				t.Fatalf("%s: the error echoes the password", key)
			}
			t.Fatalf("%s: unexpected error", key)
		}
		if c.opts[key] != "" {
			t.Errorf("%s: value is not empty", key)
		}
		if c.opts["password"] != canary527 {
			t.Errorf("%s: the password key was lost", key)
		}
	}
	// libpq form with spaces around "=" still works.
	o := values{}
	if err := parseOpts("host = h port = 5480", o); err != nil || o["host"] != "h" || o["port"] != "5480" {
		t.Errorf("spaces around '=': %v %v", err, o)
	}
}
