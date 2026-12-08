package smartwire

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// #333: with localdatadir set, the server's log directory (/tmp) is outside
// it. The log must land inside localdatadir and the load must not be failed.
func TestLogFileRedirectedIntoLocalDataDir333(t *testing.T) {
	elog.Initialize("OFF", "", "")
	root := t.TempDir()
	serverDir := t.TempDir() // plays the server's /tmp
	var s bytes.Buffer
	s.Write(be32(4))
	s.WriteString("LOG!")
	s.Write(be32(0))
	cn := &conn{c: newFeedConn(s.Bytes()), opts: values{"localdatadir": root}}
	cn.getFileFromBE(serverDir, "job", 1)
	if cn.extRefused != "" {
		t.Fatalf("a good load would fail: %q", cn.extRefused)
	}
	if b, err := os.ReadFile(filepath.Join(root, "job.nzlog")); err != nil || string(b) != "LOG!" {
		t.Fatalf("log not written inside localdatadir: %q %v", b, err)
	}
	if _, err := os.Stat(filepath.Join(serverDir, "job.nzlog")); err == nil {
		t.Fatal("log written outside localdatadir")
	}
}

// A log file that cannot be written gives a notice, not a failed load.
func TestLogFileFailureIsNoticeOnly333(t *testing.T) {
	elog.Initialize("OFF", "", "")
	var s bytes.Buffer
	s.Write(be32(4))
	s.WriteString("LOG!")
	s.Write(be32(0))
	cn := &conn{c: newFeedConn(s.Bytes()), opts: values{"localdatadir": filepath.Join(t.TempDir(), "missing")}}
	cn.getFileFromBE("/tmp", "job", 1)
	if cn.extRefused != "" {
		t.Fatalf("load failed by a log problem: %q", cn.extRefused)
	}
	if !strings.Contains(strings.Join(cn.Notices(), "|"), "was not written") {
		t.Fatalf("no notice: %v", cn.Notices())
	}
}
