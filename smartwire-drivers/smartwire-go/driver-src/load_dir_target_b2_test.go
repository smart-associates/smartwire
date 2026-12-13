package smartwire

import (
	"os"
	"path/filepath"
	"testing"
)

// The review of PR #1113, NOTE 4: the log path that the check accepts is
// the path that the driver opens. A name through a link to the work
// directory gives the canonical path inside the work directory.
func TestLoadDirTargetOpensTheCheckedPath_B2(t *testing.T) {
	root := t.TempDir()
	real, err := filepath.EvalSymlinks(root)
	if err != nil {
		t.Fatal(err)
	}
	work := filepath.Join(real, "work")
	if err := os.Mkdir(work, 0o700); err != nil {
		t.Fatal(err)
	}
	cn := &conn{loadDir: work}
	link := filepath.Join(real, "link")
	if err := os.Symlink(work, link); err != nil {
		t.Skipf("no symbolic link here: %v", err)
	}
	if got, want := cn.loadDirTarget(filepath.Join(link, "job.nzlog")), filepath.Join(work, "job.nzlog"); got != want {
		t.Fatalf("through the link: %q, want %q", got, want)
	}
	if got := cn.loadDirTarget(filepath.Join(work, "job.nzlog")); got != filepath.Join(work, "job.nzlog") {
		t.Fatalf("direct: %q", got)
	}
	for _, p := range []string{filepath.Join(real, "job.nzlog"), filepath.Join(work, "sub", "job.nzlog"), "job.nzlog", filepath.Join(work, "..")} {
		if got := cn.loadDirTarget(p); got != "" {
			t.Errorf("%q: %q, want refused", p, got)
		}
	}
}
