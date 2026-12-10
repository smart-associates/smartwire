//go:build !windows
// +build !windows

package smartwire

// Offline tests for #656: an unload never replaces an existing client file
// unless unloadoverwrite=true. No appliance, no network.

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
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
	r, err := os.OpenFile(fifo, os.O_RDONLY|syscall.O_NONBLOCK, 0) // the reader first
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	cn := &conn{c: newFeedConn(unloadScript(fifo, []byte("ROW\n"))), opts: values{}}
	if _, _, err := cn.simpleExec("select 1"); err != nil {
		t.Fatalf("fifo: %v", err)
	}
	b := make([]byte, 64)
	if n, _ := r.Read(b); string(b[:n]) != "ROW\n" {
		t.Fatalf("fifo reader got %q", b[:n])
	}
}

// The server names the log file too (owner decision on #656): an existing
// log file is kept, the new log goes to job.nzlog.2, then job.nzlog.3, and
// the notice names the new file. Even with unloadoverwrite=true.
func TestLogFileUniqueName656(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, withRoot := range []bool{true, false} {
		root := t.TempDir()
		log := filepath.Join(root, "job.nzlog")
		os.WriteFile(log, []byte("KEEP-ME\n"), 0644)
		opts := values{"unloadoverwrite": "true"}
		if withRoot {
			opts["localdatadir"] = root
		}
		for n, body := range []string{"LOG2", "LOG3"} {
			feed := append(append(be32(4), []byte(body)...), be32(0)...)
			cn := &conn{c: newFeedConn(feed), opts: opts}
			cn.getFileFromBE(root, "job", 1)
			want := fmt.Sprintf("%s.%d", log, n+2)
			if cn.extRefused != "" {
				t.Fatalf("root=%v: log failed the load: %q", withRoot, cn.extRefused)
			}
			if notes := strings.Join(cn.Notices(), "|"); !strings.Contains(notes, want) {
				t.Fatalf("root=%v: notice does not name %s: %q", withRoot, want, notes)
			}
			if b, _ := os.ReadFile(want); string(b) != body {
				t.Fatalf("root=%v: %s holds %q", withRoot, want, b)
			}
		}
		if b, _ := os.ReadFile(log); string(b) != "KEEP-ME\n" {
			t.Fatalf("root=%v: old log changed: %q", withRoot, b)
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

// With unloadoverwrite=true and no localdatadir, a final symlink is still
// refused and its target keeps its content (coordinator decision, #656).
func TestUnloadOverwriteRefusesSymlink656(t *testing.T) {
	elog.Initialize("OFF", "", "")
	dir := t.TempDir()
	victim := filepath.Join(dir, "victim")
	os.WriteFile(victim, []byte("KEEP-ME\n"), 0644)
	link := filepath.Join(dir, "link.dat")
	if err := os.Symlink(victim, link); err != nil {
		t.Fatal(err)
	}
	cn := &conn{c: newFeedConn(unloadScript(link, []byte("NEW-ROW\n"))), opts: values{"unloadoverwrite": "true"}}
	_, _, err := cn.simpleExec("select 1")
	if err == nil || !strings.Contains(err.Error(), "symbolic link") {
		t.Fatalf("overwrite through a symlink not refused: %v", err)
	}
	if b, _ := os.ReadFile(victim); string(b) != "KEEP-ME\n" {
		t.Fatalf("symlink target changed: %q", b)
	}
}

// With unloadoverwrite=true a device is refused: the opened handle must be a
// regular file or a FIFO (#656 review).
func TestUnloadOverwriteRefusesDevice656(t *testing.T) {
	elog.Initialize("OFF", "", "")
	cn := &conn{c: newFeedConn(unloadScript("/dev/zero", []byte("ROW\n"))), opts: values{"unloadoverwrite": "true"}}
	if _, _, err := cn.simpleExec("select 1"); err == nil || !strings.Contains(err.Error(), "not a regular file") {
		t.Fatalf("unload to a device not refused: %v", err)
	}
}

// An existing FIFO at a log name counts as taken: the log goes to name.2 and
// nothing is written into the FIFO (#656 review).
func TestLogFileFifoIsTaken656(t *testing.T) {
	elog.Initialize("OFF", "", "")
	root := t.TempDir()
	log := filepath.Join(root, "job.nzlog")
	if err := syscall.Mkfifo(log, 0600); err != nil {
		t.Skipf("mkfifo: %v", err)
	}
	feed := append(append(be32(4), []byte("LOG2")...), be32(0)...)
	cn := &conn{c: newFeedConn(feed), opts: values{}}
	cn.getFileFromBE(root, "job", 1)
	if b, _ := os.ReadFile(log + ".2"); string(b) != "LOG2" {
		t.Fatalf("log not in .2: %q, notices %q", b, cn.Notices())
	}
}

func TestUnloadOverwriteYesRefused656(t *testing.T) {
	if err := checkConnKeys(values{"unloadoverwrite": "yes"}); err == nil {
		t.Fatal("unloadoverwrite=yes was accepted and would read as false")
	}
}

// A FIFO with no reader is refused at once, never a wait without end, and
// the session stays usable (#656 review).
func TestUnloadFifoNoReader656(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, overwrite := range []string{"false", "true"} {
		root := t.TempDir()
		fifo := filepath.Join(root, "pipe")
		if err := syscall.Mkfifo(fifo, 0600); err != nil {
			t.Skipf("mkfifo: %v", err)
		}
		done := make(chan error, 1)
		go func() {
			cn := &conn{c: newFeedConn(unloadScript(fifo, []byte("ROW\n"))), opts: values{"unloadoverwrite": overwrite}}
			_, _, err := cn.simpleExec("select 1")
			if err == nil && cn.bad {
				err = fmt.Errorf("session bad")
			}
			done <- err
		}()
		select {
		case err := <-done:
			if err == nil || !strings.Contains(err.Error(), "no reader") {
				t.Fatalf("overwrite=%s: FIFO with no reader not refused: %v", overwrite, err)
			}
		case <-time.After(5 * time.Second):
			t.Fatalf("overwrite=%s: the open hung on a FIFO with no reader", overwrite)
		}
	}
}

// unloadtimestamp=true (owner decision, #656): a taken name gives
// NAME.YYYYMMDD-HHMMSS, then .2; the old files keep their content, and the
// notice names the new file. unloadoverwrite wins when both are set.
func TestUnloadTimestamp656(t *testing.T) {
	elog.Initialize("OFF", "", "")
	fixed := time.Date(2026, 12, 10, 9, 8, 7, 0, time.Local)
	timeNow = func() time.Time { return fixed }
	defer func() { timeNow = time.Now }()
	for _, withRoot := range []bool{false, true} {
		root := t.TempDir()
		target := filepath.Join(root, "t656.dat")
		os.WriteFile(target, []byte("KEEP-ME\n"), 0644)
		opts := values{"unloadtimestamp": "true"}
		if withRoot {
			opts["localdatadir"] = root
		}
		stamped := target + ".20261210-090807"
		for i, want := range []string{stamped, stamped + ".2"} {
			cn := &conn{c: newFeedConn(unloadScript(target, []byte("ROW\n"))), opts: opts}
			if _, _, err := cn.simpleExec("select 1"); err != nil {
				t.Fatalf("root=%v unload %d: %v", withRoot, i, err)
			}
			if b, _ := os.ReadFile(want); string(b) != "ROW\n" {
				t.Fatalf("root=%v: %s holds %q", withRoot, want, b)
			}
			if n := strings.Join(cn.Notices(), "|"); !strings.Contains(n, want) {
				t.Fatalf("root=%v: notice does not name %s: %q", withRoot, want, n)
			}
		}
		if b, _ := os.ReadFile(target); string(b) != "KEEP-ME\n" {
			t.Fatalf("root=%v: old file changed: %q", withRoot, b)
		}
		// A symlink at the stamped name is a taken name, never followed.
		os.Remove(stamped + ".2")
		victim := filepath.Join(root, "victim")
		os.WriteFile(victim, []byte("V\n"), 0644)
		os.Symlink(victim, stamped+".2")
		cn := &conn{c: newFeedConn(unloadScript(target, []byte("ROW\n"))), opts: opts}
		if _, _, err := cn.simpleExec("select 1"); err != nil {
			t.Fatalf("root=%v: %v", withRoot, err)
		}
		if b, _ := os.ReadFile(victim); string(b) != "V\n" {
			t.Fatalf("root=%v: symlink followed", withRoot)
		}
		// Both options: overwrite wins.
		opts["unloadoverwrite"] = "true"
		cn = &conn{c: newFeedConn(unloadScript(target, []byte("NEW\n"))), opts: opts}
		if _, _, err := cn.simpleExec("select 1"); err != nil {
			t.Fatalf("root=%v overwrite+timestamp: %v", withRoot, err)
		}
		if b, _ := os.ReadFile(target); string(b) != "NEW\n" {
			t.Fatalf("root=%v: overwrite did not win: %q", withRoot, b)
		}
	}
	if err := checkConnKeys(values{"unloadtimestamp": "maybe"}); err == nil {
		t.Fatal("a bad unloadtimestamp value was accepted")
	}
}
