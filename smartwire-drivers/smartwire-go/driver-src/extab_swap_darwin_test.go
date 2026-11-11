//go:build darwin

package smartwire

// Offline regression test for #122 on macOS: a directory on the path is
// swapped for a symlink to outside localdatadir after the containment check.
// The os.Root walk (Go 1.24+) or the pre-1.24 subdirectory refusal must stop
// the open, and no file may appear outside the root.

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestExtTabParentSwapRefusedDarwin122(t *testing.T) {
	base, _ := filepath.EvalSymlinks(t.TempDir())
	root := filepath.Join(base, "root")
	outside := filepath.Join(base, "outside")
	sub := filepath.Join(root, "sub")
	for _, d := range []string{root, outside, sub} {
		if err := os.Mkdir(d, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	cn := &conn{opts: values{"localdatadir": root}}
	target := filepath.Join(sub, "out.dat")
	if cn.checkedExtTabPath(target) == "" {
		t.Fatal("control: the containment check refused a path inside the root")
	}
	if err := os.Rename(sub, sub+".old"); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, sub); err != nil {
		t.Fatal(err)
	}
	f, err := cn.openExtTab(target, true)
	if err == nil {
		f.Close()
		t.Fatal("write after a parent swap not refused")
	}
	if !errors.Is(err, errExtTabRefused) {
		t.Fatalf("err %v is not a policy refusal", err)
	}
	if _, err := os.Lstat(filepath.Join(outside, "out.dat")); err == nil {
		t.Fatal("a file was created outside the root")
	}
	t.Logf("refused: %v", err)
	os.Remove(sub)
	os.Rename(sub+".old", sub)
	f, err = cn.openExtTab(target, true)
	if err != nil {
		t.Fatalf("control write below a subdirectory without a swap: %v", err)
	}
	f.Close()
}
