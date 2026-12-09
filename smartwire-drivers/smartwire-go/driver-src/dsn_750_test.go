package smartwire

import (
	"os"
	"strings"
	"testing"
)

// #750 part 1: a URL with an unknown scheme and a ?query went to the
// key=value parser, and the "unknown connection key" error showed the whole
// URL with the password.
func TestURLWithQueryDoesNotEchoPassword750(t *testing.T) {
	for _, dsn := range []string{
		"smartwire://SWPW:" + canary527 + "@host/SWTEST?sslmod=x",
		"smartwire://SWPW:" + canary527 + "@host/SWTEST?sslmode=require&securityLevel=1",
		"netezza://u:" + canary527 + "@h:5480/db?a=b",
		"host=h u:" + canary527 + "@x?k=v",
	} {
		_, err := NewConnector(dsn)
		if err == nil {
			t.Errorf("expected an error for a URL with scheme %q", strings.SplitN(dsn, ":", 2)[0])
			continue
		}
		if strings.Contains(err.Error(), canary527) {
			t.Errorf("the error echoes the password (scheme %q)", strings.SplitN(dsn, ":", 2)[0])
		}
	}
}

// A value that holds "://" is not a URL and must still parse.
func TestValueWithSchemeTextStillParses750(t *testing.T) {
	if _, err := NewConnector("password='a://b' host=h port=5480"); err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
}

// #750 part 2: with no port key, the driver must use the NPS port 5480 (as
// doc.go says), not the PostgreSQL port 5432.
func TestDefaultPortIs5480_750(t *testing.T) {
	t.Setenv("PGPORT", "")
	os.Unsetenv("PGPORT")
	c, err := NewConnector("host=h dbname=db user=u")
	if err != nil {
		t.Fatal(err)
	}
	if got := c.opts["port"]; got != "5480" {
		t.Fatalf("default port = %q, want 5480", got)
	}
}

// #750 part 3: an empty sslrootcert (a template with an unset variable) gave
// TLS with no certificate verification. It must be an error at once.
func TestEmptyRootCertIsRefused750(t *testing.T) {
	for _, dsn := range []string{
		"host=h port=5480 dbname=db user=u securityLevel=3 sslrootcert=''",
		"host=h port=5480 dbname=db user=u sslrootcert=",
		"host=h port=5480 dbname=db user=u sslmode=require sslrootcert='  '",
	} {
		_, err := NewConnector(dsn)
		if err == nil || !strings.Contains(err.Error(), "sslrootcert") {
			t.Errorf("%q: want an error that names sslrootcert, got %v", dsn, err)
		}
	}
}
