package smartwire

import (
	"log"
	"testing"
)

// #525: a malformed DSN as the first use of the driver crashed the process.
// parseOpts called elog.Fatalf before elog.Initialize, and the Fatal logger
// was nil. The test sets the loggers back to nil to model a fresh process.
func TestMalformedDSNFreshProcessNoPanic525(t *testing.T) {
	saved := [3]*log.Logger{Debug, Info, Fatal}
	defer func() { Debug, Info, Fatal = saved[0], saved[1], saved[2] }()
	for _, dsn := range []string{
		"host=x port",
		"host=x password='abc",
		`host=x password=abc\`,
		"netezza://u:p@host:5480/db",
	} {
		Debug, Info, Fatal = nil, nil, nil
		func() {
			defer func() {
				if r := recover(); r != nil {
					t.Errorf("DSN %d panics: %v", len(dsn), r)
				}
			}()
			if _, err := NewConnector(dsn); err == nil {
				t.Errorf("DSN %d: expected an error", len(dsn))
			}
		}()
	}
	// A logger call before Initialize must not panic either.
	Debug, Info, Fatal = nil, nil, nil
	func() {
		defer func() {
			if r := recover(); r != nil {
				t.Errorf("logger call before Initialize panics: %v", r)
			}
		}()
		_ = elog.Fatalf("f", "x %d", 1)
		elog.Debugln("x")
		elog.Infoln("x")
	}()
}
