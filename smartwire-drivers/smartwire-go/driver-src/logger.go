package smartwire

import (
	"fmt"
	"io"
	"io/ioutil"
	"log"
	"os"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

var (
	Debug *log.Logger
	Info  *log.Logger
	Fatal *log.Logger
)

/*Valid log levels : DEBUG, INFO, FATAL, OFF*/
type NZLogger struct {
	LogLevel          string
	LogPath           string
	AdditionalLogFile string
	logFh             *os.File // current log file; closed on re-Initialize
}

var elog *NZLogger = &NZLogger{}

// #742: the logger is process-wide, but every new connection ran Initialize
// on it. Initialize wrote the globals and swapped the file handle while other
// connections logged (a data race), and a pool with no logLevel switched the
// logging of another pool off. logMu now guards the globals, the log calls
// read them under the lock, and a DSN configures the logger only once.
var logMu sync.RWMutex

// dsnLogSet holds the first explicit logger setting that a DSN gave
// (logLevel, logPath, additionalLogFile). Empty means no DSN set one.
var dsnLogSet string

// configureFromDSN applies the logger setting of a DSN. A DSN with no
// logLevel changes nothing. The first DSN with a logLevel configures the
// logger. A later DSN with a different setting gets an error: the logger is
// process-wide, and a pool that asks for OFF must not log SQL text because
// another pool asked for INFO.
func (elog *NZLogger) configureFromDSN(logLevel, logPath, additionalLogFile string) error {
	if logLevel == "" {
		return nil
	}
	// Any level other than DEBUG, INFO and FATAL logs nothing, so the paths
	// do not matter for it and every such setting is the same as OFF.
	key := "OFF"
	switch lv := strings.ToUpper(logLevel); lv {
	case "DEBUG", "INFO", "FATAL":
		key = lv + "\x00" + logPath + "\x00" + additionalLogFile
	}
	logMu.Lock()
	defer logMu.Unlock()
	if dsnLogSet != "" {
		if dsnLogSet == key {
			return nil
		}
		return fmt.Errorf("smartwire: logLevel=%s logPath=%q additionalLogFile=%q conflicts with the setting of an earlier connection (logLevel=%s logPath=%q); the Go driver log is process-wide, so all connections must use the same logLevel, logPath and additionalLogFile",
			logLevel, logPath, additionalLogFile, elog.LogLevel, elog.LogPath)
	}
	if err := elog.initializeLocked(logLevel, logPath, additionalLogFile); err != nil {
		return err
	}
	dsnLogSet = key
	return nil
}

// resetLoggerForTest clears the DSN setting and turns logging off.
func resetLoggerForTest() {
	logMu.Lock()
	defer logMu.Unlock()
	dsnLogSet = ""
	_ = elog.initializeLocked("OFF", "", "")
}

// logTo writes one line to l under the read lock (#742). The prefix goes
// into the line, because SetPrefix on a shared logger mixes the prefixes of
// concurrent callers.
func logTo(l **log.Logger, line string) {
	logMu.RLock()
	defer logMu.RUnlock()
	loggerOr(*l).Print(line)
}

// logEnabled reports whether a line sent to *l would be written anywhere.
// The driver sets a discarding logger for every level that is off, and the
// hot paths (row decode runs a Debug line per field) must not pay for the
// caller lookup or the formatting of a line that nobody reads. A caller may
// also set the exported loggers by hand, so the check looks at the real
// output and not at the LogLevel text.
func logEnabled(l **log.Logger) bool {
	logMu.RLock()
	defer logMu.RUnlock()
	return *l != nil && (*l).Writer() != io.Discard
}

// anyLogEnabled is true when at least one level writes somewhere.
func anyLogEnabled() bool {
	logMu.RLock()
	defer logMu.RUnlock()
	for _, l := range [...]*log.Logger{Debug, Info, Fatal} {
		if l != nil && l.Writer() != io.Discard {
			return true
		}
	}
	return false
}

// #525: the loggers were nil until the first Initialize, which runs at the
// end of parseOpts. A malformed DSN as the first use of the driver called
// elog.Fatalf before that and the process crashed with a nil pointer panic.
// The package now starts with discard loggers, and every log call checks for
// nil, because Debug, Info and Fatal are exported and a caller can reset them.
func init() { Init() }

func loggerOr(l *log.Logger) *log.Logger {
	if l == nil {
		return log.New(ioutil.Discard, "", 0)
	}
	return l
}

/* Create logger handler with some predefined prefix setting,
 * this will be overwritten in actual logging.
 * Mostly this setting is not used
 */
func Init() {
	logMu.Lock()
	defer logMu.Unlock()
	initLocked()
}

// initLocked is Init for a caller that holds logMu. The loggers have no
// prefix and no flags: the wrappers below put the prefix into the line.
func initLocked() {

	Debug = log.New(ioutil.Discard,
		"", 0)

	Info = log.New(ioutil.Discard,
		"", 0)

	Fatal = log.New(ioutil.Discard,
		"", 0)
}

/* Initialize logger and set output to file */
// Initialize sets the logger for the whole process. Connections do not call
// it (#742); they call configureFromDSN.
func (elog *NZLogger) Initialize(logLevel, logPath, additionalLogFile string) (err error) {
	logMu.Lock()
	defer logMu.Unlock()
	return elog.initializeLocked(logLevel, logPath, additionalLogFile)
}

func (elog *NZLogger) initializeLocked(logLevel, logPath, additionalLogFile string) (err error) {
	elog.LogLevel = logLevel
	elog.LogPath = logPath
	elog.AdditionalLogFile = additionalLogFile

	var fname string
	/* Overwrite log level mentioned in conf, if its blank use default case */
	if elog.LogLevel != "" {
		elog.LogLevel = strings.ToUpper(elog.LogLevel)
	} else {
		// Default OFF, not INFO: logging is opt-in. INFO logs every SQL
		// statement, and with no logPath the file lands in the process CWD
		// -- upstream's default silently wrote query logs onto every
		// consumer's disk (and leaked an fd per pooled connection, see
		// below). Set logLevel explicitly to enable logging.
		elog.LogLevel = "OFF"
	}

	// Anything that is not DEBUG/INFO/FATAL creates no log file at all. (The
	// old condition was `== "OFF" && != DEBUG && ...`, a tautology that only
	// matched the literal "OFF" and opened a banner-only file for any typo.)
	if elog.LogLevel != "DEBUG" && elog.LogLevel != "INFO" && elog.LogLevel != "FATAL" {
		initLocked() //It will initialize and discard all stream output. Log file won't be created
		return
	}

	if elog.LogPath != "" {
		fname = elog.LogPath + fmt.Sprintf("smartwire_go_%d.log", os.Getpid())
	} else {
		fname = fmt.Sprintf("smartwire_go_%d.log", os.Getpid())
	}

	// database/sql opens a new driver connection per pool slot and each one
	// runs Initialize; without closing the previous handle every pooled
	// connection leaked a log fd for the life of the process.
	if elog.logFh != nil {
		elog.logFh.Close()
		elog.logFh = nil
	}
	/* Open file with permissions USER:read and write; GROUP&OTHERS:read */
	fh, err := os.OpenFile(fname, os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0644)
	if err != nil {
		return err
	}
	elog.logFh = fh
	var additionalFh *os.File
	if elog.AdditionalLogFile != "" {
		if strings.ToUpper(elog.AdditionalLogFile) == "STDOUT" {
			additionalFh = os.Stdout
		} else {
			additionalFh, err = os.OpenFile(elog.AdditionalLogFile, os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0644)
		}
		if err != nil {
			return err
		}
	}

	var multiFileHandler io.Writer
	if additionalFh != nil {
		multiFileHandler = io.MultiWriter(fh, additionalFh)
	} else {
		multiFileHandler = io.MultiWriter(fh)
	}

	logBanner(multiFileHandler)

	initLocked()
	switch elog.LogLevel {
	// Sequence of log level case matters. Should not be changed
	case "DEBUG":
		Debug.SetOutput(multiFileHandler)
		fallthrough
	case "INFO":
		Info.SetOutput(multiFileHandler)
		fallthrough
	case "FATAL":
		Fatal.SetOutput(multiFileHandler)

		// case default : //It will do nothing to discard the log output but log file with banner will be generated
	}
	return nil
}

/* Used to write banner for logger. ToDo:Add more info related to server */
func logBanner(fh io.Writer) {
	fmt.Fprintln(fh, "---------------- IBM PDA Log -----------------")
	fmt.Fprintln(fh, "----------------------------------------------")

}

/* Prefix string created with specific format, will be used in debug and fatal logging */
func prefixString() string {
	prefixStr := fmt.Sprintf("%s [%d] ", time.Now().UTC().Format("2006-01-02 15:04:05 EST"), os.Getpid())
	return prefixStr
}

/* Wrappers to print functions to change pefix format */
func (elog *NZLogger) Debugf(fname string, s string, args ...interface{}) {
	if !logEnabled(&Debug) {
		return
	}
	prefixStr := prefixString() + "[DEBUG] " + fname + " "
	logTo(&Debug, prefixStr+fmt.Sprintf(s, args...))
}

/* Used for adding debug log without format */
func (elog *NZLogger) Debugln(args ...interface{}) {
	if !logEnabled(&Debug) {
		return
	}
	prefixStr := prefixString() + "[DEBUG] "
	logTo(&Debug, prefixStr+fmt.Sprintln(args...))
}

/* Info logger adds messages for client */
func (elog *NZLogger) Infof(fname string, s string, args ...interface{}) {
	if !logEnabled(&Info) {
		return
	}
	prefixStr := prefixString() + "[INFO] " + fname + " "
	logTo(&Info, prefixStr+fmt.Sprintf(s, args...))
}

func (elog *NZLogger) Infoln(args ...interface{}) {
	if !logEnabled(&Info) {
		return
	}
	prefixStr := prefixString() + "[INFO] "
	logTo(&Info, prefixStr+fmt.Sprintln(args...))
}

/* Fatal logs error and returns error*/
func (elog *NZLogger) Fatalf(fname string, s string, args ...interface{}) error {
	if logEnabled(&Fatal) {
		prefixStr := prefixString() + "[FATAL] " + fname + " "
		logTo(&Fatal, prefixStr+fmt.Sprintf(s, args...))
	}
	return fmt.Errorf(s, args...)
}

func (elog *NZLogger) Fatalln(fname string, args ...interface{}) error {
	if logEnabled(&Fatal) {
		prefixStr := prefixString() + "[FATAL] " + fname + " "
		logTo(&Fatal, prefixStr+fmt.Sprintln(args...))
	}
	// Fatalln's args are values, not a format string + operands, so the
	// returned error must be rendered the same way Println just rendered
	// them. `fmt.Errorf("", args...)` produced an error whose whole text was
	// `%!(EXTRA ...)` -- the caller's reason was thrown away -- and it is a
	// `go vet` failure, which blocks `go test` for the entire package.
	// Sprint, not Sprintln: an error string must not carry a trailing newline.
	return fmt.Errorf("%s", fmt.Sprint(args...))
}

/* Function name is determined from caller stack at runtime
 * Returns function name with line number
 */
// callerLookups counts the runtime.Caller calls of funName (test hook).
var callerLookups atomic.Int64

// funName returns "" when every log level is off: the name is only text for
// a log line, and runtime.Caller cost 62% of the CPU of a SELECT * (#perf).
func funName(depthList ...int) string {
	if !anyLogEnabled() {
		return ""
	}
	callerLookups.Add(1)
	var depth int
	if depthList == nil {
		depth = 1
	} else {
		depth = depthList[0]
	}
	function, _, line, _ := runtime.Caller(depth)
	return fmt.Sprintf("%s %d :", runtime.FuncForPC(function).Name(), line)
}

/* Returns only <filename>.<function_name> and <line_number> */
func chopPath(orig string) string {
	ind := strings.LastIndex(orig, "/")
	if ind == -1 {
		return orig
	} else {
		return orig[ind+1:]
	}
}
