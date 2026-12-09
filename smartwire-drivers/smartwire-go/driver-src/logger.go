package smartwire

import (
	"fmt"
	"io"
	"io/ioutil"
	"log"
	"os"
	"runtime"
	"strings"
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

	Debug = log.New(ioutil.Discard,
		"DEBUG: ",
		log.Ldate|log.Lmicroseconds|log.Lshortfile)

	Info = log.New(ioutil.Discard,
		"INFO: ",
		log.Ldate|log.Lmicroseconds|log.Lshortfile)

	Fatal = log.New(ioutil.Discard,
		"FATAL: ",
		log.Ldate|log.Lmicroseconds|log.Lshortfile)
}

/* Initialize logger and set output to file */
func (elog *NZLogger) Initialize(logLevel, logPath, additionalLogFile string) (err error) {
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
		Init() //It will initialize and discard all stream output. Log file won't be created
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

	Init()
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
func (elog NZLogger) Debugf(fname string, s string, args ...interface{}) {
	prefixStr := prefixString() + "[DEBUG] " + fname + " "
	loggerOr(Debug).SetFlags(0)
	loggerOr(Debug).SetPrefix(prefixStr)

	loggerOr(Debug).Printf(s, args...)
}

/* Used for adding debug log without format */
func (elog NZLogger) Debugln(args ...interface{}) {
	prefixStr := prefixString() + "[DEBUG] "
	loggerOr(Debug).SetFlags(0)
	loggerOr(Debug).SetPrefix(prefixStr)

	loggerOr(Debug).Println(args...)
}

/* Info logger adds messages for client */
func (elog NZLogger) Infof(fname string, s string, args ...interface{}) {
	prefixStr := prefixString() + "[INFO] " + fname + " "
	loggerOr(Info).SetFlags(0)
	loggerOr(Info).SetPrefix(prefixStr)

	loggerOr(Info).Printf(s, args...)
}

func (elog NZLogger) Infoln(args ...interface{}) {
	prefixStr := prefixString() + "[INFO] "
	loggerOr(Info).SetFlags(0)
	loggerOr(Info).SetPrefix(prefixStr)

	loggerOr(Info).Println(args...)
}

/* Fatal logs error and returns error*/
func (elog NZLogger) Fatalf(fname string, s string, args ...interface{}) error {
	prefixStr := prefixString() + "[FATAL] " + fname + " "
	loggerOr(Fatal).SetFlags(0)
	loggerOr(Fatal).SetPrefix(prefixStr)

	loggerOr(Fatal).Printf(s, args...)
	return fmt.Errorf(s, args...)
}

func (elog NZLogger) Fatalln(fname string, args ...interface{}) error {
	prefixStr := prefixString() + "[FATAL] " + fname + " "
	loggerOr(Fatal).SetFlags(0)
	loggerOr(Fatal).SetPrefix(prefixStr)

	loggerOr(Fatal).Println(args...)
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
func funName(depthList ...int) string {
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
