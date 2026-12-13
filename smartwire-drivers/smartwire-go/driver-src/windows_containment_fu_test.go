package smartwire

// WINDOWS CONTAINMENT (review of #1126): a \\?\ prefix is removed BEFORE a
// path is resolved and again after it, so a ".." inside a \\?\ path is
// normalised before any inside-root check. A server path is checked only
// in its normalised form. The same test runs on Linux (where the driver
// removes the prefix too) and on Windows (the real case).

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const verbatim = `\\?\`

func TestVerbatimServerPathContainment_FU(t *testing.T) {
	elog.Initialize("OFF", "", "")
	base := t.TempDir()
	root := filepath.Join(base, "root")
	if err := os.MkdirAll(filepath.Join(root, "sub"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(base, "outside"), 0o700); err != nil {
		t.Fatal(err)
	}
	realRoot, err := resolvePlain(root)
	if err != nil {
		t.Fatal(err)
	}
	sep := string(filepath.Separator)
	for _, cfg := range []string{root, verbatim + realRoot} {
		cn := &conn{opts: values{"localdatadir": cfg}}
		// A verbatim path inside the root is the same file as its plain form.
		in := verbatim + realRoot + sep + "f.dat"
		if got := cn.checkedExtTabPath(in); got != filepath.Join(realRoot, "f.dat") {
			t.Errorf("localdatadir %q: %q gave %q (refusal %q), want %q", cfg, in, got, cn.extRefused, filepath.Join(realRoot, "f.dat"))
		}
		// A ".." inside a verbatim path must not step out of the root.
		cn.extRefused = ""
		out := verbatim + realRoot + sep + "sub" + sep + ".." + sep + ".." + sep + "outside" + sep + "f.dat"
		if got := cn.checkedExtTabPath(out); got != "" {
			t.Errorf("localdatadir %q: %q was accepted as %q", cfg, out, got)
		} else if !strings.Contains(cn.extRefused, "outside the configured localdatadir") {
			t.Errorf("localdatadir %q: %q refused for the wrong reason: %q", cfg, out, cn.extRefused)
		}
		if root := cn.extTabRoot(); root != realRoot {
			t.Errorf("localdatadir %q: extTabRoot %q, want %q", cfg, root, realRoot)
		}
	}
	// The load's own checks: the data file and the work directory.
	work := filepath.Join(realRoot, "sub")
	data := filepath.Join(work, "rows.txt")
	if err := os.WriteFile(data, []byte("1\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if !sameRealPath(verbatim+data, data) {
		t.Errorf("sameRealPath: the verbatim form of %q is not the file", data)
	}
	if sameRealPath(verbatim+work+sep+".."+sep+"sub"+sep+".."+sep+".."+sep+"outside"+sep+"rows.txt", data) {
		t.Error("sameRealPath: a verbatim path with '..' out of the root matched the load file")
	}
	cn := &conn{opts: values{}, loadDir: work}
	if got := cn.loadDirTarget(verbatim + work + sep + "x.nzlog"); got != filepath.Join(work, "x.nzlog") {
		t.Errorf("loadDirTarget: %q, want %q", got, filepath.Join(work, "x.nzlog"))
	}
	if got := cn.loadDirTarget(verbatim + work + sep + ".." + sep + ".." + sep + "outside" + sep + "x.nzlog"); got != "" {
		t.Errorf("loadDirTarget: a verbatim path with '..' out of the work directory gave %q", got)
	}
}
