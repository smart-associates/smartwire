//go:build !windows
// +build !windows

package smartwire

// Offline tests for #656: an unload never replaces an existing client file
// unless unloadoverwrite=true. No appliance, no network.

import (
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
)

func TestUnloadRefusesExistingFile656(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, withRoot := range []bool{true, false} {
		root := t.TempDir()
		target := filepath.Join(root, "t656.dat")
		if err := os.WriteFile(target, []byte("KEEP-ME\n"), 0644); err != nil {
			t.Fatal(err)
		}
		opts := values{}
		if withRoot {
			opts["localdatadir"] = root
		}
		cn := &conn{c: newFeedConn(unloadScript(target, []byte("NEW-ROW\n"))), opts: opts}
		_, _, err := cn.simpleExec("select 1")
		if err == nil || !strings.Contains(err.Error(), target) || !strings.Contains(err.Error(), "unloadoverwrite") {
			t.Fatalf("root=%v: unload over an existing file not refused clearly: %v", withRoot, err)
		}
		if cn.bad {
			t.Fatalf("root=%v: the refusal broke the session", withRoot)
		}
		if b, _ := os.ReadFile(target); string(b) != "KEEP-ME\n" {
			t.Fatalf("root=%v: existing file changed: %q", withRoot, b)
		}
	}
}

func TestUnloadRefusesExistingSymlink656(t *testing.T) {
	elog.Initialize("OFF", "", "")
	dir := t.TempDir()
	victim := filepath.Join(dir, "victim")
	os.WriteFile(victim, []byte("KEEP-ME\n"), 0644)
	link := filepath.Join(dir, "link.dat")
	if err := os.Symlink(victim, link); err != nil {
		t.Fatal(err)
	}
	cn := &conn{c: newFeedConn(unloadScript(link, []byte("NEW-ROW\n"))), opts: values{}}
	if _, _, err := cn.simpleExec("select 1"); err == nil {
		t.Fatal("unload through an existing symlink not refused")
	}
	if b, _ := os.ReadFile(victim); string(b) != "KEEP-ME\n" {
		t.Fatalf("symlink target changed: %q", b)
	}
}

func TestUnloadNewFileAndOverwriteOption656(t *testing.T) {
	elog.Initialize("OFF", "", "")
	root := t.TempDir()
	target := filepath.Join(root, "new.dat")
	cn := &conn{c: newFeedConn(unloadScript(target, []byte("ROW\n"))), opts: values{}}
	if _, _, err := cn.simpleExec("select 1"); err != nil {
		t.Fatalf("new file: %v", err)
	}
	cn = &conn{c: newFeedConn(unloadScript(target, []byte("ROW2\n"))), opts: values{"unloadoverwrite": "true"}}
	if _, _, err := cn.simpleExec("select 1"); err != nil {
		t.Fatalf("overwrite option: %v", err)
	}
	if b, _ := os.ReadFile(target); string(b) != "ROW2\n" {
		t.Fatalf("overwrite wrote %q", b)
	}
	if !isDriverSetting("unloadoverwrite") {
		t.Fatal("unloadoverwrite would go to the server in the startup packet")
	}
}

func TestUnloadExistingFifoStillWorks656(t *testing.T) {
	elog.Initialize("OFF", "", "")
	root := t.TempDir()
	fifo := filepath.Join(root, "pipe")
	if err := syscall.Mkfifo(fifo, 0600); err != nil {
		t.Skipf("mkfifo: %v", err)
	}
	got := make(chan string, 1)
	go func() { b, _ := os.ReadFile(fifo); got <- string(b) }()
	cn := &conn{c: newFeedConn(unloadScript(fifo, []byte("ROW\n"))), opts: values{}}
	if _, _, err := cn.simpleExec("select 1"); err != nil {
		t.Fatalf("fifo: %v", err)
	}
	if b := <-got; b != "ROW\n" {
		t.Fatalf("fifo reader got %q", b)
	}
}

// The server names the log file too: an existing log file is kept (the log
// is skipped with a notice, the load does not fail), without a root as well.
func TestLogFileRefusesExistingFile656(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, withRoot := range []bool{true, false} {
		root := t.TempDir()
		log := filepath.Join(root, "job.nzlog")
		os.WriteFile(log, []byte("KEEP-ME\n"), 0644)
		opts := values{}
		if withRoot {
			opts["localdatadir"] = root
		}
		feed := append(append(be32(4), []byte("LOG!")...), be32(0)...)
		cn := &conn{c: newFeedConn(feed), opts: opts}
		cn.getFileFromBE(root, "job", 1)
		if cn.extRefused != "" {
			t.Fatalf("root=%v: log refusal failed the load: %q", withRoot, cn.extRefused)
		}
		if n := strings.Join(cn.Notices(), "|"); !strings.Contains(n, "unloadoverwrite") {
			t.Fatalf("root=%v: no notice: %q", withRoot, n)
		}
		if b, _ := os.ReadFile(log); string(b) != "KEEP-ME\n" {
			t.Fatalf("root=%v: log file replaced: %q", withRoot, b)
		}
	}
}

// The DSN check accepts the key and refuses a bad value (found in the live run).
func TestUnloadOverwriteKeyAccepted656(t *testing.T) {
	if err := checkConnKeys(values{"unloadoverwrite": "true"}); err != nil {
		t.Fatalf("key refused: %v", err)
	}
	if err := checkConnKeys(values{"unloadoverwrite": "maybe"}); err == nil {
		t.Fatal("a bad value was accepted")
	}
}
