module smartwire-go-e2e

go 1.26.0

require github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12 v12.0.0-00010101000000-000000000000

require (
	github.com/golang-jwt/jwt/v5 v5.4.0 // indirect
	github.com/hashicorp/go-uuid v1.0.3 // indirect
	github.com/jcmturner/aescts/v2 v2.0.0 // indirect
	github.com/jcmturner/dnsutils/v2 v2.0.0 // indirect
	github.com/jcmturner/gofork v1.7.6 // indirect
	github.com/jcmturner/gokrb5/v8 v8.4.4 // indirect
	github.com/jcmturner/rpc/v2 v2.0.3 // indirect
	golang.org/x/crypto v0.33.0 // indirect
	golang.org/x/net v0.35.0 // indirect
	golang.org/x/sys v0.51.0 // indirect
)

replace github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12 => ../driver-src
