package smartwire

import (
	"os"
	"strings"
	"testing"
)

// Issue #941: `go get` and the Go module proxy find a module only when its
// path is the repository URL plus the folder of go.mod, plus the major version
// suffix. The old path biz.smartassociates/... named no server, so nobody
// could fetch the driver. This test fails when the path drifts from that rule.
func TestModulePathResolvesFromGitHub941(t *testing.T) {
	data, err := os.ReadFile("go.mod")
	if err != nil {
		t.Fatal(err)
	}
	first := strings.SplitN(string(data), "\n", 2)[0]
	const want = "module github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12"
	if strings.TrimSpace(first) != want {
		t.Fatalf("go.mod first line = %q, want %q", first, want)
	}
}
