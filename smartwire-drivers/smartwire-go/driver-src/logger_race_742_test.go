package smartwire

// Offline tests for #742: the logger is process-wide. Each new connection
// ran Initialize on it, raced with the log calls of other connections, and
// a second pool with no logLevel switched the logging of the first pool off.
// Run with -race: the CI step and `go test -race -run 742` both apply.

import (
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

func logDirSize(t *testing.T, dir string) int64 {
	files, _ := filepath.Glob(filepath.Join(dir, "smartwire_go_*.log"))
	var n int64
	for _, f := range files {
		if st, err := os.Stat(f); err == nil {
			n += st.Size()
		}
	}
	return n
}

func TestSecondPoolKeepsTheFirstPoolLogging742(t *testing.T) {
	resetLoggerForTest()
	defer resetLoggerForTest()
	dir := t.TempDir() + string(os.PathSeparator)
	if _, err := NewConnector("host=x logLevel=INFO logPath=" + dir); err != nil {
		t.Fatal(err)
	}
	elog.Infoln("pool A before pool B")
	before := logDirSize(t, dir)
	if before == 0 {
		t.Fatal("pool A wrote no log")
	}
	// Pool B asks for nothing: it must not change the logging of pool A.
	if _, err := NewConnector("host=x"); err != nil {
		t.Fatal(err)
	}
	elog.Infoln("pool A after pool B")
	if after := logDirSize(t, dir); after <= before {
		t.Fatalf("pool B switched the log of pool A off: %d bytes before, %d after", before, after)
	}
	// Pool C asks for a different explicit setting: refuse it, because a
	// pool that asks for OFF must not log SQL text silently.
	_, err := NewConnector("host=x logLevel=OFF")
	if err == nil || !strings.Contains(err.Error(), "logLevel") {
		t.Fatalf("a conflicting logLevel was accepted: %v", err)
	}
	// The same setting again is accepted.
	if _, err := NewConnector("host=x logLevel=info logPath=" + dir); err != nil {
		t.Fatalf("the same setting was refused: %v", err)
	}
}

func TestConcurrentConnectsAndLogCallsDoNotRace742(t *testing.T) {
	resetLoggerForTest()
	defer resetLoggerForTest()
	dir := t.TempDir() + string(os.PathSeparator)
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(2)
		go func() {
			defer wg.Done()
			for j := 0; j < 20; j++ {
				if _, err := NewConnector("host=x logLevel=DEBUG logPath=" + dir); err != nil {
					t.Error(err)
					return
				}
			}
		}()
		go func() {
			defer wg.Done()
			for j := 0; j < 20; j++ {
				elog.Infoln("row", j)
				elog.Debugf("f", "x %d", j)
				_ = elog.Fatalf("f", "y %d", j)
			}
		}()
	}
	wg.Wait()
}
