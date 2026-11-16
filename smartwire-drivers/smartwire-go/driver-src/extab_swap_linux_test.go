//go:build linux
// +build linux

package smartwire

// Offline regression test for #98: a directory on the path is swapped for a
// symlink to outside localdatadir between the containment check and the
// open. No file may appear outside the root, and the open is refused.

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestExtTabParentSwapRefused(t *testing.T) {
	base, _ := filepath.EvalSymlinks(t.TempDir())
	root := filepath.Join(base, "root")
	outside := filepath.Join(base, "outside")
	sub := filepath.Join(root, "sub")
	for _, d := range []string{root, outside, sub} {
		if err := os.Mkdir(d, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	os.WriteFile(filepath.Join(sub, "in.dat"), []byte("inside"), 0o600)
	os.WriteFile(filepath.Join(outside, "in.dat"), []byte("OUTSIDE-SECRET"), 0o600)
	swap := func() {
		if err := os.Rename(sub, sub+".old"); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(outside, sub); err != nil {
			t.Fatal(err)
		}
	}
	unswap := func() {
		os.Remove(sub)
		os.Rename(sub+".old", sub)
	}
	cn := &conn{opts: values{"localdatadir": root}}
	target := filepath.Join(sub, "out.dat")
	if cn.checkedExtTabPath(target) == "" {
		t.Fatal("control: the containment check refused a path inside the root")
	}

	cases := []struct {
		name     string
		inWindow bool // swap after openBeneath resolved the parent
		path     string
		forWrite bool
	}{
		{"write swap before open", false, target, true},
		{"write swap in open window", true, target, true},
		{"load swap before open", false, filepath.Join(sub, "in.dat"), false},
		{"load swap in open window", true, filepath.Join(sub, "in.dat"), false},
	}
	for _, tc := range cases {
		if tc.inWindow {
			extTestAfterResolve = func() { extTestAfterResolve = nil; swap() }
		} else {
			swap()
		}
		f, err := cn.openExtTab(tc.path, tc.forWrite)
		extTestAfterResolve = nil
		if err == nil {
			f.Close()
			t.Fatalf("%s: open not refused", tc.name)
		}
		if !errors.Is(err, errExtTabRefused) {
			t.Fatalf("%s: err %v is not a policy refusal", tc.name, err)
		}
		if _, err := os.Lstat(filepath.Join(outside, "out.dat")); err == nil {
			t.Fatalf("%s: a file was created outside the root", tc.name)
		}
		t.Logf("ok %s: %v", tc.name, err)
		unswap()
	}

	// control: no swap, the write lands inside and fdRealPath agrees
	f, err := cn.openExtTab(target, true)
	if err != nil {
		t.Fatalf("control write: %v", err)
	}
	real, ok := fdRealPath(f)
	f.Close()
	if !ok || real != target {
		t.Fatalf("control: fdRealPath = %q %v, want %q", real, ok, target)
	}
}

// #122: with no descriptor walk (no /proc/self/fd), a write below a
// subdirectory is refused before any open, so a swapped parent cannot make a
// file appear outside the root; a write directly in the root still works.
func TestExtTabSubdirWriteRefusedWithoutWalk122(t *testing.T) {
	base, _ := filepath.EvalSymlinks(t.TempDir())
	root := filepath.Join(base, "root")
	outside := filepath.Join(base, "outside")
	sub := filepath.Join(root, "sub")
	for _, d := range []string{root, outside, sub} {
		if err := os.Mkdir(d, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	extTestNoProc = true
	defer func() { extTestNoProc = false }()
	cn := &conn{opts: values{"localdatadir": root}}
	if err := os.Rename(sub, sub+".old"); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, sub); err != nil {
		t.Fatal(err)
	}
	f, err := cn.openExtTab(filepath.Join(sub, "out.dat"), true)
	if err == nil {
		f.Close()
		t.Fatal("subdir write without a walk not refused")
	}
	if !errors.Is(err, errExtTabRefused) {
		t.Fatalf("err %v is not a policy refusal", err)
	}
	if _, err := os.Lstat(filepath.Join(outside, "out.dat")); err == nil {
		t.Fatal("a file was created outside the root")
	}
	f, err = cn.openExtTab(filepath.Join(root, "top.dat"), true)
	if err != nil {
		t.Fatalf("a write directly in the root must still work: %v", err)
	}
	f.Close()
}
