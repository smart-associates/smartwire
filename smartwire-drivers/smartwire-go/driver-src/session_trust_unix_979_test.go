//go:build unix

package smartwire

import (
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
)

// #979 precedence: machine < user < environment < connection string, and
// in one file the section of the target wins over [default].
func TestSessionPrecedence979(t *testing.T) {
	dir := t.TempDir()
	machine, user := filepath.Join(dir, "machine.conf"), filepath.Join(dir, "user.conf")
	writeSessionFile(t, machine, `[default]
client_application_name = from-machine
client_workstation_name = from-machine
client_user_id = from-machine
client_accounting_string = from-machine
priority = low

[NPS.Example.Test:5480/SALESDB]
client_application_name = from-machine-target

[other:5480/SALESDB]
client_application_name = other-target
`)
	writeSessionFile(t, user, `[default]
client_workstation_name = from-user
client_user_id = from-user
client_accounting_string = from-user
`)
	sessionTestEnv(t, envSessionMachine+"="+machine, envSessionUser+"="+user,
		"SMARTWIRE_SESSION_CLIENT_USER_ID=from-env", "SMARTWIRE_SESSION_CLIENT_ACCOUNTING_STRING=from-env")
	got, err := resolveSession(values{"host": "nps.example.test", "port": "5480", "dbname": "salesdb",
		"session.client_accounting_string": "from-dsn"})
	if err != nil {
		t.Fatal(err)
	}
	have := map[string]string{}
	for _, s := range got {
		have[s.row.name()] = s.literal + " <- " + s.source
	}
	for name, want := range map[string]string{
		"client_application_name":  "'from-machine-target' <- machine file " + machine + " [NPS.Example.Test:5480/SALESDB]",
		"client_workstation_name":  "'from-user' <- user file " + user + " [default]",
		"client_user_id":           "'from-env' <- environment SMARTWIRE_SESSION_*",
		"client_accounting_string": "'from-dsn' <- connection string session.*",
		"priority":                 "LOW <- machine file " + machine + " [default]",
	} {
		if have[name] != want {
			t.Errorf("%s: %q, want %q", name, have[name], want)
		}
	}
	if len(got) != 5 {
		t.Fatalf("%d settings: %v", len(got), have)
	}
}

func TestSessionTwoSectionsMatch979(t *testing.T) {
	dir := t.TempDir()
	user := filepath.Join(dir, "user.conf")
	writeSessionFile(t, user, "[h:5480/db]\npriority = low\n[H:05480/DB]\npriority = high\n")
	sessionTestEnv(t, envSessionMachine+"="+filepath.Join(dir, "none"), envSessionUser+"="+user)
	_, err := resolveSession(values{"host": "h", "port": "5480", "dbname": "db"})
	if err == nil || !strings.Contains(err.Error(), "both match this connection") {
		t.Fatalf("%v", err)
	}
}

// The trust check of a real file: each unsafe file is refused, and the
// error names the file and the reason.
func TestSessionFileTrust979(t *testing.T) {
	dir := t.TempDir()
	good := filepath.Join(dir, "good.conf")
	writeSessionFile(t, good, "[default]\npriority = low\n")

	groupW := filepath.Join(dir, "group.conf")
	writeSessionFile(t, groupW, "[default]\n")
	os.Chmod(groupW, 0o664)
	worldW := filepath.Join(dir, "world.conf")
	writeSessionFile(t, worldW, "[default]\n")
	os.Chmod(worldW, 0o646)
	link := filepath.Join(dir, "link.conf")
	if err := os.Symlink(good, link); err != nil {
		t.Fatal(err)
	}
	linkDir := filepath.Join(t.TempDir(), "linkdir")
	if err := os.Symlink(dir, linkDir); err != nil {
		t.Fatal(err)
	}
	fifo := filepath.Join(dir, "fifo.conf")
	if err := syscall.Mkfifo(fifo, 0o600); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct{ path, want string }{
		{groupW, "group-writable or world-writable"},
		{worldW, "group-writable or world-writable"},
		{link, "is a symbolic link"},
		{filepath.Join(linkDir, "good.conf"), "its folder"},
		{fifo, "not a regular file"},
	} {
		sessionTestEnv(t, envSessionMachine+"="+filepath.Join(dir, "none"), envSessionUser+"="+tc.path)
		_, err := resolveSession(values{"host": "h", "port": "5480", "dbname": "db"})
		if err == nil || !strings.Contains(err.Error(), tc.want) || !strings.Contains(err.Error(), tc.path) {
			t.Errorf("%s: %v, want %q", tc.path, err, tc.want)
		}
	}

	// The machine file must belong to root: here the test makes another
	// uid the "root" of the check.
	sessionTestEnv(t, envSessionMachine+"="+good, envSessionUser+"="+filepath.Join(dir, "none"))
	machineFileOwnerUID = os.Geteuid() + 1
	if _, err := resolveSession(values{}); err == nil || !strings.Contains(err.Error(), "not root") {
		t.Errorf("machine file of another owner: %v", err)
	}
	machineFileOwnerUID = os.Geteuid()
	got, err := resolveSession(values{})
	if err != nil || len(got) != 1 {
		t.Fatalf("trusted file: %v %v", got, err)
	}
}

// A site catalog is a machine-trust file too.
func TestSessionSiteCatalogTrust979(t *testing.T) {
	dir := t.TempDir()
	site := filepath.Join(dir, "site.json")
	writeSessionFile(t, site, string(sessionCatalogJSON))
	os.Chmod(site, 0o666)
	sessionTestEnv(t, envSessionMachine+"="+filepath.Join(dir, "none"), envSessionUser+"="+filepath.Join(dir, "none2"), envSessionCatalog+"="+site)
	if _, err := resolveSession(values{}); err == nil || !strings.Contains(err.Error(), "site catalog") {
		t.Fatalf("world-writable site catalog: %v", err)
	}
	if _, err := resolveSession(values{}); err == nil {
		t.Fatal("the second connect used a cached catalog without the trust check")
	}
	missing := filepath.Join(dir, "missing.json")
	sessionTestEnv(t, envSessionMachine+"="+filepath.Join(dir, "none"), envSessionUser+"="+filepath.Join(dir, "none2"), envSessionCatalog+"="+missing)
	if _, err := resolveSession(values{}); err == nil || !strings.Contains(err.Error(), "does not exist") {
		t.Fatalf("missing site catalog: %v", err)
	}
}
