package smartwire

// Offline regression tests for #862. A failed unload left a 0-byte or
// partial file, and the #656 no-overwrite rule then refused the retry. The
// driver now removes the file that this statement created by an exclusive
// create when the statement fails, but only when the name still points at
// that file (same device and inode, Lstat).

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// unloadRequest is the 'u' message that names the client file.
func unloadRequest(name string) []byte {
	b := []byte{'u', 0, 0, 0, 1}
	b = append(b, make([]byte, 26)...)
	b = append(b, be32(len(name))...)
	return append(b, name...)
}

// unloadData is the 'U' stream: the pad, one data block and DONE.
func unloadData(block string) []byte {
	b := []byte{'U', 0, 0, 0, 1, 0, 0, 0, 0}
	b = append(b, be32(EXTAB_SOCK_DATA)...)
	b = append(b, be32(len(block))...)
	b = append(b, block...)
	return append(b, be32(EXTAB_SOCK_DONE)...)
}

const refusedRow862 = "External Table : count of bad input rows reached maxerrors limit"

func failedUnload862(name string) []byte {
	return wireJoin(unloadRequest(name), unloadData("1|a\n"), wireError("ERROR:  "+refusedRow862), wireReady())
}

func TestFailedUnloadRemovesFileAndRetrySucceeds862(t *testing.T) {
	target := filepath.Join(t.TempDir(), "out.dat")
	cn, _ := scriptedConn(
		failedUnload862(target),
		unloadRequest(target), unloadData("1|a\n"), wireTag("INSERT 0 1"), wireReady(),
	)
	_, _, err := cn.simpleExec("create external table 'x' using (remotesource 'odbc') as select 1")
	if err == nil || !strings.Contains(err.Error(), refusedRow862) {
		t.Fatalf("the failed unload gave %v, want the server error", err)
	}
	if _, serr := os.Lstat(target); !os.IsNotExist(serr) {
		t.Fatalf("the failed unload left the file %s (%v)", target, serr)
	}
	if _, _, err := cn.simpleExec("create external table 'x' using (remotesource 'odbc') as select 1"); err != nil {
		t.Fatalf("the retry failed: %v", err)
	}
	if b, _ := os.ReadFile(target); string(b) != "1|a\n" {
		t.Fatalf("the retry wrote %q", b)
	}
}

func TestFailedUnloadKeepsSwappedName862(t *testing.T) {
	target := filepath.Join(t.TempDir(), "out.dat")
	cn, _ := scriptedConn(failedUnload862(target))
	// The swap happens after the open and before the error at 'Z'.
	unloadBeforeCleanup = func() {
		os.Rename(target, target+".moved")
		os.WriteFile(target, []byte("other\n"), 0o600)
	}
	defer func() { unloadBeforeCleanup = nil }()
	if _, _, err := cn.simpleExec("unload"); err == nil {
		t.Fatal("no error")
	}
	if b, _ := os.ReadFile(target); string(b) != "other\n" {
		t.Fatalf("the swapped file was changed: %q", b)
	}
	if _, err := os.Stat(target + ".moved"); err != nil {
		t.Fatalf("the created file was removed under its new name: %v", err)
	}
}

func TestFailedUnloadOverwriteKeepsFile862(t *testing.T) {
	target := filepath.Join(t.TempDir(), "out.dat")
	os.WriteFile(target, []byte("old\n"), 0o600)
	cn, _ := scriptedConn(failedUnload862(target))
	cn.opts = map[string]string{"unloadoverwrite": "true"}
	if _, _, err := cn.simpleExec("unload"); err == nil {
		t.Fatal("no error")
	}
	if _, err := os.Stat(target); err != nil {
		t.Fatalf("overwrite mode removed the file: %v", err)
	}
}

func TestFailedUnloadRemovalErrorInText862(t *testing.T) {
	target := filepath.Join(t.TempDir(), "out.dat")
	cn, _ := scriptedConn(failedUnload862(target))
	unloadRemove = func(string) error { return os.ErrPermission }
	defer func() { unloadRemove = os.Remove }()
	_, _, err := cn.simpleExec("unload")
	if err == nil || !strings.Contains(err.Error(), refusedRow862) || !strings.Contains(err.Error(), "could not remove") {
		t.Fatalf("error %v: want the server error and the removal failure", err)
	}
}
