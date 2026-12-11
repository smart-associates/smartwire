//go:build ignore

// Live check of what the Go driver actually does for TLS and verification.
//
// The existing harness connects with sslmode=disable, so the TLS path was never
// exercised at all. This probes the real matrix: TLS off, TLS on unverified, and
// the two verifying modes with a pinned certificate — plus the negatives, since
// a verification setting that is silently ignored also connects.
//
//   SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_CERT_DIR=/certs go run tls_verify_manual.go
package main

import (
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	_ "github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12"
)

func try(host, dsn string) error {
	db, err := sql.Open("smartwire", dsn)
	if err != nil {
		return err
	}
	defer db.Close()
	var n int
	return db.QueryRow("SELECT 1").Scan(&n)
}

func main() {
	hosts := strings.Split(os.Getenv("SMARTWIRE_TEST_HOSTS"), ",")
	certDir := os.Getenv("SMARTWIRE_TEST_CERT_DIR")
	if len(hosts) == 0 || hosts[0] == "" || certDir == "" {
		fmt.Println("set SMARTWIRE_TEST_HOSTS and SMARTWIRE_TEST_CERT_DIR")
		os.Exit(2)
	}
	failures := 0
	for _, host := range hosts {
		pem := filepath.Join(certDir, host+".pem")
		wrong := filepath.Join(certDir, "wrong-cert.pem")
		base := fmt.Sprintf("host=%s port=5480 dbname=DEVELOPMENT user=admin password=password", host)

		cases := []struct {
			label      string
			dsn        string
			mustRefuse bool
		}{
			// TLS off entirely — the appliance in the field may not offer TLS at all.
			{"securityLevel=1 (unsecured)", base + " sslmode=disable securityLevel=1", false},
			// TLS on, unverified.
			{"securityLevel=3 sslmode=require (unverified)", base + " sslmode=require securityLevel=3", false},
			// Verifying, certificate pinned.
			{"sslmode=verify-ca + pinned", base + " sslmode=verify-ca securityLevel=3 sslrootcert=" + pem, false},
			{"sslmode=verify-full + pinned", base + " sslmode=verify-full securityLevel=3 sslrootcert=" + pem, false},
			// Negatives: the pin must actually be a pin.
			{"sslmode=verify-ca + WRONG cert", base + " sslmode=verify-ca securityLevel=3 sslrootcert=" + wrong, true},
			{"sslmode=verify-ca, NO cert", base + " sslmode=verify-ca securityLevel=3", true},
		}
		for _, c := range cases {
			err := try(host, c.dsn)
			switch {
			case c.mustRefuse && err == nil:
				fmt.Printf("[%s] [FAIL] %s -> CONNECTED; it must be refused\n", host, c.label)
				failures++
			case c.mustRefuse:
				fmt.Printf("[%s] [OK] %s -> refused, as it must be\n", host, c.label)
			case err != nil:
				fmt.Printf("[%s] [FAIL] %s -> %v\n", host, c.label, err)
				failures++
			default:
				fmt.Printf("[%s] [OK] %s -> connected\n", host, c.label)
			}
		}
	}
	if failures == 0 {
		fmt.Println("\nall checks passed")
		return
	}
	fmt.Printf("\n%d CHECK(S) FAILED\n", failures)
	os.Exit(1)
}
