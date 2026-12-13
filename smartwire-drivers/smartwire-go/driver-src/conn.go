package smartwire

import (
	"bufio"
	"context"
	"crypto/md5"
	"crypto/sha256"
	"database/sql"
	"database/sql/driver"
	b64 "encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"github.com/golang-jwt/jwt/v5"
	"io"
	"math"
	"net"
	"os"
	"os/user"
	"path"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/oid"
)

// remoteSourceRe matches the REMOTESOURCE option of an external table
// statement, with or without quotes around the value. Smart Associates
// fork: used to adapt the value (see adaptRemoteSource).
var remoteSourceRe = regexp.MustCompile(`(?i)\b(remotesource\s+)('?)(golang|odbc|jdbc)\b('?)`)

// externalRe matches the keyword of an external table statement. Only such a
// statement is rewritten, so the same words in a string value stay as they are.
var externalRe = regexp.MustCompile(`(?i)\bexternal\b`)

// firstIntRe matches the first run of digits in a string.
var firstIntRe = regexp.MustCompile(`[0-9]+`)

// adaptRemoteSource rewrites the external-table REMOTESOURCE value to the
// value the connected appliance accepts from the client type of this
// connection (#11).
//
// An ODBC session (the default) gets 'odbc' on every generation, with no
// version probe: NPS 7 and NPS 11 refuse 'golang' and 'jdbc' from it.
//
// A GOLANG session (NZGO_CLIENT_TYPE=golang): NPS 7.x does NOT know 'golang'
// (its option parser rejects it), but it serves the standard external-table
// data channel under 'odbc' (verified live: full unload+reload round-trip on
// NPS 7.2.1.11). NPS 11 knows 'golang' and enforces option==client-type, so
// keep 'golang' there. The probe (cached) picks the target; an unknown
// version leaves the query untouched.
func (cn *conn) adaptRemoteSource(query string) string {
	if !strings.Contains(strings.ToLower(query), "remotesource") || !externalRe.MatchString(query) {
		return query
	}
	target := "odbc"
	if cn.announcedClientType != NPSCLIENT_TYPE_ODBC {
		maj := cn.npsMajorVersion()
		if maj == 0 {
			return query // unknown → don't touch
		}
		if maj >= 11 {
			target = "golang"
		}
	}
	// Only an option keyword in code counts: the same words in a string
	// literal, a quoted identifier or a comment stay as they are. The code
	// scanner is the one of the placeholder scan, so a '--' comment ends at
	// CR or LF as on NPS. A text that does not scan (an unterminated
	// literal) stays as it is; the server refuses it.
	code := map[int]bool{}
	for _, b := range []byte{'r', 'R'} {
		if err := scanSQLOutside(query, b, func(i int) error {
			code[i] = true
			return nil
		}); err != nil {
			return query
		}
	}
	var out strings.Builder
	last := 0
	for _, m := range remoteSourceRe.FindAllStringSubmatchIndex(query, -1) {
		// m: the whole match, then the groups 1 (keyword and space),
		// 2 (open quote), 3 (value) and 4 (close quote).
		if !code[m[0]] || query[m[4]:m[5]] != query[m[8]:m[9]] {
			continue // not code, or one quote only: not the option value
		}
		out.WriteString(query[last:m[6]])
		out.WriteString(target)
		last = m[7]
	}
	out.WriteString(query[last:])
	return out.String()
}

// Common error types
var (
	ErrNotSupported              = errors.New("pq: Unsupported command")
	ErrInFailedTransaction       = errors.New("pq: Could not complete operation in a failed transaction")
	ErrSSLNotSupported           = errors.New("pq: SSL is not enabled on the server")
	ErrSSLKeyHasWorldPermissions = errors.New("pq: Private key file has group or world access. Permissions should be u=rw (0600) or less")
	ErrCouldNotDetectUsername    = errors.New("pq: Could not detect default username. Please provide one explicitly")

	errUnexpectedReady = errors.New("unexpected ReadyForQuery")
	errNoRowsAffected  = errors.New("no RowsAffected available after the empty statement")
	errNoLastInsertID  = errors.New("no LastInsertId available after the empty statement")
)

/* NPS handshake version negotiation packet structure */
type HsVersion struct {
	opcode  int
	version int
}

type DbosTupleDesc struct {
	version           int   /* CTable.m_version */
	nullsAllowed      int   /* CTable.nullsAllowed */
	sizeWord          int   /* CTable.m_sizeWord */
	sizeWordSize      int   /* CTable.m_sizeWordSize */
	numFixedFields    int   /* CTable.m_numFixedFields */
	numVaryingFields  int   /* CTable.m_numVaryingFields */
	fixedFieldsSize   int   /* CTable.m_fixedFieldsSize */
	maxRecordSize     int   /* CTable.m_maxRecordSize */
	numFields         int   /* CTable.m_numFields */
	field_type        []int /* field_t.type */
	field_size        []int /* field_t.size */
	field_trueSize    []int /* field_t.trueSize */
	field_offset      []int /* field_t.offset */
	field_physField   []int /* field_t.physField */
	field_logField    []int /* field_t.logField */
	field_nullAllowed []int /* field_t.nullAllowed */
	field_fixedSize   []int /* field_t.fixedSize */
	field_springField []int /* field_t.springField */
	DateStyle         int
	EuroDates         int
	DBcharset         int
	EnableTime24      int
}

type DATE_STRUCT struct {
	year  int
	month int
	day   int
}

type TIME_STRUCT struct {
	hour   uint16
	minute uint16
	second uint16
}

type timeStamp struct {
	tm_year int
	tm_mon  int
	tm_mday int
	tm_hour int
	tm_min  int
	tm_sec  int
}

type Interval struct {
	time  int64 /* all time units other than months and years */ // NZ - was double
	month int   /* months and years, after time for alignment */
}

type TimeTzADT struct {
	time int64 // all time units other than months and years
	zone int   // numeric time zone, in seconds
}

type TIMESTAMP_STRUCT struct {
	year     int
	month    int
	day      int
	hour     int
	minute   int
	second   int
	fraction int
}

// External table stuff (copied from nde/client/exttable.h)
const (
	EXTAB_SOCK_DATA  = 1 + iota // block of records
	EXTAB_SOCK_ERROR            // error message
	EXTAB_SOCK_DONE             // normal wrap-up
	EXTAB_SOCK_FLUSH            // Flush the current buffer/data
)

const (
	PGRES_EMPTY_QUERY = 0 + iota
	PGRES_COMMAND_OK  /* a query command that doesn't return */
	/* anything was executed properly by the backend */
	PGRES_TUPLES_OK /* a query command that returns tuples */
	/* was executed properly by the backend */
	PGRES_FIELDS_OK  /* field information from a query was successful */
	PGRES_END_TUPLES /* all is ok till here; all after this is error */
	PGRES_NONFATAL_ERROR
	PGRES_FATAL_ERROR
	PGRES_BAD_RESPONSE   /* an unexpected response was recv'd from the backend */
	PGRES_INTERNAL_ERROR /* memory allocation error in driver */
)

const (
	NzTypeRecAddr = 1 + iota // !NOTE-bmz need to add this to all switch stmts
	NzTypeDouble
	NzTypeInt
	NzTypeFloat
	NzTypeMoney
	NzTypeDate
	NzTypeNumeric
	NzTypeTime
	NzTypeTimestamp
	NzTypeInterval
	NzTypeTimeTz
	NzTypeBool
	NzTypeInt1
	NzTypeBinary
	NzTypeChar
	NzTypeVarChar
	NzDEPR_Text   // OBSOLETE 3.0: BLAST Era Large 'text' Object, (Postgres 'text' datatype overload, too)
	NzTypeUnknown // corresponds to PG UNKNOWNOID data type - an untyped string literal
	NzTypeInt2
	NzTypeInt8
	NzTypeVarFixedChar
	NzTypeGeometry
	NzTypeVarBinary
	NzDEPR_Blob // OBSOLETE 3.0: BLAST Era Large 'binary' Object
	NzTypeNChar
	NzTypeNVarChar
	NzDEPR_NText // OBSOLETE 3.0: BLAST Era Large 'nchar text' Object
	_            // skip 28
	_            // skip 29
	NzTypeJson   // 30
	NzTypeJsonb
	NzTypeJsonpath
	NzTypeVector
	NzTypeLastEntry // KEEP THIS ENTRY LAST - used internally to size an array
)

const (
	CONN_NOT_CONNECTED = 0 + iota /* Connection has not been established */
	CONN_CONNECTED                /* Connection is up and has been established */
	CONN_EXECUTING                /* the connection is currently executing a statement */
	CONN_FETCHING                 /* the connection is currently executing a select */
	CONN_CANCELLED                /* the connection is currently cancelling a statement */
)

/* const to datatype string mapping to use in logger */
var dataType = map[int]string{
	NzTypeChar:         "NzTypeChar",
	NzTypeVarChar:      "NzTypeVarChar",
	NzTypeVarFixedChar: "NzTypeVarFixedChar",
	NzTypeGeometry:     "NzTypeGeometry",
	NzTypeVarBinary:    "NzTypeVarBinary",
	NzTypeNChar:        "NzTypeNChar",
	NzTypeNVarChar:     "NzTypeNVarChar",
	NzTypeJson:         "NzTypeJson",
	NzTypeJsonb:        "NzTypeJsonb",
	NzTypeJsonpath:     "NzTypeJsonpath",
	NzTypeVector:       "NzTypeVector",
}

const (
	CP_VERSION_1 = 1 + iota
	CP_VERSION_2
	CP_VERSION_3
	CP_VERSION_4
	CP_VERSION_5
	CP_VERSION_6
)

/* Client type */
const (
	NPS_CLIENT = 0 + iota
	IPS_CLIENT
)

type HSV2Msg struct {
	/* all message have a packet length (int) prepended
	 * the opcode len is included in the size.
	 */
	opcode  int
	payload string
}

/* Authentication types */
const (
	AUTH_REQ_OK = 0 + iota
	AUTH_REQ_KRB4
	AUTH_REQ_KRB5
	AUTH_REQ_PASSWORD
	AUTH_REQ_CRYPT
	AUTH_REQ_MD5
	AUTH_REQ_SHA256
	// #979: the GSS-API exchange (code 7) and its continuation (code 8).
	AUTH_REQ_GSS
	AUTH_REQ_GSS_CONT
)

/*
* This is used by the postmaster and clients in their handshake.
* This indicates type of information being exchanged between NPS and driver.
 */
const (
	HSV2_INVALID_OPCODE = 0 + iota
	HSV2_CLIENT_BEGIN
	HSV2_DB
	HSV2_USER
	HSV2_OPTIONS
	HSV2_TTY
	HSV2_REMOTE_PID
	HSV2_PRIOR_PID
	HSV2_CLIENT_TYPE
	HSV2_PROTOCOL
	HSV2_HOSTCASE
	HSV2_SSL_NEGOTIATE
	HSV2_SSL_CONNECT
	HSV2_APPNAME
	HSV2_CLIENT_OS
	HSV2_CLIENT_HOST_NAME
	HSV2_CLIENT_OS_USER
	HSV2_64BIT_VARLENA_ENABLED
)
const (
	HSV2_CLIENT_DONE = 1000 + iota
	HSV2_SERVER_BEGIN
	HSV2_PWD
	HSV2_SERVER_DONE = 2000
)

const (
	PG_PROTOCOL_3 = 3 + iota
	PG_PROTOCOL_4
	PG_PROTOCOL_5
)

// Client Type
const (
	NPSCLIENT_TYPE_ODBC   = 2
	NPSCLIENT_TYPE_GOLANG = 12
)

// AnnouncedClientType is the client type that a new connection announces.
// Smart Associates fork (#11): the default is ODBC (2). NPS 7 does not know
// type 12: it lists a Go session as "unknown", and DROP SESSION and
// nzsession abort refuse it with "invalid client type" (live, NPS 7.2.1.11).
// Both generations accept ODBC, REMOTESOURCE 'odbc' and the ANALYZE describe
// from an ODBC session. NZGO_CLIENT_TYPE=golang (or 12) restores type 12.
// The driver reads the variable once, at package load. An open connection
// keeps the type that it announced.
var AnnouncedClientType = clientTypeFromEnv(os.Getenv("NZGO_CLIENT_TYPE"))

func clientTypeFromEnv(value string) int {
	switch strings.ToLower(strings.TrimSpace(value)) {
	case "", "odbc", "2":
		return NPSCLIENT_TYPE_ODBC
	case "golang", "go", "12":
		return NPSCLIENT_TYPE_GOLANG
	}
	fmt.Fprintf(os.Stderr, "smartwire-go: NZGO_CLIENT_TYPE=%q is not odbc or golang; "+
		"the driver announces ODBC (2)\n", value)
	return NPSCLIENT_TYPE_ODBC
}

// Driver is the Postgres database driver.
type Driver struct{}

// Open opens a new connection to the database. name is a connection string.
// Most users should only use it through database/sql package from the standard
// library.
func (d *Driver) Open(name string) (c driver.Conn, err error) {
	c, err = Open(name)
	return c, err
}

func init() {
	// The registered name is ours. Registering as "nzgo" put upstream's
	// package name into every consumer's sql.Open call, which Apache-style
	// and MIT/BSD licences alike leave unlicensed (neither grants any right
	// to the upstream name). BREAKING: sql.Open("smartwire", ...) becomes
	// sql.Open("smartwire", ...).
	sql.Register("smartwire", &Driver{})
}

type parameterStatus struct {
	// server version in the same format as server_version_num, or 0 if
	// unavailable
	serverVersion int

	// the current location based on the TimeZone value of the session, if
	// available
	currentLocation *time.Location
}

type transactionStatus byte

const (
	txnStatusIdle                transactionStatus = 'I'
	txnStatusIdleInTransaction   transactionStatus = 'T'
	txnStatusInFailedTransaction transactionStatus = 'E'
)

func (s transactionStatus) String() string {
	switch s {
	case txnStatusIdle:
		return "idle"
	case txnStatusIdleInTransaction:
		return "idle in transaction"
	case txnStatusInFailedTransaction:
		return "in a failed transaction"
	default:
		msg := fmt.Sprintf("unknown transactionStatus %d", s)
		return msg
	}
}

// Dialer is the dialer interface. It can be used to obtain more control over
// how pq creates network connections.
type Dialer interface {
	Dial(network, address string) (net.Conn, error)
	DialTimeout(network, address string, timeout time.Duration) (net.Conn, error)
}

type DialerContext interface {
	DialContext(ctx context.Context, network, address string) (net.Conn, error)
}

type defaultDialer struct {
	d net.Dialer
}

func (d defaultDialer) Dial(network, address string) (net.Conn, error) {
	return d.d.Dial(network, address)
}
func (d defaultDialer) DialTimeout(network, address string, timeout time.Duration) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	return d.DialContext(ctx, network, address)
}
func (d defaultDialer) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	return d.d.DialContext(ctx, network, address)
}

// ---- external-table path containment (GH #5) -------------------------------

// extRefuse records a containment refusal without disturbing the wire.
//
// It cannot be returned where it happens: the external-table channel is
// mid-conversation, and abandoning it leaves the connection one message out of
// phase for every later statement (the same desync trap as surfacing a server 'E'
// without draining to 'Z'). So the refusal is recorded, the protocol carried to
// its normal end with the data discarded, and the statement failed once the server
// is ready again.
func (cn *conn) extRefuse(message string) {
	if cn.extRefused == "" {
		cn.extRefused = message // keep the FIRST reason
	}
}

// checkedExtTabPath resolves a server-supplied exttab path and confirms it stays
// inside opts["localdatadir"]. Returns "" when refused.
//
// Compares CANONICAL paths. A string-prefix test is worthless: it passes "..", an
// absolute path, a symlink pointing out, and a sibling directory that merely
// shares the prefix ("/allowedevil" vs "/allowed"). The path often does not exist
// yet (an unload creates it), so the PARENT is resolved and the file name
// re-attached.
func (cn *conn) checkedExtTabPath(candidate string) string {
	cfg := cn.opts["localdatadir"]
	if cfg == "" {
		return candidate // unset: behaviour unchanged
	}
	root, err := resolvePlain(cfg)
	if err != nil {
		cn.extRefuse(fmt.Sprintf(
			"external-table containment: localdatadir %q cannot be resolved: %v", cfg, err))
		return ""
	}
	// WINDOWS CONTAINMENT (review of #1126): the server path is checked
	// only in its normal form. The \\?\ prefix goes BEFORE the resolve,
	// so a ".." inside a verbatim path is resolved like any other ".."
	// and cannot step out of localdatadir past the check.
	candidate = plainPath(candidate)

	// #466: a relative name resolves against localdatadir, not the process
	// working directory. All drivers use the same rule.
	if !filepath.IsAbs(candidate) {
		candidate = filepath.Join(root, candidate)
	}
	base := filepath.Base(candidate)
	if base == "" || base == "." || base == ".." || base == string(filepath.Separator) {
		cn.extRefuse(fmt.Sprintf("external-table path refused: the server asked for %q, "+
			"whose final component is not a file name", candidate))
		return ""
	}
	parent, err := resolvePlain(filepath.Dir(candidate))
	if err != nil {
		cn.extRefuse(fmt.Sprintf("external-table path refused: the server asked for %q, "+
			"whose directory cannot be resolved: %v", candidate, err))
		return ""
	}
	resolved := filepath.Join(parent, base)

	if resolved != root && !strings.HasPrefix(resolved, root+string(filepath.Separator)) {
		cn.extRefuse(fmt.Sprintf("external-table path refused: the server asked for %q, "+
			"which resolves to %q, outside the configured localdatadir %q. This is the "+
			"GH #5 containment check; it fires when an appliance (or something "+
			"impersonating one) names a path outside the allowlist.", candidate, resolved, root))
		return ""
	}
	return resolved
}

type conn struct {
	c         net.Conn
	buf       *bufio.Reader
	namei     int
	scratch   [2048]byte
	txnStatus transactionStatus
	txnFinish func()

	// Save connection arguments to use during CancelRequest.
	dialer Dialer
	opts   values

	// GH #5: a containment refusal recorded mid-statement, surfaced at 'Z'.
	extRefused string

	// The bulk load (load.go, CATALOG-AND-LOAD.md section 7) sets loadFile
	// and loadDir before its INSERT and clears them after it. During that
	// statement the server may read only loadFile and may write its log
	// files only into loadDir; an unload is refused. Both are canonical
	// paths. loadServed is true when the driver sent the whole file.
	loadFile   string
	loadDir    string
	loadServed bool
	// The load reads the release and the identifier_case of the server
	// once for each connection and keeps them here (nil and "": not read).
	loadVersion []int
	identCase   string

	// txBlock is true while fn of Transaction runs on this connection:
	// then refuseTxControl refuses COMMIT, END, ROLLBACK and ABORT in the
	// SQL text of a caller statement (port rule 10), before anything is
	// sent. The driver's own COMMIT and ROLLBACK are not checked.
	txBlock bool

	// #292: the local reason of a failed load, the guard of the wait for the
	// server's answer, and an 'x' abort seen in the open response.
	extLoadErr string
	// #312: the typmod header of this session (16 on NPS 11.2, 12 on 7.2);
	// 0 when it is not known.
	typmodHeader int
	loadGuard    *loadGuard
	respAborted  bool

	// Cancellation key data for use with CancelRequest messages.
	processID int
	secretKey int

	parameterStatus parameterStatus

	saveMessageType   byte
	saveMessageBuffer []byte

	// If true, this connection is bad and all public-facing functions should
	// return ErrBadConn.
	bad bool

	// If set, this connection should never use the binary format when
	// receiving query results from prepared statements.  Only provided for
	// debugging.
	disablePreparedBinaryResult bool

	// Whether to always send []byte parameters over as binary.  Enables single
	// round-trip mode for non-prepared Query calls.
	binaryParameters bool

	// If true this connection is in the middle of a COPY
	inCopy bool

	//netezza specific
	hsVersion int
	// npsMajor caches the appliance's major NPS release (7, 11, ...), probed
	// lazily on first parameterized query. 0 = not yet probed, -1 = probe
	// failed (treat as modern). Smart Associates fork: the PG-style
	// server_version ParameterStatus does not parse on NPS (non X.Y.Z form),
	// so parameterStatus.serverVersion stays 0 and can't gate the ANALYZE
	// describe. We probe _v_system_info instead.
	npsMajor int
	// announcedClientType is the HSV2 client type that this connection
	// sent: NPSCLIENT_TYPE_ODBC (the default) or NPSCLIENT_TYPE_GOLANG.
	announcedClientType int
	// #946: the decode of CHAR, VARCHAR and VARFIXEDCHAR table columns.
	// The zero value is LATIN9.
	charVarcharEnc          charEncoding
	jsonEnc                 jsonEncoding // #1063, jsonenc.go
	protocol1               int
	protocol2               int
	commandNumber           int
	status                  int
	guardium_clientHostName string
	guardium_clientOSUser   string
	guardium_applName       string
	guardium_clientOS       string

	// GH #152: the response reader state (see response.go).
	// respOpen: a query was sent and its 'Z' is not read yet.
	// respGen: the number of the current statement; rows of an earlier
	// statement are stale. respErr: the first 'E' of the open response.
	// respAbort: the open response had the tag "*ABORT STATE*".
	respOpen  bool
	respGen   uint64
	respErr   error
	respAbort bool
	// respCommit: the statement is COMMIT or END as text, or Tx.Commit, and
	// its first command tag is not read yet (#250).
	respCommit bool
	// commitIgnored is the text of a "COMMIT ignored" notice of the
	// statement whose command tag is not read yet (#282).
	commitIgnored string
	// notices of the last statement (at most maxNotices), and the optional
	// callback for each notice (Connector.SetNoticeHandler).
	// #182: the cancel key came in the 'K' message. stmtRunning mirrors
	// respOpen for the watchCancel goroutine (it must not read respOpen),
	// so that a cancel request goes out only while a statement runs.
	haveCancelKey bool
	stmtRunning   atomic.Bool
	// rollingBack is true while the driver sends its own ROLLBACK (the end of
	// a transaction whose context ended). The cancel watcher must not cancel
	// that ROLLBACK: a cancelled cleanup fails and marks the connection bad.
	rollingBack atomic.Bool
	// PR #1034 review M1 (late_cancel.go): cancelMu guards sockWaiting and
	// cancelWake. sockWaiting is true while the statement reader waits in
	// a socket read. cancelWake is set while an ended context waits for
	// the reader to need the server before it sends the cancel.
	cancelMu    sync.Mutex
	sockWaiting bool
	cancelWake  chan struct{}
	// Review 2 of PR #1034: cancelSent is true after a watcher sent the
	// cancel of the running statement. lateBytes and lateRead count what
	// the reader read while a cancel waits (lateLast: the end of its last
	// read). sockDeadline is the deadline
	// in force, which a probe read puts back. extLoading is true while an
	// external-table load sends a file. cancelMu guards them all.
	cancelSent   bool
	lateBytes    int64
	lateRead     time.Duration
	lateLast     time.Time
	sockDeadline time.Time
	extLoading   bool
	// Review 3 of PR #1034 (late_cancel.go). cancelGen counts the
	// statements, so that a watcher never sends a second cancel to a later
	// statement. cancelsSent counts the cancel requests of the running
	// statement, and cancelInFlight the requests that are not sent to the
	// end yet (cancelIdle signals when it falls to 0). drainPending: the
	// drain deadline starts at the next socket read of the reader (a
	// caller that does not read keeps its connection); drainFrom is the
	// start of the drain deadline. cancelMu guards them all.
	cancelGen      uint64
	cancelsSent    int
	cancelInFlight int
	cancelIdle     *sync.Cond
	drainPending   bool
	drainFrom      time.Time
	// lateAnswers is the number of unsolicited answers (an 'E' and a 'Z')
	// that late cancels of the last statement can still send in the open
	// transaction. Only the statement reader uses it and the peek fields.
	lateAnswers int
	peeked      bool
	peekByte    byte
	// #741: sockDead is true after a read on the socket failed with EOF, a
	// reset or a closed socket. No answer to 'Z' can arrive then, so Close
	// must not cancel and drain: the drain only held the pool slot for
	// cancelDrainTimeout.
	sockDead        atomic.Bool
	tlsCancelWarned atomic.Bool

	// openRows: the rows that own the open response (GH #152 review).
	openRows      *rows
	notices       []string
	lastTag       string // the command tag of the last statement that completed (CommandTagReader)
	noticeBytes   int
	noticeHandler func(string)
	// unloadFile is the client-side file of a running unload ('u' to 'U').
	unloadFile *os.File
	// unloadCreated lists the unload files that the open statement created
	// by an exclusive create (#862); a failed statement removes them.
	unloadCreated []unloadCreated
	// queryTimeout is the session setting query_timeout (#979): the driver
	// cancels a statement that runs longer. Zero means no limit.
	queryTimeout time.Duration
}

// Handle driver-side settings in parsed connection string.
func (cn *conn) handleDriverSettings(o values) (err error) {
	boolSetting := func(key string, val *bool) error {
		if value, ok := o[key]; ok {
			if value == "yes" {
				*val = true
			} else if value == "no" {
				*val = false
			} else {
				return elog.Fatalf(chopPath(funName()), "unrecognized value %q for %s", value, key)
			}
		}
		return nil
	}

	err = boolSetting("disable_prepared_binary_result", &cn.disablePreparedBinaryResult)
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return err
	}
	return boolSetting("binary_parameters", &cn.binaryParameters)
}

func (cn *conn) handlePgpass(o values) {
	// if a password was supplied, do not process .pgpass
	if _, ok := o["password"]; ok {
		return
	}
	filename := os.Getenv("PGPASSFILE")
	if filename == "" {
		// XXX this code doesn't work on Windows where the default filename is
		// XXX %APPDATA%\postgresql\pgpass.conf
		// Prefer $HOME over user.Current due to glibc bug: golang.org/issue/13470
		userHome := os.Getenv("HOME")
		if userHome == "" {
			user, err := user.Current()
			if err != nil {
				return
			}
			userHome = user.HomeDir
		}
		filename = filepath.Join(userHome, ".pgpass")
	}
	fileinfo, err := os.Stat(filename)
	if err != nil {
		return
	}
	mode := fileinfo.Mode()
	if mode&(0x77) != 0 {
		// XXX should warn about incorrect .pgpass permissions as psql does
		return
	}
	file, err := os.Open(filename)
	if err != nil {
		return
	}
	defer file.Close()
	scanner := bufio.NewScanner(io.Reader(file))
	hostname := o["host"]
	ntw, _ := network(o)
	port := o["port"]
	db := o["dbname"]
	username := o["user"]
	// From: https://github.com/tg/pgpass/blob/master/reader.go
	getFields := func(s string) []string {
		fs := make([]string, 0, 5)
		f := make([]rune, 0, len(s))

		var esc bool
		for _, c := range s {
			switch {
			case esc:
				f = append(f, c)
				esc = false
			case c == '\\':
				esc = true
			case c == ':':
				fs = append(fs, string(f))
				f = f[:0]
			default:
				f = append(f, c)
			}
		}
		return append(fs, string(f))
	}
	for scanner.Scan() {
		line := scanner.Text()
		if len(line) == 0 || line[0] == '#' {
			continue
		}
		split := getFields(line)
		if len(split) != 5 {
			continue
		}
		if (split[0] == "*" || split[0] == hostname || (split[0] == "localhost" && (hostname == "" || ntw == "unix"))) && (split[1] == "*" || split[1] == port) && (split[2] == "*" || split[2] == db) && (split[3] == "*" || split[3] == username) {
			o["password"] = split[4]
			return
		}
	}
}

func (cn *conn) writeBuf(b byte) *writeBuf {
	cn.scratch[0] = b
	return &writeBuf{
		buf: cn.scratch[:4],
		pos: 0,
	}
}

// Open opens a new connection to the database. dsn is a connection string.
// Most users should only use it through database/sql package from the standard
// library.
func Open(dsn string) (_ driver.Conn, err error) {
	return DialOpen(defaultDialer{}, dsn)
}

// DialOpen opens a new connection to the database using a dialer.
func DialOpen(d Dialer, dsn string) (_ driver.Conn, err error) {
	c, err := NewConnector(dsn)
	if err != nil {
		return nil, err
	}
	c.dialer = d
	return c.open(context.Background())
}

func (c *Connector) open(ctx context.Context) (cn *conn, err error) {
	// GH #86: each connection works on a private copy. ssl() deletes
	// sslrootcert and handlePgpass writes password into cn.opts; on the
	// shared Connector map that weakened the TLS policy of every later
	// connection from this Connector.
	o := make(values, len(c.opts))
	for k, v := range c.opts {
		o[k] = v
	}

	cn = &conn{
		opts:          o,
		dialer:        c.dialer,
		noticeHandler: c.noticeHandler,
		// The type is fixed for the life of the connection (#11).
		announcedClientType: AnnouncedClientType,
	}

	err = cn.handleDriverSettings(o)
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return nil, err
	}
	cn.handlePgpass(o)

	// #134: a bad require_forward_secrecy value, or the option with a
	// security level that never attempts TLS, fails before any network I/O.
	if err = checkForwardSecrecyConfig(o); err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return nil, err
	}
	// #226: NewConnector checks this too; a Connector made in another way
	// must not reach the dial with an unknown key, an invalid sslmode or
	// securityLevel, or a root certificate that does not exist.
	for _, check := range []func(values) error{checkConnKeys, checkSecurityConfig, checkConnValues, checkRootCert, checkKerberosConfig} {
		if err = check(o); err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return nil, err
		}
	}
	// #946: an unknown char_varchar_encoding fails here, before the dial.
	// A silent fall back to LATIN9 would give wrong characters.
	if cn.charVarcharEnc, err = charEncodingFromOpts(o); err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return nil, err
	}
	// #1063: the decode of JSON, JSONB and JSONPATH values (jsonenc.go).
	if cn.jsonEnc, err = jsonEncodingFromOpts(o); err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return nil, err
	}

	// #979: resolve the session settings before the dial. A bad name,
	// value or file fails here, with no network I/O.
	settings, err := resolveSession(o)
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return nil, err
	}

	cn.c, err = dial(ctx, c.dialer, o)
	if err != nil {
		if cn.c != nil {
			cn.c.Close()
		}
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return nil, err
	}

	cn.buf = bufio.NewReader(cn.c)
	err = cn.startup(o)
	if err != nil {
		// Review of PR #272 (N7): close the socket. Before, a failed
		// handshake or login left it open until the garbage collector
		// closed it. No statement runs during the startup, so the #188
		// rule (cancel and drain before a close) does not apply.
		cn.c.Close()
		return nil, err
	}

	// reset the deadline, in case one was set (see dial)
	if timeout, ok := o["connect_timeout"]; ok && timeout != "0" {
		err = cn.c.SetDeadline(time.Time{})
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return cn, err
		}
	}

	if err = cn.startSession(settings); err != nil {
		return nil, err
	}
	if c.onConnect != nil {
		if err = cn.runOnConnect(ctx, c.onConnect); err != nil {
			return nil, err
		}
	}

	return cn, nil
}

// runOnConnect calls the function of Connector.SetOnConnect. A failure, a
// panic or a transaction that the function leaves open closes the
// connection: it must not reach the pool in a state that the caller did
// not ask for.
func (cn *conn) runOnConnect(ctx context.Context, fn func(ctx context.Context, c driver.Conn) error) (err error) {
	done := false
	defer func() {
		if !done || err != nil {
			// A panic (done is false) goes on after the close.
			if cerr := cn.Close(); cerr != nil {
				elog.Fatalf(chopPath(funName()), "close after a failed OnConnect function: %v", cerr)
			}
		}
	}()
	err = fn(ctx, cn)
	done = true
	if err != nil {
		return err
	}
	if cn.isInTransaction() {
		return errors.New("smartwire: the OnConnect function left a transaction open: the connection is closed")
	}
	return nil
}

func dial(ctx context.Context, d Dialer, o values) (net.Conn, error) {
	c, err := dial0(ctx, d, o)
	if err != nil {
		return nil, err
	}
	// #257: keepalive on by default, set on the socket before the handshake.
	if err := applyKeepalive(c, o); err != nil {
		c.Close()
		return nil, elog.Fatalf(chopPath(funName()), "TCP keepalive: %v", err)
	}
	return c, nil
}

func dial0(ctx context.Context, d Dialer, o values) (net.Conn, error) {
	network, address := network(o)

	elog.Debugln("Network ", network)
	elog.Debugln("Address ", address)

	// Zero or not specified means wait indefinitely.
	if timeout, ok := o["connect_timeout"]; ok && timeout != "0" {
		seconds, err := strconv.ParseInt(timeout, 10, 0)
		if err != nil {
			return nil, elog.Fatalf(chopPath(funName()), "invalid value for parameter connect_timeout: %s", err)
		}
		duration := time.Duration(seconds) * time.Second

		// connect_timeout should apply to the entire connection establishment
		// procedure, so we both use a timeout for the TCP connection
		// establishment and set a deadline for doing the initial handshake.
		// The deadline is then reset after startup() is done.
		deadline := time.Now().Add(duration)
		var conn net.Conn
		if dctx, ok := d.(DialerContext); ok {
			ctx, cancel := context.WithTimeout(ctx, duration)
			defer cancel()
			conn, err = dctx.DialContext(ctx, network, address)
		} else {
			conn, err = d.DialTimeout(network, address, duration)
		}
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return nil, err
		}
		err = conn.SetDeadline(deadline)
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return nil, err
		}
		return conn, nil
	}
	if dctx, ok := d.(DialerContext); ok {
		return dctx.DialContext(ctx, network, address)
	}
	return d.Dial(network, address)
}

func network(o values) (string, string) {
	host := o["host"]
	if strings.HasPrefix(host, "/") {
		sockPath := path.Join(host, ".s.PGSQL."+o["port"])
		return "unix", sockPath
	}

	return "tcp", net.JoinHostPort(host, o["port"])
}

type values map[string]string

// scanner implements a tokenizer for libpq-style option strings.
type scanner struct {
	s []rune
	i int
}

// newScanner returns a new scanner initialized with the option string s.
func newScanner(s string) *scanner {
	return &scanner{[]rune(s), 0}
}

// Next returns the next rune.
// It returns 0, false if the end of the text has been reached.
func (s *scanner) Next() (rune, bool) {
	if s.i >= len(s.s) {
		return 0, false
	}
	r := s.s[s.i]
	s.i++
	return r, true
}

// SkipSpaces returns the next non-whitespace rune.
// It returns 0, false if the end of the text has been reached.
func (s *scanner) SkipSpaces() (rune, bool) {
	r, ok := s.Next()
	for unicode.IsSpace(r) && ok {
		r, ok = s.Next()
	}
	return r, ok
}

// nextWordHasEquals reports whether the unquoted word that starts at i holds
// an "=" before the next space (#527).
func nextWordHasEquals(rs []rune, i int) bool {
	for ; i < len(rs) && !unicode.IsSpace(rs[i]); i++ {
		switch rs[i] {
		case '\\':
			i++
		case '=':
			return true
		}
	}
	return false
}

// errMissingEquals is the error for a word with no "=" (#527). A word that
// looks like a URL is not shown: "netezza://u:secret@h/db" is a URL with a
// scheme that the driver does not know, and it can hold the password. Other
// words are shown only when they look like a key name.
func errMissingEquals(word string) error {
	if strings.Contains(word, "://") {
		return fmterrorf("connection string: a URL must start with postgres:// or postgresql://; " +
			"the text is not shown because it can contain a password")
	}
	if !safeToShow(word) {
		return fmterrorf(`connection string: missing "=" after a word that is not a key name; ` +
			"the word is not shown because it can contain a password")
	}
	return fmterrorf(`missing "=" after %q in connection info string`, word)
}

// safeToShow reports whether a DSN word or value can go into an error text:
// only short words made of letters, digits, "_", "-", "." and "/" (#527).
// Any other text can be a part of a password.
func safeToShow(v string) bool {
	if len(v) == 0 || len(v) > 64 {
		return false
	}
	for _, r := range v {
		if !(unicode.IsLetter(r) || unicode.IsDigit(r) || r == '_' || r == '-' || r == '.' || r == '/') {
			return false
		}
	}
	return true
}

// parseOpts parses the options from name and adds them to the values.
//
// The parsing code is based on conninfo_parse from libpq's fe-connect.c
func parseOpts(name string, o values) error {
	s := newScanner(name)
	// Review of PR #272 (N4): an unquoted password ends at the first space.
	// The next word is then a part of the password, so an error about it
	// must not show it. afterBarePassword is true while that word is read.
	afterBarePassword := false
	// #284: the word after the password value is either a misspelled key or a
	// part of an unquoted password. The text names both causes and never shows
	// the word. It gives no "did you mean" hint: a hint computed from the word
	// would tell how close a password fragment is to a key name (security
	// review of PR #301).
	errBarePassword := func() error {
		return fmterrorf("connection string: the word after the password value is not a known key: " +
			"a key name is misspelled, or the password contains a space and must be quoted " +
			"(password='...', with \\' for a quote); the word is not shown because it can be a part of the password")
	}

	for {
		var (
			keyRunes, valRunes []rune
			r                  rune
			ok                 bool
		)

		if r, ok = s.SkipSpaces(); !ok {
			break
		}

		// Scan the key
		for !unicode.IsSpace(r) && r != '=' {
			keyRunes = append(keyRunes, r)
			if r, ok = s.Next(); !ok {
				break
			}
		}

		// Skip any whitespace if we're not at the = yet
		if r != '=' {
			r, ok = s.SkipSpaces()
		}

		// The current character should be =
		if r != '=' || !ok {
			if afterBarePassword {
				return errBarePassword()
			}
			return errMissingEquals(string(keyRunes))
		}

		// N4: check the word after a bare password here, before any branch
		// stores it. The end-of-text branch below stored it as a key, and
		// the unknown-key error showed it (security review of PR #272).
		key := string(keyRunes)
		if afterBarePassword && !isConnKey(key) {
			return errBarePassword()
		}

		// Skip any whitespace after the =
		afterEq := s.i
		if r, ok = s.SkipSpaces(); !ok {
			// If we reach the end here, the last value is just an empty string as per libpq.
			o[key] = ""
			break
		}
		// #527: "sslmode= password=x" (an empty variable in a template) made
		// libpq-style parsing take "password=x" as the sslmode value. The
		// password was then not sent, and the sslmode error showed it. When
		// spaces follow the "=" and the next word is itself "key=value", the
		// value is empty and the next word is the next key. "host = h" still
		// works, because "h" has no "=".
		if s.i-1 > afterEq && r != '\'' && nextWordHasEquals(s.s, s.i-1) {
			o[key] = ""
			s.i--
			afterBarePassword = false
			continue
		}

		afterBarePassword = key == "password" && r != '\''
		if r != '\'' {
			for !unicode.IsSpace(r) {
				if r == '\\' {
					if r, ok = s.Next(); !ok {
						// #525: parseOpts runs before elog.Initialize, so its
						// errors are plain errors and are not logged.
						return fmterrorf(`missing character after backslash`)
					}
				}
				valRunes = append(valRunes, r)

				if r, ok = s.Next(); !ok {
					break
				}
			}
		} else {
		quote:
			for {
				if r, ok = s.Next(); !ok {
					return fmterrorf(`unterminated quoted string literal in connection string`)
				}
				switch r {
				case '\'':
					break quote
				case '\\':
					r, _ = s.Next()
					fallthrough
				default:
					valRunes = append(valRunes, r)
				}
			}
		}

		o[key] = string(valRunes)
	}

	// #226: doc.go (as in IBM nzgo) documents the key additionalLogPath,
	// but the code read only additionalLogFile, so the documented key did
	// nothing. additionalLogFile wins when both are set.
	if _, ok := o["additionalLogFile"]; !ok {
		if v, ok := o["additionalLogPath"]; ok {
			o["additionalLogFile"] = v
		}
	}
	// #742: a DSN configures the process-wide logger once; see logger.go.
	err := elog.configureFromDSN(o["logLevel"], o["logPath"], o["additionalLogFile"])
	if err != nil {
		return err
	}

	return nil
}

func (cn *conn) isInTransaction() bool {
	return cn.txnStatus == txnStatusIdleInTransaction ||
		cn.txnStatus == txnStatusInFailedTransaction
}

func (cn *conn) checkIsInTransaction(intxn bool) error {
	if cn.isInTransaction() != intxn {
		cn.bad = true
		return elog.Fatalf(chopPath(funName()), "unexpected transaction status %v", cn.txnStatus)
	}
	return nil
}

func (cn *conn) Begin() (_ driver.Tx, err error) {
	return cn.begin(false)
}

func (cn *conn) begin(readOnly bool) (_ driver.Tx, err error) {
	if cn.bad {
		return nil, driver.ErrBadConn
	}
	defer cn.errRecover(&err)

	// GH #152 review: a Begin while the connection is already in a
	// transaction (BEGIN as SQL text) is an error, not a Tx on a connection
	// that checkIsInTransaction marked bad.
	if err := cn.checkIsInTransaction(false); err != nil {
		return nil, err
	}
	_, commandTag, err := cn.simpleExec("BEGIN")
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return nil, err
	}
	cn.txnStatus = txnStatusIdleInTransaction

	if commandTag != "BEGIN" {
		cn.bad = true
		return nil, elog.Fatalf(chopPath(funName()), "unexpected command tag %s", commandTag)
	}
	if cn.txnStatus != txnStatusIdleInTransaction {
		cn.bad = true
		return nil, elog.Fatalf(chopPath(funName()), "unexpected transaction status %v", cn.txnStatus)
	}
	if readOnly {
		// GH #429: NPS has no BEGIN READ ONLY, so the driver makes the open
		// transaction read-only. If the server refuses, the driver ends the
		// transaction and returns the error: a writable transaction must
		// never stand in for a read-only one.
		if _, _, err := cn.simpleExec("SET TRANSACTION READ ONLY"); err != nil {
			if cn.bad {
				return nil, err
			}
			if rbErr := cn.rollback(); rbErr != nil {
				return nil, fmt.Errorf("pq: cannot start a read-only transaction: %w (rollback: %v)", err, rbErr)
			}
			return nil, fmt.Errorf("pq: cannot start a read-only transaction: %w", err)
		}
	}
	return cn, nil
}

// dbosTime428 builds the time.Time of a DBOS DATE or TIMESTAMP value (GH #428)
// in the same location as ParseTimestamp(nil, ...) on the text row path, so
// both paths give equal values. year is astronomical: 0 is 1 BC.
func dbosTime428(year, month, day, hour, minute, second, nanos int) time.Time {
	return time.Date(year, time.Month(month), day, hour, minute, second, nanos, globalLocationCache.getLocation(0))
}

// closeTxn runs the watchCancel finish of the transaction once. GH #152
// review: Commit of a failed transaction ran it twice (Commit and the
// Rollback inside it), and the second call blocked forever.
func (cn *conn) closeTxn() {
	finish := cn.txnFinish
	cn.txnFinish = nil
	if finish != nil {
		finish()
	}
}

func (cn *conn) Commit() (err error) {
	defer cn.closeTxn()
	if cn.bad {
		return driver.ErrBadConn
	}
	defer cn.errRecover(&err)

	if err := cn.checkIsInTransaction(true); err != nil {
		return err
	}
	// We don't want the client to think that everything is okay if it tries
	// to commit a failed transaction.  However, no matter what we return,
	// database/sql will release this connection back into the free connection
	// pool so we have to abort the current transaction here.  Note that you
	// would get the same behaviour if you issued a COMMIT in a failed
	// transaction, so it's also the least surprising thing to do here.
	if cn.txnStatus == txnStatusInFailedTransaction {
		if err := cn.rollback(); err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return err
		}
		// GH #152: SQLSTATE 40000; errors.Is(err, ErrInFailedTransaction)
		// stays true.
		return errTxRolledBack()
	}

	_, commandTag, err := cn.simpleExec("COMMIT")
	if err != nil {
		// F2 addendum 2: a cancel that lands during COMMIT can leave the
		// transaction open after the answer reached 'Z'. Roll it back, with
		// a deadline, and close the connection only if that fails.
		if cn.isInTransaction() && !cn.bad {
			if rerr := cn.rollbackWithin(cancelDialTimeout); rerr != nil {
				elog.Fatalf(chopPath(funName()), "ROLLBACK after the failed COMMIT: %v", rerr)
				cn.bad = true
			}
		} else if cn.isInTransaction() {
			cn.bad = true
		}
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return err
	}
	cn.txnStatus = txnStatusIdle
	// A ROLLBACK tag gives errCommitRolledBack (40000) at 'Z' (#250), so it
	// does not reach this check.
	if commandTag != "COMMIT" {
		cn.bad = true
		return elog.Fatalf(chopPath(funName()), "unexpected command tag %s", commandTag)
	}
	err = cn.checkIsInTransaction(false)
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return err
	}
	return nil
}

func (cn *conn) Rollback() (err error) {
	defer cn.closeTxn()
	// The cancel watcher never cancels this ROLLBACK (rollingBack), so a
	// deadline is the only bound: a server that never answers must not hang
	// the caller for ever. On expiry rollback marks the connection bad.
	return cn.rollbackWithin(cancelDrainTimeout)
}

// rollback sends ROLLBACK. Commit of a failed transaction uses it too, so
// that the watchCancel finish runs only in the deferred closeTxn of the API
// call.
func (cn *conn) rollback() (err error) {
	if cn.bad {
		return driver.ErrBadConn
	}
	defer cn.errRecover(&err)

	if err := cn.checkIsInTransaction(true); err != nil {
		return err
	}
	cn.rollingBack.Store(true)
	defer cn.rollingBack.Store(false)
	_, commandTag, err := cn.simpleExec("ROLLBACK")
	if err != nil {
		if cn.isInTransaction() {
			cn.bad = true
		}
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return err
	}
	cn.txnStatus = txnStatusIdle
	if commandTag != "ROLLBACK" {
		return elog.Fatalf(chopPath(funName()), "unexpected command tag %s", commandTag)
	}
	err = cn.checkIsInTransaction(false)
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return err
	}
	return nil
}

// rollbackWithin sends ROLLBACK with a deadline of d on the socket.
func (cn *conn) rollbackWithin(d time.Duration) error {
	cn.setSockDeadline(time.Now().Add(d))
	err := cn.rollback()
	cn.setSockDeadline(time.Time{})
	return err
}

func (cn *conn) gname() string {
	cn.namei++
	return strconv.FormatInt(int64(cn.namei), 10)
}

// simpleExec runs query and reads its whole response. Rows of a statement
// that returns rows are read and discarded (GH #152: they killed the
// connection). The result is the one of the last command tag; a statement
// with no tag (empty or comment-only SQL) gives emptyRows.
func (cn *conn) simpleExec(query string) (res driver.Result, commandTag string, err error) {
	// GH #152: the response reader raises a protocolError on a short read.
	defer cn.errRecover(&err)
	send, after, err := cn.startStatement(query)
	if err != nil {
		return emptyRows, commandTag, err
	}
	if err = cn.sendQuery(send); err != nil {
		return emptyRows, commandTag, err
	}
	res = emptyRows
	var total rowTotal
	sets := 0
	for {
		typ, _, tag, err := cn.nextRespMsg()
		if err != nil {
			err = cn.batchFailure(err, sets, total.sum)
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return emptyRows, commandTag, err
		}
		switch typ {
		case 'C':
			r, t, perr := cn.parseComplete(tag)
			if perr != nil {
				return emptyRows, t, perr
			}
			sets++
			res, commandTag = total.add(r, t), t
		case 'Z':
			if after != nil {
				return emptyRows, commandTag, after
			}
			return res, commandTag, nil
		}
	}
}

// batchFailure tells the caller of a multi-statement Exec what ran before the
// failure (#716). The server stops at the failed statement, but database/sql
// gets only the error, so a caller could not know that the earlier statements
// ran, nor that they are committed in autocommit mode. The note names the
// failed statement and says if the earlier ones are committed. A failure of
// the first statement is left as it is: nothing ran.
func (cn *conn) batchFailure(err error, sets int, rows int64) error {
	if sets == 0 {
		return err
	}
	state := "committed"
	switch cn.txnStatus {
	case txnStatusInFailedTransaction:
		state = "not committed: the transaction is aborted, roll it back"
	case txnStatusIdleInTransaction:
		state = "not committed: the transaction is open"
	}
	return &BatchError{Err: err, SetsRun: sets, RowsRun: rows,
		Note: fmt.Sprintf("statement %d failed; statements 1 to %d ran (%d rows changed), %s", sets+1, sets, rows, state)}
}

// BatchError is the error of a multi-statement Exec that failed after one or
// more statements ran (#716). SetsRun is the count of statements that ran and
// RowsRun the rows of their INSERT, UPDATE and DELETE statements. Err is the
// server error; errors.Is and errors.As see through it.
type BatchError struct {
	Err     error
	SetsRun int
	RowsRun int64
	Note    string
}

func (e *BatchError) Error() string {
	return strings.TrimRight(e.Err.Error(), "\n") + " [" + e.Note + "]"
}
func (e *BatchError) Unwrap() error { return e.Err }

/* This is for unloading data recvd via named pipe spawned by datawriter */
func (cn *conn) receiveAndWriteDatatoExternal(filename string, file *os.File) error {

	cn.recvN(4)
	allDone := false
	for !allDone {
		//  Get EXTAB_SOCK Status
		status, err := cn.recv_n_bytes(4)
		if err != nil {
			cn.bad = true
			elog.Infof(chopPath(funName()), "Error while retrieving status, closing unload file: %q", err)
			// Close the file
			// GH #152 review: the stream position is unknown, so the
			// connection is closed; nothing is thrown away to "resync".
			file.Close()
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return err
		}
		code := status.int32()
		switch code {

		case EXTAB_SOCK_DATA:
			// get number of bytes in block
			numBytes := cn.recvN(4)
			blockBuffer := cn.recvN(numBytes.int32())
			if _, err := file.Write([]byte(blockBuffer)); err != nil {
				return elog.Fatalf(chopPath(funName()), "Error in writing data to file: %q", err)
			} else {
				elog.Debugln(chopPath(funName()), "Successfully written data into file", file.Name())
			}
			break

		case EXTAB_SOCK_DONE:

			if err := file.Close(); err != nil {
				return elog.Fatalf(chopPath(funName()), "Unable to close the file: %q", err)
			}
			elog.Debugln(chopPath(funName()), "unload - done receiving data")
			allDone = true
			break

		case EXTAB_SOCK_ERROR:

			errNo := cn.recvN(2)
			len := errNo.int16()
			errorMsg := cn.recvN(len)

			errNo = cn.recvN(2)
			len = errNo.int16()
			errorObject := cn.recvN(len)

			elog.Infof(chopPath(funName()), "unload - ErrorMsg: %q, ErrorObj: %q", errorMsg, errorObject)

			// Close the file
			file.Close()
			return elog.Fatalf(chopPath(funName()), "unload - ErrorMsg: %q, ErrorObj: %q", errorMsg, errorObject)

		default:
			// GH #152 review: an unknown block status is a protocol error.
			// The unload did not finish, so it is never a success.
			file.Close()
			cn.bad = true
			return elog.Fatalf(chopPath(funName()), "unload: unknown data block status %d", code)
		}
	}
	return nil
}

// IsValid implements driver.Validator: database/sql discards a bad
// connection when it returns to the pool, not only at its next use (#29).
func (cn *conn) IsValid() bool { return !cn.bad }

// extabErrorFrame is the client's answer to a load that it cannot finish
// (#292): the int32 EXTAB_ERROR status, then the int16 2 and "ER", then the
// int16 2 and "OR". NPS reads exactly 8 bytes after the status, whatever the
// lengths in them say. The old frame (status, message, file name) was longer,
// so the server read byte 13 as a new command ("FATAL 1:  Socket command type
// g unknown") and ended the session. This 12-byte frame gets 'x', the log-file
// exchange 'e', 'E' "Transaction rolled back by client" and 'Z', and the
// session stays usable (live, NPS 11.2 and 7.2). The server never shows the
// two strings, so the local reason stays in the local error only (#51).
var extabErrorFrame = []byte{0, 0, 0, byte(EXTAB_SOCK_ERROR), 0, 2, 'E', 'R', 0, 2, 'O', 'R'}

// failLoad answers the server's load request with the fixed 12-byte ERROR
// frame, records the local reason, and starts the guard of the wait. The
// caller returns at once: nextRespMsg reads the rest of the answer and keeps
// the connection. A failed write makes the connection bad.
func (cn *conn) failLoad(reason string) {
	if cn.extLoadErr == "" {
		cn.extLoadErr = reason // keep the FIRST reason
	}
	if _, err := cn.c.Write(extabErrorFrame); err != nil {
		cn.bad = true
		return
	}
	cn.startLoadGuard()
}

func (cn *conn) xferTable() error {

	cn.recvN(4)
	var clientversion int = 1
	var filename readBuf
	var byteread int
	filename = append(filename, cn.recvExtName()...)
	filename = append(filename, '\x00') /* null terminate it */
	hostversion := cn.recvN(4)

	_, _ = cn.c.Write([]byte{'\x00', '\x00', '\x00', byte(clientversion)})

	format := cn.recvN(4)
	blockSizebuf := cn.recvN(4)
	blockSize := blockSizebuf.int32()
	// #52: the client allocates one block of this size; a size of 0 or less
	// panicked or looped, and a size near 2^31 allocated 2 GB.
	if blockSize <= 0 || blockSize > maxMessageBody {
		cn.bad = true
		malformed("external table block size %d", blockSize)
	}
	byteread = blockSize
	elog.Debugf(chopPath(funName()), "Format=%d Block size=%d Host version=%d ", format.int32(), blockSize, hostversion)

	asked := filename.string() // string() consumes the buffer: read it once
	if cn.loadFile != "" && !sameRealPath(asked, cn.loadFile) {
		// The load helper wrote exactly one file for this statement. Any
		// other file that the server names is refused, also when
		// localdatadir is not set: a server must not read other client
		// files through the helper. The ERROR frame below fails the
		// statement, and the load rolls back.
		cn.extRefuse(fmt.Sprintf("external-table path refused: the load helper sent the file %q, and the server asked for %q", cn.loadFile, asked))
		cn.failLoad(cn.extRefused)
		return nil
	}
	if cn.loadFile != "" {
		// Open the canonical path that the check compared, never the
		// server's spelling of it: the check and the open use one path.
		asked = cn.loadFile
	}
	// Late file request (contract 7.5 rule 19): after a cancel went out, a
	// file request is late. Sending the file would only feed a statement that
	// is ending. The driver answers with the error frame and reads on to 'Z'.
	if cn.cancelWentOut() {
		cn.failLoad("the statement was cancelled before the file was sent")
		return nil
	}
	loadFrom := cn.checkedExtTabPath(asked)
	if loadFrom == "" {
		// The version exchange has happened and the server waits for data
		// blocks. A refusal answers with the ERROR frame, never DONE: DONE
		// reports an empty, successful load (#51). The frame holds no text:
		// the detailed reason stays local, so a hostile server cannot use the
		// refusal to probe the client file system (#51). The refusal reason
		// is already in cn.extRefused, and nextRespMsg adds it to the error
		// at 'Z'. The session stays open (#292).
		cn.failLoad(cn.extRefused)
		return nil
	}
	filehandle, err := cn.openExtTab(loadFrom, false) // #51: no-follow, link count 1, inside root
	if errors.Is(err, errExtTabRefused) {
		cn.extRefuse(err.Error())
		cn.failLoad(err.Error())
		return nil
	}
	if err != nil { // file open failed
		// The server waits for an answer. Without it the statement hung
		// (#29). The 12-byte frame keeps the session (#292): the local
		// reason goes in the error that nextRespMsg returns at 'Z'.
		cn.failLoad(fmt.Sprintf("%v (client path %q)", err, loadFrom))
		return nil
	}
	defer filehandle.Close()
	elog.Debugln(chopPath(funName()), "Successfully opened External file to read: ", filehandle.Name())
	// PR #1034 review 2 M2: the driver only writes while it sends the
	// file, so a cancel that waits for a socket read would wait for the
	// whole file. While the file goes out, a cancel goes out at once.
	cn.setExtLoading(true)
	defer cn.setExtLoading(false)
	for blockSize == byteread {
		data := make([]byte, blockSize)
		var rerr error
		byteread, rerr = io.ReadFull(filehandle, data)
		// A read error in the middle of the file used to end the load
		// like the end of the file: the server stored a part of the file
		// and the statement succeeded. Now the load fails and the server
		// rolls it back (#292). A short last block is the normal end.
		if rerr != nil && rerr != io.EOF && rerr != io.ErrUnexpectedEOF {
			cn.failLoad(fmt.Sprintf("reading %q: %v", loadFrom, rerr))
			return nil
		}
		length := make([]byte, 4)
		binary.BigEndian.PutUint32(length, uint32(byteread))
		data = append(append([]byte{'\x00', '\x00', '\x00', byte(EXTAB_SOCK_DATA)}, length...), data[:byteread]...)
		written, werr := cn.c.Write(data)
		if werr != nil {
			cn.bad = true
			return fmt.Errorf("external table load: the write to the server failed: %w", werr)
		}
		elog.Debugln(chopPath(funName()), "No. of bytes sent to BE: ", written)
	}
	if _, werr := cn.c.Write([]byte{'\x00', '\x00', '\x00', byte(EXTAB_SOCK_DONE)}); werr == nil && cn.loadFile != "" {
		// The load helper checks that the server read its whole file: a
		// count from a statement that never read it proves no load.
		cn.loadServed = true
	}
	elog.Debugln(chopPath(funName()), "sent EXTAB_SOCK_DONE to reader ")
	return nil
}

// sameRealPath reports whether the file that the server named is the file
// want (a canonical path). The name is resolved through every symbolic
// link; a name that does not resolve is not the file.
func sameRealPath(name, want string) bool {
	// The load keeps its paths without the Windows verbatim prefix
	// (plainPath); compare both sides in that one form. resolvePlain
	// strips the prefix before and after the resolve (WINDOWS
	// CONTAINMENT, review of #1126).
	name = plainPath(name)
	if !filepath.IsAbs(name) {
		return false
	}
	real, err := resolvePlain(name)
	if err != nil {
		return false
	}
	want = plainPath(want)
	if runtime.GOOS == "windows" {
		return strings.EqualFold(filepath.Clean(real), filepath.Clean(want))
	}
	return filepath.Clean(real) == filepath.Clean(want)
}

// samePathText reports whether two paths are the same text after
// filepath.Clean, without the Windows verbatim prefix, and on Windows
// without case (NTFS names compare without case).
func samePathText(a, b string) bool {
	a, b = filepath.Clean(plainPath(a)), filepath.Clean(plainPath(b))
	if runtime.GOOS == "windows" {
		return strings.EqualFold(a, b)
	}
	return a == b
}

// loadDirTarget returns the path to open for a file that the server names
// during a load: the same base name inside the canonical work directory
// (cn.loadDir). It returns "" when the file is not directly inside that
// directory after its directory part is resolved. The caller opens the
// returned path, so the check and the open use one path: the server's
// spelling (a link in a parent directory) is never opened.
func (cn *conn) loadDirTarget(path string) string {
	path = plainPath(path) // the normal form only (WINDOWS CONTAINMENT)
	base := filepath.Base(path)
	if base == "" || base == "." || base == ".." || base == string(filepath.Separator) {
		return ""
	}
	// The server names the LOGDIR that the load sent, so the text matches
	// first. That check needs no resolve: when the work directory is gone
	// (a disk or permission problem), the open below fails with a WARNING
	// instead of a refusal that fails the load (#513: a log problem is
	// never an error). Another spelling must resolve to the directory.
	if dir := filepath.Dir(path); !samePathText(dir, cn.loadDir) && !sameRealPath(dir, cn.loadDir) {
		return ""
	}
	return filepath.Join(cn.loadDir, base)
}

/**************************************************************************
 * Function: getFileFromBE - This Routine opens a file in the temp directory
 *           using the filename specified by the BE in /tmp or c:\.
 *           The data sent by the BE are then written into this file.
 *
 * Parameters:
 *
 *  In       logDir - directory to put the file
 *           filename - name of file to write.
 *           logType - not used at this implementation.
 *
 *  Out      boolean - success or failure.
 *
 ****************************************************************************/
func (cn *conn) getFileFromBE(logDir string, filename string, logType int) bool {

	var status bool = true
	var fullpath string
	var fh *os.File
	var err error

	// If no explicit -logDir mentioned (defaulted by backend to /tmp).
	// Upstream built the path for windows and linux only, so on darwin and the
	// BSDs the log went to a relative ".nzlog" in the working directory.
	if runtime.GOOS == "windows" {
		fullpath = fmt.Sprintf("%s\\%s", logDir, filename)
	} else {
		fullpath = fmt.Sprintf("%s/%s", logDir, filename)
	}

	// A refusal must NOT return early: the log stream is already in flight and
	// abandoning it mid-message desyncs the connection. Drain to the terminator
	// either way and write nothing (os.DevNull).
	logSuffix := ""
	switch logType {
	case 1:
		logSuffix = ".nzlog"
	case 2:
		logSuffix = ".nzbad"
	case 3:
		logSuffix = ".nzstats"
	}
	loadLog := ""
	if logSuffix != "" && cn.loadDir != "" {
		loadLog = cn.loadDirTarget(fullpath + logSuffix)
	}
	if logSuffix != "" && cn.loadDir != "" && loadLog == "" {
		// During a load from the helper's own file, the server writes its
		// log files only into the private work directory of that file (the
		// LOGDIR of the statement). Another path is refused: the stream is
		// read to nowhere, and the error at 'Z' fails the load, so its
		// transaction rolls back.
		cn.extRefuse(fmt.Sprintf("external table: the server asked to write the log file %q outside the work directory %q of the load; the driver refuses it", fullpath+logSuffix, cn.loadDir))
		status = false
	} else if logSuffix != "" && cn.loadDir != "" {
		// A log file of the load, inside its work directory. The #333 move
		// into localdatadir does not apply: the work directory is already
		// inside it. Open the path that the check returned.
		fullpath = loadLog
		var used string
		if fh, used, err = openLoadLog(cn.loadDir, filepath.Base(loadLog)); err != nil {
			msg := fmt.Sprintf("the server's log file %q was not written: %v", fullpath, err)
			elog.Infof(chopPath(funName()), "WARNING: %s", msg)
			cn.addNotice("WARNING: " + msg)
			fh, err, status = nil, nil, false
		} else if used != fullpath {
			elog.Infof(chopPath(funName()), "WARNING: the server's log file %q exists already; the driver wrote the new log to %q (#656)", fullpath, used)
		}
	} else if logSuffix != "" {
		fullpath = fullpath + logSuffix
		// #333: with localdatadir set, the server's log directory (/tmp by
		// default) lies outside it. Containment would refuse it and fail a
		// load that committed. Write the same base name inside localdatadir
		// instead. A log file is a courtesy: if it cannot be written, skip it
		// with a WARNING and a notice, and never fail the load.
		if cfg := cn.opts["localdatadir"]; cfg != "" {
			fullpath = filepath.Join(cfg, filepath.Base(fullpath))
		}
		prevRefused := cn.extRefused
		logTarget := cn.checkedExtTabPath(fullpath)
		used := ""
		if logTarget != "" {
			// #51: no-follow, link count 1. #656: exclusive; an existing
			// name gives a fresh name (job.nzlog.2), never a replace.
			fh, used, err = cn.openLogUnique(logTarget)
			if err == nil && used != logTarget {
				msg := fmt.Sprintf("the server's log file %q exists already; the driver wrote the new log to %q (#656)", logTarget, used)
				elog.Infof(chopPath(funName()), "WARNING: %s", msg)
				cn.addNotice("WARNING: " + msg)
			}
		}
		if logTarget == "" || err != nil || cn.extRefused != prevRefused {
			why := cn.extRefused
			if err != nil {
				why = err.Error()
			}
			cn.extRefused = prevRefused // a log problem must not fail the load
			if fh != nil {
				fh.Close()
			}
			fh, err = nil, nil
			status = false
			msg := fmt.Sprintf("the server's log file %q was not written: %s", fullpath, why)
			elog.Infof(chopPath(funName()), "WARNING: %s", msg)
			cn.addNotice("WARNING: " + msg)
		}
	} else {
		// An unknown log type: drain the stream and write nothing (fh stays nil).
		status = false
	}

	if err != nil { // file open failed
		elog.Infof(chopPath(funName()), "Error opening file: %q", err)
		status = false
	}
	// Close the file however the function ends: a malformed message makes
	// recvN raise, which used to leak the open handle.
	defer func() {
		if fh != nil {
			if err := fh.Close(); err != nil {
				elog.Infof(chopPath(funName()), "Unable to close the file: %q", err)
			}
		}
	}()

	for {

		numBytesbuf := cn.recvN(4)
		numBytes := numBytesbuf.int32()

		if numBytes == 0 { // zeros means EOF, no more data
			break
		}

		dataBuffer := cn.recvN(numBytes)

		if status {
			if _, err := fh.Write([]byte(dataBuffer)); err != nil {
				// CANCEL CLEANUP RULE (#513): a log problem is never an
				// error. The rest of the stream is read to nowhere, so the
				// read goes on to 'Z' and the statement keeps its own result.
				msg := fmt.Sprintf("the server's log file %q was not written completely: %v", fh.Name(), err)
				elog.Infof(chopPath(funName()), "WARNING: %s", msg)
				cn.addNotice("WARNING: " + msg)
				status = false
			} else {
				elog.Debugln(chopPath(funName()), "Successfully written data into file", fh.Name())
			}
		}
	}

	return status
}

// simpleQuery runs query and reads its response up to the first row
// description. The rows read the rest. A response with no row description
// (comment-only SQL, SHOW, a DDL statement) gives rows with no columns: before
// GH #152 comment-only SQL gave nil rows and a nil-pointer panic, and a
// notice gave a fake one-row result set with a column named NOTICE. The
// notices are now in Notices (see NoticeReader).
func (cn *conn) simpleQuery(query string) (res *rows, err error) {
	defer cn.errRecover(&err)

	send, after, err := cn.startStatement(query)
	if err != nil {
		return nil, err
	}
	if err = cn.sendQuery(send); err != nil {
		return nil, err
	}
	res = &rows{cn: cn, gen: cn.respGen}
	for {
		typ, body, tag, err := cn.nextRespMsg()
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return nil, err
		}
		switch typ {
		case 'T':
			res.rowsHeader = parsePortalRowDescribe(&body)
			cn.openRows = res
			return res, nil
		case 'C':
			r, t, perr := cn.parseComplete(tag)
			if perr != nil {
				return nil, perr
			}
			res.result, res.tag = r, t
		case 'Z':
			res.done = true
			if after != nil {
				return nil, after
			}
			return res, nil
		case 'D', 'X', 'Y':
			cn.bad = true
			malformed("row data %q before a row description", typ)
		}
	}
}

type noRows struct{}

var emptyRows noRows

var _ driver.Result = noRows{}

func (noRows) LastInsertId() (int64, error) {
	return 0, errNoLastInsertID
}

func (noRows) RowsAffected() (int64, error) {
	return 0, errNoRowsAffected
}

// Decides which column formats to use for a prepared statement.  The input is
// an array of type oids, one element per result column.
func decideColumnFormats(colTyps []fieldDesc, forceText bool) (colFmts []format, colFmtData []byte) {
	if len(colTyps) == 0 {
		return nil, colFmtDataAllText
	}

	colFmts = make([]format, len(colTyps))
	if forceText {
		return colFmts, colFmtDataAllText
	}

	allBinary := true
	allText := true
	for i, t := range colTyps {
		switch t.OID {
		// This is the list of types to use binary mode for when receiving them
		// through a prepared statement.  If a type appears in this list, it
		// must also be implemented in binaryDecode in encode.go.
		case oid.T_bytea:
			fallthrough
		case oid.T_int8:
			fallthrough
		case oid.T_int4:
			fallthrough
		case oid.T_int2:
			fallthrough
		case oid.T_varbinary:
			colFmts[i] = formatBinary
			allText = false

		default:
			allBinary = false
		}
	}

	if allBinary {
		return colFmts, colFmtDataAllBinary
	} else if allText {
		return colFmts, colFmtDataAllText
	} else {
		colFmtData = make([]byte, 2+len(colFmts)*2)
		binary.BigEndian.PutUint16(colFmtData, uint16(len(colFmts)))
		for i, v := range colFmts {
			binary.BigEndian.PutUint16(colFmtData[2+i*2:], uint16(v))
		}
		return colFmts, colFmtData
	}
}

// npsMajorVersion returns the appliance's major NPS release, probed once and
// cached. Smart Associates fork: used to decide whether the ANALYZE describe
// is safe (NPS >= 11) or must be skipped (NPS < 11 rejects it from a golang
// client). Probe failure returns 0 → callers keep stock behaviour.
func (cn *conn) npsMajorVersion() int {
	// cn.npsMajor is set once, eagerly, in Conn_send_query at startup
	// (positive = known, -1 = probed-but-unknown, 0 = never probed). We
	// deliberately DO NOT probe lazily here: doing so from inside
	// adaptRemoteSource/prepareTo re-enters the connection mid-query and
	// desyncs it. 0/-1 → return 0 (callers keep stock behaviour).
	if cn.npsMajor > 0 {
		return cn.npsMajor
	}
	return 0
}

func (cn *conn) prepareTo(query, stmtName string) (_ *stmt, err error) {
	// GH #152: the response reader raises a protocolError on a short read.
	defer cn.errRecover(&err)

	// Smart Associates fork: DO NOT lowercase the whole query. Upstream did
	// `query = strings.ToLower(query)`, which corrupts double-quoted
	// identifiers ("MyTable" -> "mytable" -> relation does not exist) and any
	// case-sensitive text — breaking every parameterized statement that
	// quotes an identifier. Lowercase only a COPY used for prefix detection.
	lquery := strings.ToLower(query)
	st := &stmt{cn: cn, name: stmtName, query: query}

	// GH #80: count with the same lexer as nzInterpolate, so a '?' inside a
	// literal, identifier or comment is not a parameter.
	placeholderCount := 0
	if err := scanSQLPlaceholders(query, func(int) error { placeholderCount++; return nil }); err != nil {
		return nil, err
	}
	st.paramTyps = make([]oid.Oid, placeholderCount)

	index := strings.Index(lquery, "select")
	if index != 0 {
		return st, nil
	}

	// NPS < 11 rejects the "<query> ANALYZE" describe below from a GOLANG
	// session; execQuery/exec supply the row description via simpleQuery
	// anyway, so skip it. NPS 7.2 and 11.2 accept it from an ODBC session,
	// the default (#11), so that session never skips it.
	// An external table statement takes the data channel, not a row
	// description: its describe got an unexpected 'N' and broke the
	// connection (live, NPS 7.2 and 11.2, #11). execQuery supplies the rows.
	if externalRe.MatchString(query) {
		return st, nil
	}
	if maj := cn.npsMajorVersion(); cn.announcedClientType != NPSCLIENT_TYPE_ODBC && maj != 0 && maj < 11 {
		elog.Infoln("NPS < 11: skipping ANALYZE describe (params interpolated client-side)")
		return st, nil
	}
	// For the describe request we must send the query with placeholders
	// neutralised (the row shape doesn't depend on bind values).
	// GH #80: only real placeholders, not a '?' inside a literal or comment.
	{
		var nb strings.Builder
		seg := 0
		_ = scanSQLPlaceholders(query, func(i int) error { // already validated above
			nb.WriteString(query[seg:i])
			nb.WriteString("NULL")
			seg = i + 1
			return nil
		})
		nb.WriteString(query[seg:])
		query = nb.String()
	}
	// " ANALYZE" after a ';' is a syntax error on both generations (live,
	// #11), so a trailing ';' is dropped from the describe.
	query = strings.TrimRight(query, "; \t\r\n")

	// GH #152: read the describe response to its 'Z', so that the statement
	// that follows starts on a frame boundary.
	if _, _, err := cn.startStatement(query); err != nil {
		return nil, err
	}
	// #250: a describe ("... ANALYZE") commits nothing.
	cn.respCommit = false
	elog.Infoln("Processing query:", query)
	buffer := &writeBuf{
		buf: []byte{'P', '\x00', '\x00', '\x00', byte(cn.commandNumber)},
		pos: 1,
	}
	buffer.string(query + " ANALYZE ")
	_, err = cn.c.Write(buffer.buf)
	if err != nil {
		cn.bad = true
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return nil, err
	}
	cn.setRespOpen(true)

	for {
		typ, body, _, err := cn.nextRespMsg()
		if err != nil {
			return st, elog.Fatalf(chopPath(funName()), "%s", err.Error())
		}
		switch typ {
		case 'T':
			st.rowsHeader = parsePortalRowDescribe(&body)
		case 'Z':
			return st, nil
		}
	}
}

func (cn *conn) Prepare(q string) (_ driver.Stmt, err error) {
	if cn.bad {
		return nil, driver.ErrBadConn
	}
	if setsDatestyle(q) { // #488: nothing is sent
		return nil, errSetDatestyle
	}
	if err := cn.refuseTxControl(q); err != nil { // port rule 10
		return nil, err
	}
	defer cn.errRecover(&err)
	if len(q) >= 4 && strings.EqualFold(q[:4], "COPY") {
		s, err := cn.prepareCopyIn(q)
		if err == nil {
			cn.inCopy = true
		}
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return s, err
		}
		return s, nil
	}
	return cn.prepareTo(q, cn.gname())
}

func (cn *conn) Close() (err error) {
	// #188 F2 addendum 4: a statement runs on another goroutine. Closing
	// the socket under a running query restarts NPS 7.2, so cancel it and
	// wait for its answer to 'Z' first; close at once only after the drain
	// deadline.
	// #741: on a dead socket the statement cannot answer, and the server
	// already lost the session, so skip the cancel and close at once.
	if cn.stmtRunning.Load() && cn.haveCancelKey && !cn.sockDead.Load() {
		if !cn.cancelAndDrain() {
			elog.Fatalf(chopPath(funName()), "the running statement did not end within %v after the cancel; closing the connection", cancelDrainTimeout)
		}
	}
	// Skip cn.bad return here because we always want to close a connection.
	defer cn.errRecover(&err)
	// Ensure that cn.c.Close is always run. Since error handling is done with
	// panics and cn.errRecover, the Close must be in a defer.
	defer func() {
		cerr := cn.c.Close()
		if err == nil {
			err = cerr
		}
	}()

	// Don't go through send(); ListenerConn relies on us not scribbling on the
	// scratch buffer of this connection.
	return cn.sendSimpleMessage('X')
}

// Implement the "Queryer" interface
func (cn *conn) Query(query string, args []driver.Value) (driver.Rows, error) {
	return cn.query(query, args)
}

func (cn *conn) query(query string, args []driver.Value) (_ *rows, err error) {
	if cn.bad {
		return nil, driver.ErrBadConn
	}
	if cn.inCopy {
		return nil, errCopyInProgress
	}
	if setsDatestyle(query) { // #488: nothing is sent
		return nil, errSetDatestyle
	}
	if err := cn.refuseTxControl(query); err != nil { // port rule 10
		return nil, err
	}
	defer cn.errRecover(&err)
	// Check to see if we can use the "simpleQuery" interface, which is
	// *much* faster than going through prepare/exec
	if len(args) == 0 {
		return cn.simpleQuery(query)
	}

	if cn.binaryParameters {
		err = cn.sendBinaryModeQuery(query, args)
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return nil, err
		}
		err = cn.readParseResponse()
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return nil, err
		}
		err = cn.readBindResponse()
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return nil, err
		}
		rows := &rows{cn: cn}
		rows.rowsHeader, err = cn.readPortalDescribeResponse()
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return nil, err
		}
		err = cn.postExecuteWorkaround()
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return nil, err
		}
		return rows, nil
	}
	st, err := cn.prepareTo(query, "")
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return nil, err
	}
	// Smart Associates fork: use the rows execQuery actually produced (they
	// carry the row description from execution) rather than re-wrapping with
	// st.rowsHeader. A GOLANG session skips the ANALYZE describe on NPS < 11, so
	// st.rowsHeader is empty and the old code returned 0 columns ("expected
	// 0 destination arguments in Scan"). simpleQuery supplies the header on
	// every generation.
	r, err := st.execQuery(args)
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return nil, err
	}
	if rws, ok := r.(*rows); ok {
		return rws, nil
	}
	return &rows{cn: cn, rowsHeader: st.rowsHeader}, nil
}

// Implement the optional "Execer" interface for one-shot queries
func (cn *conn) Exec(query string, args []driver.Value) (res driver.Result, err error) {
	if cn.bad {
		return nil, driver.ErrBadConn
	}
	if setsDatestyle(query) { // #488: nothing is sent
		return nil, errSetDatestyle
	}
	if err := cn.refuseTxControl(query); err != nil { // port rule 10
		return nil, err
	}
	defer cn.errRecover(&err)
	// Check to see if we can use the "simpleExec" interface, which is
	// *much* faster than going through prepare/exec
	if len(args) == 0 {
		// ignore commandTag, our caller doesn't care
		r, _, err := cn.simpleExec(query)
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return r, err
		}
		return r, nil
	}

	if cn.binaryParameters {
		err = cn.sendBinaryModeQuery(query, args)
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return nil, err
		}
		err = cn.readParseResponse()
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return nil, err
		}
		err = cn.readBindResponse()
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return nil, err
		}
		_, err = cn.readPortalDescribeResponse()
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return nil, err
		}
		err = cn.postExecuteWorkaround()
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return nil, err
		}
		res, _, err = cn.readExecuteResponse("Execute")
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return nil, err
		}
		return res, nil
	}
	// Use the unnamed statement to defer planning until bind
	// time, or else value-based selectivity estimates cannot be
	// used.
	st, err := cn.prepareTo(query, "")
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return nil, err
	}
	r, err := st.Exec(args)
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return nil, err
	}
	return r, nil
}

func (cn *conn) send(m *writeBuf) error {
	elog.Debugln(chopPath(funName()), "Sock write buffer  ", m.wrap())
	return cn.write(m)
}

// sendSecret sends a message that carries the password, or a salted digest of
// it. It logs no byte of the payload at any level.
func (cn *conn) sendSecret(m *writeBuf) error {
	elog.Debugln(chopPath(funName()), "Sock write buffer  (password message, redacted)")
	return cn.write(m)
}

func (cn *conn) write(m *writeBuf) error {
	//wrap function appends length of the data in int32 format
	_, err := cn.c.Write(m.wrap())
	if err != nil {
		elog.Infoln(chopPath(funName()), "Error : ", err)
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return err
	}
	return nil
}

func (cn *conn) sendStartupPacket(m *writeBuf) error {
	_, err := cn.c.Write((m.wrap())[1:])
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return err
	}
	return nil
}

// Send a message of type typ to the server on the other end of cn.  The
// message should have no payload.  This method does not use the scratch
// buffer.
func (cn *conn) sendSimpleMessage(typ byte) (err error) {
	_, err = cn.c.Write([]byte{typ, '\x00', '\x00', '\x00', '\x04'})
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return err
	}
	return nil
}

// saveMessage memorizes a message and its buffer in the conn struct.
// recvMessage will then return these values on the next call to it.  This
// method is useful in cases where you have to see what the next message is
// going to be (e.g. to see whether it's an error or not) but you can't handle
// the message yourself.
func (cn *conn) saveMessage(typ byte, buf *readBuf) error {
	if cn.saveMessageType != 0 {
		cn.bad = true
		return elog.Fatalf(chopPath(funName()), "unexpected saveMessageType %d", cn.saveMessageType)
	}
	cn.saveMessageType = typ
	cn.saveMessageBuffer = *buf
	return nil
}

// recvMessage receives any message from the backend, or returns an error if
// a problem occurred while reading the message.
func (cn *conn) recvMessage(r *readBuf) (byte, error) {
	// workaround for a QueryRow bug, see exec
	if cn.saveMessageType != 0 {
		t := cn.saveMessageType
		*r = cn.saveMessageBuffer
		cn.saveMessageType = 0
		cn.saveMessageBuffer = nil
		return t, nil
	}
	x := cn.scratch[:7]
	_, err := io.ReadFull(cn.buf, x)
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return 0, err
	}

	// read the type and length of the message that follows
	t := x[0]
	n := int(binary.BigEndian.Uint32(x[1:])) - 4
	// The length comes from the server. A value below 4 would make the slice
	// below panic. A huge value would allocate before any body byte arrives.
	if n < 0 || n > maxMessageBody {
		cn.bad = true
		return 0, elog.Fatalf(chopPath(funName()), "smartwire: invalid message length %d", n+4)
	}
	var y []byte
	if n <= len(cn.scratch) {
		y = cn.scratch[:n]
		_, err = io.ReadFull(cn.buf, y)
	} else {
		// Read in a bounded way: memory grows with the bytes that arrive.
		y, err = io.ReadAll(io.LimitReader(cn.buf, int64(n)))
		if err == nil && len(y) != n {
			err = io.ErrUnexpectedEOF
		}
	}
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return 0, err
	}
	*r = y
	return t, nil
}

// recv receives a message from the backend, but if an error happened while
// reading the message or the received message was an ErrorResponse, it will return error
// NoticeResponses are ignored.  This function should generally be used only
// during the startup sequence.
func (cn *conn) recv() (t byte, r *readBuf, err error) {
	for {
		var err error
		r = &readBuf{}
		t, err = cn.recvMessage(r)
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return t, r, err
		}

		switch t {
		case 'E':
			return t, r, parseError(r)
		case 'N':
			// ignore
		default:
			return t, r, nil
		}
	}
}

// recv1Buf is exactly equivalent to recv1, except it uses a buffer supplied by
// the caller to avoid an allocation.
func (cn *conn) recv1Buf(r *readBuf) byte {
	for {
		t, err := cn.recvMessage(r)
		if err != nil {
			elog.Debugln(chopPath(funName()), "Error while receiving message : ", err)
		}

		switch t {
		case 'A', 'N':
			// ignore
		case 'S':
			cn.processParameterStatus(r)
		default:
			return t
		}
	}
}

// recv1 receives a message from the backend, panicking if an error occurs
// while attempting to read it.  All asynchronous messages are ignored, with
// the exception of ErrorResponse.
func (cn *conn) recv1() (t byte, r *readBuf) {
	r = &readBuf{}
	t = cn.recv1Buf(r)
	return t, r
}

func (cn *conn) ssl(o values) error {
	upgrade, err := ssl(o)
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return err
	}

	if upgrade == nil {
		// Nothing to do
		return nil
	}

	w := cn.writeBuf(0)
	w.int32(80877103)
	if err = cn.sendStartupPacket(w); err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return err
	}

	b := cn.scratch[:1]
	_, err = io.ReadFull(cn.c, b)
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return err
	}

	if b[0] != 'S' {
		return ErrSSLNotSupported
	}

	cn.c, err = upgrade(cn.c)
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return err
	}
	return nil
}

// isDriverSetting returns true iff a setting is purely for configuring the
// driver's options and should not be sent to the server in the connection
// startup packet.
func isDriverSetting(key string) bool {
	if strings.HasPrefix(key, dsnSessionPrefix) { // #979: session settings
		return true
	}
	switch key {
	case "host", "port":
		return true
	case "password":
		return true
	case "sslmode", "sslcert", "sslkey", "sslrootcert", "localdatadir", "unloadoverwrite", "unloadtimestamp":
		return true
	case "fallback_application_name":
		return true
	case "connect_timeout":
		return true
	case "tcp_keepalive", "tcp_keepalive_idle", "tcp_keepalive_interval", "tcp_keepalive_count":
		return true
	case "disable_prepared_binary_result":
		return true
	case "binary_parameters":
		return true
	case "char_varchar_encoding", "json_encoding":
		return true
	case "kerberos", "krb5ccache", "krb5keytab", "krb5principal": // #979
		return true

	default:
		return false
	}
}

func (cn *conn) recvSingleByte() (t byte, err error) {
	if cn.peeked {
		// Review 3 of PR #1034: the probe for a late answer read its first
		// byte (readLateAnswers).
		cn.peeked = false
		return cn.peekByte, nil
	}
	for {
		data := make([]byte, 1)
		nread, err := cn.readSock(data[:])
		// #526: the error comes first. A read of 0 bytes with io.EOF is a
		// closed connection; the old order tested nread first and lost it.
		if nread == 1 {
			return data[0], nil
		}
		if err != nil {
			cn.markDeadOnReadError(err)
			elog.Fatalf(chopPath(funName()), "single byte read failed: %v", err)
			return data[0], err
		}
		return data[0], io.ErrNoProgress
	}
}

// maxMessageBody is the largest message body, in bytes, that the driver
// accepts from the server.
const maxMessageBody = 256 << 20

func (cn *conn) recv_n_bytes(n int) (r readBuf, err error) {
	if n < 0 || n > maxMessageBody {
		cn.bad = true
		return nil, elog.Fatalln(chopPath(funName()), "Invalid read size : ", n)
	}
	for {
		var totalRead int = 0
		data := make([]byte, n)
		for totalRead < n {
			nread, err := cn.readSock(data[totalRead:]) // it reads max 1024bytes in one go. Which also has handhsake data. If large data read is getting processed this is very imp
			if err != nil {
				cn.markDeadOnReadError(err)
				// #526: keep the cause (io.EOF, a reset) for the caller.
				elog.Fatalln(chopPath(funName()), "Error reading n bytes : ", n, err)
				return data, err
			}
			totalRead = totalRead + nread
		}
		return data, nil
	}
}

func (cn *conn) startup(o values) (err error) {
	// (#52) A malformed handshake or authentication message must give an
	// error, not a runtime panic that crashes the application.
	defer cn.errRecover(&err)
	// (#52) A step that fails must never report success: every failed step
	// returns an error and marks the connection bad.
	fail := func(step string, e error) error {
		cn.bad = true
		if e == nil {
			e = fmt.Errorf("smartwire: connection setup failed at %s", step)
		}
		elog.Fatalf(chopPath(funName()), "%s", e.Error())
		return e
	}
	// Send the backend the name of the database we want to connect to, and the
	// user we want to connect as.  Additionally, we send over any run-time
	// parameters potentially included in the connection string.  If the server
	// doesn't recognize any of them, it will reply with an error.
	elog.Infoln("Starting handshake negotiation with server")
	versionPacket := HsVersion{
		opcode:  HSV2_CLIENT_BEGIN,
		version: CP_VERSION_6,
	}
	b := cn.writeBuf(0)
	b.int16(versionPacket.opcode)
	b.int16(versionPacket.version)
	elog.Debugln(chopPath(funName()), "Sending version ", versionPacket.version)
	err = cn.send(b)
	if err != nil {
		return fail("sending the protocol version", err)
	}
	//Handskhake negotiation with server
	for rounds := 0; ; rounds++ {
		if rounds >= 8 {
			return fail("version negotiation", fmt.Errorf("smartwire: the server kept refusing every protocol version"))
		}
		beresp, rerr := cn.recvSingleByte()
		if rerr != nil {
			return fail("version negotiation", rerr)
		}
		elog.Debugf(chopPath(funName()), "Backend response  %c \n", beresp)
		if beresp == 'N' {
			cn.hsVersion = versionPacket.version
			cn.protocol2 = 0
			elog.Debugln(chopPath(funName()), "Exiting. Version (conn-protocol) = ", versionPacket.version)
			break
		} else if beresp == 'M' {
			/* Backend doesnt support this version */
			version, rerr := cn.recvSingleByte()
			if rerr != nil {
				return fail("version negotiation", rerr)
			}
			elog.Debugf(chopPath(funName()), "Version received from backend : %c \n", version)
			if version == '2' {
				/* Backend that support handshake version 2 return the version number
				* as a non-null erminated string. So in fact is sends the version as
				* char '2'.
				* The later backend return the version as an unsigned short int
				 */
				versionPacket.version = CP_VERSION_2
			} else if version == '3' {
				/* Backend that support handshake version 3 return the version number
				 * as a non-null erminated string. So in fact is sends the version as
				 * char '3'.
				 * The later backend return the version as an unsigned short int
				 */
				versionPacket.version = CP_VERSION_3
			} else if version == '4' {
				versionPacket.version = CP_VERSION_4
			} else if version == '5' {
				versionPacket.version = CP_VERSION_5
			}
			b = cn.writeBuf(0)
			b.int16(versionPacket.opcode)
			b.int16(versionPacket.version)
			elog.Debugln(chopPath(funName()), "Sending version ", versionPacket.version)
			err = cn.send(b)
			if err != nil {
				return fail("sending the protocol version", err)
			}

		} else if beresp == 'E' {
			/* We no longer support the old startup packet approach for
			 * establishing connection
			 */
			return fail("version negotiation", fmt.Errorf("smartwire: Bad attribute value error"))
		} else {
			return fail("version negotiation", fmt.Errorf("smartwire: Bad protocol error"))
		}

	}
	elog.Infoln("Handshake negotiation successful")

	// guardium related information. Smart Associates fork: use the guarded
	// userCurrent() ($USER fallback) instead of user.Current(), whose error
	// was ignored and then dereferenced — a nil-pointer panic on EVERY
	// connection in a container whose arbitrary UID has no passwd entry
	// (OpenShift/scratch images without cgo). Telemetry-only value.
	osUser, _ := userCurrent()
	if osUser == "" {
		osUser = "unknown"
	}
	cn.guardium_clientOS = runtime.GOOS
	cn.guardium_clientOSUser = osUser
	cn.guardium_clientHostName, err = os.Hostname()
	cn.guardium_applName = filepath.Base(os.Args[0])

	//Send handshake information to server
	elog.Infoln("Send handshake information to server")
	success, err := cn.Conn_send_database(o)
	if success != true {
		return fail("sending the database", err)
	}

	success = cn.Conn_set_next_dataprotocol()
	err = nil // the bool-only step must not inherit an earlier err
	if success != true {
		return fail("the data protocol", err)
	}

	success, err = cn.Conn_secure_session()
	if success != true {
		return fail("the TLS negotiation", err)
	}

	switch cn.hsVersion {
	case CP_VERSION_6:
		fallthrough
	case CP_VERSION_4:
		success, err = cn.Conn_send_handshake_version4(o)
		break
	case CP_VERSION_5:
		fallthrough
	case CP_VERSION_3:
		success, err = cn.Conn_send_handshake_version2(o)
		break
	case CP_VERSION_2:
		success, err = cn.Conn_send_handshake_version2(o)
		break
	}
	if success != true {
		return fail("the handshake", err)
	}

	//Authenticate the user
	success, err = cn.Conn_authenticate(o)
	if success != true {
		return fail("authentication", err)
	}

	//Restricted session related code
	cn.commandNumber = -1

	// The session setup query (nz_encoding and friends): its error was
	// ignored because the code tested the stale success flag.
	if err = cn.Conn_send_query(); err != nil {
		return fail("the session setup query", err)
	}

	cn.commandNumber = 0
	elog.Infoln("Connection successful !!")

	return nil
}

func (cn *conn) Conn_send_query() error {

	var query string

	rows, err := cn.simpleQuery("set nz_encoding to 'utf8'")
	if err != nil {
		return driver.ErrBadConn
	}

	/*	Set the Datestyle to the format the driver expects it to be in */
	if cn.opts["datestyle"] == "MDY" {
		query = "set DateStyle to 'US'"
	} else if cn.opts["datestyle"] == "DMY" {
		query = "set DateStyle to 'EUROPEAN'"
	} else {
		query = "set DateStyle to 'ISO'"
	}

	rows, err = cn.simpleQuery(query)
	if err != nil {
		return driver.ErrBadConn
	}

	cn.measureTypmodHeader()

	// to be implemented : how to pass username, platform, client version etc in below query
	// Smart Associates fork: guarded user lookup (see the guardium note
	// above) — was a nil-deref panic in passwd-less containers.
	osUser, _ := userCurrent()
	if osUser == "" {
		osUser = "unknown"
	}
	client_info := fmt.Sprintf("select version(), 'Netezza Golang Client Version: %s', '%s', 'OS Platform: %s', 'OS Username: %s'", smartwire_client_version, runtime.GOARCH, runtime.GOOS, osUser)
	rows, err = cn.simpleQuery(client_info)
	if err != nil {
		return driver.ErrBadConn
	}
	noofcols := make([]driver.Value, len(rows.Columns()))
	rows.NextForCatalogueQuery(noofcols)
	rows.Close() // GH #152 review: the next statement refuses open rows

	client_info = fmt.Sprintf("SET CLIENT_VERSION = '%s'", smartwire_client_version)
	rows, err = cn.simpleQuery(client_info)
	if err != nil {
		return driver.ErrBadConn
	}

	rows, err = cn.simpleQuery("select ascii(' ') as space, encoding as ccsid from _v_database where objid = current_db")
	if err != nil {
		return driver.ErrBadConn
	}
	noofcols = make([]driver.Value, len(rows.Columns()))
	rows.NextForCatalogueQuery(noofcols)
	rows.Close() // GH #152 review: the next statement refuses open rows

	rows, err = cn.simpleQuery("select feature from _v_odbc_feature where spec_level = '3.5'")
	if err != nil {
		return driver.ErrBadConn
	}
	noofcols = make([]driver.Value, len(rows.Columns()))
	rows.NextForCatalogueQuery(noofcols)
	rows.Close() // GH #152 review: the next statement refuses open rows

	rows, err = cn.simpleQuery("select identifier_case, current_catalog, current_user")
	if err != nil {
		return driver.ErrBadConn
	}
	noofcols = make([]driver.Value, len(rows.Columns()))
	rows.NextForCatalogueQuery(noofcols)
	rows.Close() // GH #152 review: the next statement refuses open rows

	// Smart Associates fork: capture the NPS major version HERE, at startup,
	// while still in the bootstrap sequence. Probing lazily later (from inside
	// adaptRemoteSource/prepareTo, mid-way through another query's send path)
	// re-enters the connection and desyncs it ("Unknown response '\x00'").
	// Default to -1 (probed, unknown) so the lazy fallback never fires.
	cn.npsMajor = -1
	verRows, verr := cn.simpleQuery("select system_software_version from _v_system_info")
	if verr == nil {
		vcols := make([]driver.Value, len(verRows.Columns()))
		// NextForCatalogueQuery fills vcols but returns io.EOF at the
		// trailing 'C' — so DON'T gate on its return (the bootstrap's other
		// callers ignore it for the same reason); the row is in vcols.
		if len(vcols) > 0 {
			verRows.NextForCatalogueQuery(vcols)
			var vs string
			switch t := vcols[0].(type) {
			case string:
				vs = t
			case []byte:
				vs = string(t)
			default:
				vs = fmt.Sprintf("%v", vcols[0])
			}
			// Robust: the first integer run in the string is the major
			// release ("Release 7.2.1.11-P2 [Build 7]" -> 7,
			// "Release 11.2.1.10" -> 11) regardless of value type/padding.
			if m := firstIntRe.FindString(vs); m != "" {
				if maj, e := strconv.Atoi(m); e == nil && maj > 0 {
					cn.npsMajor = maj
					elog.Infoln("NPS major version:", maj)
				}
			}
		}
		verRows.Close()
	}
	cn.commandNumber = 0

	rows.Close()
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return err
	}
	return nil
}

// NextForCatalogueQuery reads one row, as Next does. The startup queries use
// it; before GH #152 it read a different part of each frame.
func (res *rows) NextForCatalogueQuery(dest []driver.Value) (err error) {
	return res.Next(dest)
}

func convertDecimalToBinary(number byte) []byte {
	binary := make([]byte, 8)
	var remainder byte
	i := 0

	for number != 0 {
		remainder = number % 2
		number = number / 2
		binary[7-i] = remainder
		i++
	}
	return binary
}

// readTuples decodes the body of a 'D' row: a null bitmap (one bit per
// column, most significant bit first), then each value that is not null with
// an int32 length that counts its own 4 bytes. A nil dest discards the row.
func (rs *rows) readTuples(body readBuf, dest []driver.Value) (err error) {
	n := len(rs.colNames)
	bitmap := body.next((n + 7) / 8)
	if dest == nil {
		return nil
	}
	if len(dest) < n {
		malformed("'D' row has %d columns, the destination has %d", n, len(dest))
	}
	// One check per row, not per field: the Debug line below runs for every
	// field of every row.
	debugOn := logEnabled(&Debug)
	for i := 0; i < n; i++ {
		if bitmap[i/8]&(0x80>>(uint(i)%8)) == 0 {
			dest[i] = nil
			continue
		}
		length := body.int32() - 4
		if isJSONOid(rs.colTyps[i].OID) && rs.colFmts[i] == formatText {
			// #1063: UTF-8, else LATIN9, or what json_encoding forces.
			dest[i], err = rs.cn.jsonEnc.decode(body.next(length), typeNameOf(rs.colTyps[i].OID))
		} else {
			dest[i], err = decode(&rs.cn.parameterStatus, body.next(length), rs.colTyps[i].OID, rs.colFmts[i])
		}
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			if errors.Is(err, errInvalidUTF8) {
				// #999: SQLSTATE 22021 and the column. The message was
				// read in full, so the connection is in step.
				return newDecodeError(i+1, rs.colNames[i], err)
			}
			return err
		}
		if debugOn {
			elog.Debugln(chopPath(funName()), rs.rowsHeader.colNames[i], ":", dest[i])
		}
	}
	return nil
}

// stale reports whether another statement started on the connection after
// these rows, or the response is fully read. The rest of the response was
// then read by startStatement, so there is nothing left for these rows.
func (res *rows) stale() bool {
	return res.gen != res.cn.respGen || !res.cn.respOpen
}

// Next reads the next row of the current result set. At the end of the set
// it reads ahead to the next row description (then HasNextResultSet is
// true) or to the end of the response. A server error in any statement of
// the query is returned, also after the rows of earlier statements (GH #152).
func (res *rows) Next(dest []driver.Value) error {
	return res.cn.timeoutErr(res.ctx, withCtxErr(res.ctx, res.next1(dest)))
}

func (res *rows) next1(dest []driver.Value) (err error) {
	if res.done || res.setDone {
		return io.EOF
	}
	cn := res.cn
	if res.stale() {
		// The response ended without these rows: they were drained or the
		// connection was closed. Never a clean end of rows.
		res.done = true
		return errRowsDiscarded
	}
	if cn.bad {
		return driver.ErrBadConn
	}
	defer cn.errRecover(&err)

	if cn.cancelWentOut() {
		// Review 3 of PR #1034: the context ended and the cancel went out.
		// Read the rest of the answer to 'Z' now, at the speed of the
		// driver, and end the rows. A slow caller would otherwise take
		// each row of a full socket buffer, miss the drain deadline and
		// lose the connection.
		res.done = true
		if serr := cn.drainResponse(); serr != nil {
			return serr
		}
		if cn.bad {
			return driver.ErrBadConn
		}
		return errCancelledRows()
	}

	for {
		typ, body, tag, err := cn.nextRespMsg()
		if err != nil {
			res.done = true
			return err
		}
		switch typ {
		case 'D':
			return res.decodeFailure(res.readTuples(body, dest))
		case 'X': // the DBOS tuple descriptor of a table scan
			res.Res_get_dbos_column_descriptions(&body)
			res.dbosTuple = true
		case 'Y': // a DBOS data tuple
			res.status = PGRES_TUPLES_OK
			// #946: a CHAR or VARCHAR value that char_varchar_encoding
			// cannot decode is an error of this row. The message is read
			// in full, so the connection stays usable; rows.Close reads
			// the rest of the response. #999: see decodeFailure.
			return res.decodeFailure(res.Res_read_dbos_tuple(body, dest))
		case 'C':
			r, t, perr := cn.parseComplete(tag)
			if perr != nil {
				res.done = true
				return perr
			}
			res.result, res.tag = r, t
			return res.endSet()
		case 'T':
			h := parsePortalRowDescribe(&body)
			res.next = &h
			res.setDone = true
			return io.EOF
		case 'Z':
			res.done = true
			return io.EOF
		}
	}
}

// decodeFailure handles the error of a row (#999). A value that the driver
// cannot decode is a client-side read error: the driver reads the server
// answer to its 'Z' first, so the connection stays in step, and then
// returns the decode error (SQLSTATE 22021). When the rest of the answer
// holds a server error, that error wins. The decode error never changes the
// transaction state: only a server error fails a transaction, so the next
// statement and COMMIT still work. Any other error passes through.
func (res *rows) decodeFailure(err error) error {
	if err == nil || !isDecodeError(err) {
		return err
	}
	res.done = true
	if serr := res.cn.drainResponse(); serr != nil {
		return serr
	}
	return err
}

// endSet reads past the end of a result set to the next row description or
// to 'Z'. The tags of statements without rows on the way are kept in
// Result and Tag.
func (res *rows) endSet() error {
	cn := res.cn
	for {
		typ, body, tag, err := cn.nextRespMsg()
		if err != nil {
			res.done = true
			return err
		}
		switch typ {
		case 'T':
			h := parsePortalRowDescribe(&body)
			res.next = &h
			res.setDone = true
			return io.EOF
		case 'C':
			r, t, perr := cn.parseComplete(tag)
			if perr != nil {
				res.done = true
				return perr
			}
			res.result, res.tag = r, t
		case 'Z':
			res.done = true
			return io.EOF
		case 'D', 'X', 'Y':
			cn.bad = true
			malformed("row data %q before a row description", typ)
		}
	}
}

func CTable_FieldAt(tupdesc DbosTupleDesc, recP readBuf, field int) readBuf {
	/*    Assert(field < tupdesc->numFields); */
	if tupdesc.field_fixedSize[field] != 0 {
		return CTable_i_fixedFieldPtr(recP, tupdesc.field_offset[field])
	}
	return CTable_i_varFieldPtr(recP, tupdesc.fixedFieldsSize, tupdesc.field_offset[field])
}

// fixedField returns the first w bytes of a fixed-size field (#52). The
// decoders read w bytes from it; before #52 they read them through an unsafe
// pointer, past the end of the slice when the server sent a shorter size.
func fixedField(b []byte, w int) []byte {
	if len(b) < w {
		malformed("fixed field needs %d bytes, has %d", w, len(b))
	}
	return b[:w]
}

func CTable_i_fixedFieldPtr(recP readBuf, offset int) readBuf {
	if offset < 0 || offset > len(recP) {
		malformed("DBOS field offset %d outside a %d-byte record", offset, len(recP))
	}
	recP = recP[offset:]
	return recP
}

func CTable_i_varFieldPtr(recP readBuf, fixedOffset int, varDex int) readBuf {
	var lenP readBuf
	var ctr int
	var length int
	lenP = CTable_i_fixedFieldPtr(recP, fixedOffset)
	for ctr = 0; ctr < varDex; ctr++ {
		// #52: a varying field holds at least its 2-byte length, so a length
		// below 2 is malformed. Before #52 a 0 length made no progress and a
		// large varDex spun for up to 2^31 iterations.
		if len(lenP) < 2 {
			malformed("DBOS varying field %d runs past the record", ctr)
		}
		length = int(binary.LittleEndian.Uint16(lenP))
		if length < 2 || length+length%2 > len(lenP) {
			malformed("DBOS varying field %d has length %d, %d bytes remain", ctr, length, len(lenP))
		}
		if length%2 == 0 {
			lenP = lenP[length:]
		} else {
			lenP = lenP[length+1:]
		}
	}
	return lenP
}

func CTable_i_fieldType(tupdesc DbosTupleDesc, coldex int) int {
	/*    Assert((coldex < tupdesc->numFields) && (coldex >= 0)); */
	return (tupdesc.field_type[coldex])
}

func CTable_i_fieldSize(tupdesc DbosTupleDesc, coldex int) int {
	/*    Assert((coldex < tupdesc->numFields) && (coldex >= 0)); */
	return (tupdesc.field_size[coldex])
}

func date2j(y int, m int, d int) int64 {

	var m12 int
	m12 = (m - 14) / 12

	return int64((1461*(y+4800+m12))/4 + (367*(m-2-12*(m12)))/12 - (3*((y+4900+m12)/100))/4 + d - 32075)
} /* date2j() */

func j2date(jd int64, year *int, month *int, day *int) {

	var j, y, m, d int64
	var i, l, n int64

	l = jd + 68569
	n = (4 * l) / 146097
	l -= (146097*n + 3) / 4
	i = (4000 * (l + 1)) / 1461001
	l += 31 - (1461*i)/4
	j = (80 * l) / 2447
	d = l - (2447*j)/80
	l = j / 11
	m = (j + 2) - (12 * l)
	y = 100*(n-49) + i + l

	*year = int(y)
	*month = int(m)
	*day = int(d)
	return
} /* j2date() */

func time2struct(time int64, ts *TIME_STRUCT) {

	time /= 1000000 // NZ microsecs

	ts.hour = (uint16)(time / 3600)
	time = time % 3600
	ts.minute = (uint16)(time / 60)
	ts.second = (uint16)(time % 60)
}

func IntervalToText(span *Interval) string {

	tm := timeStamp{
		tm_year: 0,
		tm_mon:  0,
		tm_mday: 0,
		tm_hour: 0,
		tm_min:  0,
		tm_sec:  0,
	}
	fsec := 0.0
	var neg_yflag, neg_dflag bool

	if interval2tm(span, &tm, &fsec, &neg_yflag, &neg_dflag) != 0 {
		return ""
	}

	fsec /= 1000000

	return EncodeTimeSpan(&tm, fsec)
}

func interval2tm(span *Interval, tm *timeStamp, fsec *float64, neg_yflag *bool, neg_dflag *bool) int {

	tmpVal := 0

	if span.month != 0 {
		tm.tm_year = span.month / 12
		tm.tm_mon = span.month % 12
	} else {
		tm.tm_year = 0
		tm.tm_mon = 0
	}

	if span.month < 0 {
		*neg_yflag = true
	}
	if span.time < 0 {
		*neg_dflag = true
	}

	time := span.time

	if time < 0 {
		tmpVal = int(math.Ceil(float64(time / int64(86400000000))))
	} else {
		tmpVal = int(math.Floor(float64(time / int64(86400000000))))
	}
	if tmpVal != 0 {
		time -= int64(tmpVal) * int64(86400000000)
		tm.tm_mday = tmpVal
	}

	if time < 0 {
		tmpVal = int(math.Ceil(float64(time / int64(3600000000))))
	} else {
		tmpVal = int(math.Floor(float64(time / int64(3600000000))))
	}
	if tmpVal != 0 {
		time -= int64(tmpVal) * int64(3600000000)
		tm.tm_hour = tmpVal
	}

	if time < 0 {
		tmpVal = int(math.Ceil(float64(time / int64(60000000))))
	} else {
		tmpVal = int(math.Floor(float64(time / int64(60000000))))
	}
	if tmpVal != 0 {
		time -= int64(tmpVal) * int64(60000000)
		tm.tm_min = tmpVal
	}

	if time < 0 {
		tmpVal = int(math.Ceil(float64(time / 1000000)))
	} else {
		tmpVal = int(math.Floor(float64(time / 1000000)))
	}
	if tmpVal != 0 {
		time -= int64(tmpVal) * 1000000
		tm.tm_sec = tmpVal
	}

	*fsec = float64(time)

	return 0
}

func EncodeTimeSpan(tm *timeStamp, fsec float64) (str string) {

	/* The sign of year and month are guaranteed to match,
	 * since they are stored internally as "month".
	 * But we'll need to check for is_before and is_nonzero
	 * when determining the signs of hour/minute/seconds fields.
	 */

	var is_nonzero, is_before bool
	if tm.tm_year != 0 {

		str = fmt.Sprintf("%d year", tm.tm_year)
		if abs(tm.tm_year) != 1 {
			str = str + "s"
		} else {
			str = str + ""
		}
		is_before = (tm.tm_year < 0)
		is_nonzero = true

	}

	if tm.tm_mon != 0 {

		if is_nonzero == true {
			str = str + " "
		} else {
			str = str + ""
		}
		if is_before == true && (tm.tm_mon > 0) {
			str = str + "+"
		} else {
			str = str + ""
		}
		str = str + fmt.Sprintf("%d mon", tm.tm_mon)
		if abs(tm.tm_mon) != 1 {
			str = str + "s"
		} else {
			str = str + ""
		}

		is_before = (tm.tm_mon < 0)
		is_nonzero = true
	}

	if tm.tm_mday != 0 {

		if is_nonzero == true {
			str = str + " "
		} else {
			str = str + ""
		}
		if is_before == true && (tm.tm_mday > 0) {
			str = str + "+"
		} else {
			str = str + ""
		}
		str = str + fmt.Sprintf("%d day", tm.tm_mday)
		if abs(tm.tm_mday) != 1 {
			str = str + "s"
		} else {
			str = str + ""
		}

		is_before = (tm.tm_mday < 0)
		is_nonzero = true
	}

	if (is_nonzero == false) || (tm.tm_hour != 0) || (tm.tm_min != 0) || (tm.tm_sec != 0) || (fsec != 0) {

		minus := ((tm.tm_hour < 0) || (tm.tm_min < 0) || (tm.tm_sec < 0) || (fsec < 0))

		if is_nonzero == true {
			str = str + " "
		} else {
			str = str + ""
		}

		if minus == true {
			str = str + "-"
		} else {
			if is_before == true {
				str = str + "+"
			} else {
				str = str + ""
			}
		}

		str = str + fmt.Sprintf("%02d:%02d", abs(tm.tm_hour), abs(tm.tm_min))

		is_nonzero = true

		/* fractional seconds? */
		if fsec != 0 {
			fsec += float64(tm.tm_sec)
			// #673: the server drops trailing zeros of the fraction
			// ("06.5", not "06.500000"); the table path gives the same text.
			str = str + strings.TrimRight(fmt.Sprintf(":%09.6f", math.Abs(fsec)), "0")
			is_nonzero = true

			/* otherwise, integer seconds only? */
		} else if tm.tm_sec != 0 {
			str = str + fmt.Sprintf(":%02d", abs(tm.tm_sec))
			is_nonzero = true
		}
	}

	/* identically zero? then put in a unitless zero... */
	if is_nonzero == false {
		str = str + strconv.Itoa(0)
	}

	return str
} /* EncodeTimeSpan() */

func abs(n int) int {
	if n < 0 {
		return -n
	} else {
		return n
	}

}

/* EncodeTimeOnly()
 * Encode time fields only.
 */
func EncodeTimeOnly(tm *timeStamp, fusec float64, tzp int) (str string) {

	var hour, min int
	if (tm.tm_hour < 0) || (tm.tm_hour > 24) {
		return ""
	}

	if (tm.tm_min < 0) || (tm.tm_min > 59) {
		return ""
	}

	fusec /= 1000000

	str = fmt.Sprintf("%02d:%02d", tm.tm_hour, tm.tm_min)
	/* fractional seconds? */
	if fusec != 0 {
		fusec += float64(tm.tm_sec)
		str = str + fmt.Sprintf(":%09.6f", fusec)
		/* otherwise, integer seconds only? */
	} else if tm.tm_sec != 0 {
		str = str + fmt.Sprintf(":%02d", tm.tm_sec)

	}

	if tzp != 0 {

		hour = -(tzp / 3600)
		temp := tzp / 60

		if temp < 0 {
			temp = -temp
		}
		min = (temp % 60)

		if (hour == 0) && (tzp > 0) {
			str = str + fmt.Sprintf("-00:%02d", min)
		} else {
			if min != 0 {
				str = str + fmt.Sprintf("%+03d:%02d", hour, min)
			} else {
				str = str + fmt.Sprintf("%+03d", hour)
			}
		}
	}

	return str
} /* EncodeTimeOnly() */

func timestamp2struct(dt int64, ts *TIMESTAMP_STRUCT) {

	date := dt / int64(86400000000)
	date0 := date2j(2000, 1, 1)

	time := dt % int64(86400000000)

	if time < 0 {
		time = time + int64(86400000000) // NZ - was 86400 w/o exp
		date -= 1
	}

	/* Julian day routine does not work for negative Julian days */
	if date < -date0 {
		return
	}

	/* add offset to go from J2000 back to standard Julian date */
	date += date0

	j2date(date, &ts.year, &ts.month, &ts.day)

	ts.fraction = int(time % 1000000) // NZ microsecs
	/*
	* Netezza stores the fraction field of TIMESTAMP_STRUCT to
	* microsecond precision. The fraction field of a must be in
	* billionths, per ODBC spec. Therefore, multiply by 1000.
	 */
	ts.fraction *= 1000

	time /= 1000000 // NZ microsecs

	ts.hour = int(time / 3600)
	time -= int64(ts.hour * 3600)
	ts.minute = int(time / 60)
	ts.second = int(time) - (ts.minute * 60)
}

// maxDbosFieldSize is the largest field size a DBOS descriptor may declare
// (#56). A Netezza row is at most 64 KiB.
const maxDbosFieldSize = 65536

func (res *rows) Res_get_dbos_column_descriptions(r *readBuf) {

	var ix int
	var tupdesc DbosTupleDesc

	tupdesc.version = r.int32()
	tupdesc.nullsAllowed = r.int32()
	tupdesc.sizeWord = r.int32()
	tupdesc.sizeWordSize = r.int32()
	tupdesc.numFixedFields = r.int32()
	tupdesc.numVaryingFields = r.int32()
	tupdesc.fixedFieldsSize = r.int32()
	tupdesc.maxRecordSize = r.int32()
	tupdesc.numFields = r.int32()
	// #52: each field takes 9 int32 values (36 bytes) in this message, so a
	// count that the remaining bytes cannot hold is malformed. Before #52 a
	// count near 2^31 made 9 huge allocations before any read failed.
	if tupdesc.numFields < 0 || tupdesc.numFields > len(*r)/36 {
		malformed("DBOS descriptor has %d fields in %d bytes", tupdesc.numFields, len(*r))
	}
	if tupdesc.fixedFieldsSize < 0 {
		malformed("DBOS descriptor fixedFieldsSize %d", tupdesc.fixedFieldsSize)
	}

	tupdesc.field_type = make([]int, tupdesc.numFields)
	tupdesc.field_size = make([]int, tupdesc.numFields)
	tupdesc.field_trueSize = make([]int, tupdesc.numFields)
	tupdesc.field_offset = make([]int, tupdesc.numFields)
	tupdesc.field_physField = make([]int, tupdesc.numFields)
	// logicalField is unused information
	tupdesc.field_logField = make([]int, tupdesc.numFields)
	tupdesc.field_nullAllowed = make([]int, tupdesc.numFields)
	tupdesc.field_fixedSize = make([]int, tupdesc.numFields)
	// springField is unused information
	tupdesc.field_springField = make([]int, tupdesc.numFields)

	for ix = 0; ix < tupdesc.numFields; ix++ {
		tupdesc.field_type[ix] = r.int32()
		tupdesc.field_size[ix] = r.int32()
		// #56: a Netezza row holds at most 64 KiB, so no field is larger.
		// A server size above that drove an unbounded pad loop per tuple.
		if tupdesc.field_size[ix] < 0 || tupdesc.field_size[ix] > maxDbosFieldSize {
			malformed("DBOS descriptor field %d size %d", ix, tupdesc.field_size[ix])
		}
		tupdesc.field_trueSize[ix] = r.int32()
		tupdesc.field_offset[ix] = r.int32()
		tupdesc.field_physField[ix] = r.int32()
		tupdesc.field_logField[ix] = r.int32()
		tupdesc.field_nullAllowed[ix] = r.int32()
		tupdesc.field_fixedSize[ix] = r.int32()
		tupdesc.field_springField[ix] = r.int32()
	}

	tupdesc.DateStyle = r.int32()
	tupdesc.EuroDates = r.int32()
	if res.cn.protocol2 > PG_PROTOCOL_3 {
		tupdesc.DBcharset = r.int32()
	}
	if res.cn.protocol2 >= PG_PROTOCOL_5 {
		tupdesc.EnableTime24 = r.int32()
	}

	res.dbosTupleDescriptor = tupdesc
	return
}

func (res *rows) Res_read_dbos_tuple(body readBuf, dest []driver.Value) (decodeErr error) {
	// One check per row: each field writes a Debug line that nobody reads when
	// logging is off, and the line costs a caller lookup and an allocation.
	debugOn := logEnabled(&Debug)

	// For alignment issues, the buffer is defined as Int8 array
	// as this is used for Int8s (in date-time data-types)
	var field_lf, cur_field int
	var workspace int64
	var bitmap []byte

	numFields := res.dbosTupleDescriptor.numFields

	// The dbos tuple length, then the dbos data tuple (GH #152: from the
	// message body, which the response reader read).
	reclen := int(body.int32())
	r := readBuf(body.next(reclen))

	if int(reclen) > res.dbosTupleDescriptor.maxRecordSize {
		res.dbosTupleDescriptor.maxRecordSize = int(reclen)
	}

	// bitmaplen denotes the number of bytes bitmap sent by backend. For e.g.: for select statement with
	// 9 columns, we would receive 2 bytes bitmap.

	bitmaplen := numFields / 8
	if (numFields % 8) > 0 {
		bitmaplen++
	}

	// #52: check the server values that index the record before use.
	if len(r) < 2+bitmaplen {
		malformed("DBOS tuple of %d bytes has no room for a %d-byte null bitmap", len(r), bitmaplen)
	}
	if len(dest) < numFields {
		if dest != nil {
			malformed("DBOS tuple has %d fields, the row has %d columns", numFields, len(dest))
		}
		dest = make([]driver.Value, numFields) // rows.Close discards the row
		// #946: a discarded row reaches no caller, so a decode error of
		// it must not fail rows.Close or NextResultSet.
		defer func() { decodeErr = nil }()
	}
	// #946: decode a CHAR or VARCHAR value with char_varchar_encoding.
	// The first failure is kept, and the rest of the row is still read.
	enc := res.cn.charVarcharEnc
	// #999: the first decode failure of the row is an error with SQLSTATE
	// 22021 that names the column. The rest of the row is still read.
	keepDecodeErr := func(err error) {
		if err != nil && decodeErr == nil {
			name := ""
			if field_lf < len(res.colNames) {
				name = res.colNames[field_lf]
			}
			decodeErr = newDecodeError(field_lf+1, name, err)
		}
	}
	decodeChar := func(b []byte) string {
		s, err := enc.decode(b)
		keepDecodeErr(err)
		return s
	}
	// #999: NCHAR and NVARCHAR are UTF-8 on the wire.
	decodeUTF8 := func(b []byte, typeName string) string {
		s, err := utf8String(b, typeName)
		keepDecodeErr(err)
		return s
	}
	// #1063: the JSON types have no fixed encoding (jsonenc.go).
	jsonEnc := res.cn.jsonEnc
	decodeJSON := func(b []byte, typeName string) string {
		s, err := jsonEnc.decode(b, typeName)
		keepDecodeErr(err)
		return s
	}
	for i := 0; i < numFields; i++ {
		if p := res.dbosTupleDescriptor.field_physField[i]; p < 0 || p >= bitmaplen*8 {
			malformed("DBOS field %d has physical position %d", i, p)
		}
	}

	// We ignore first 2 bytes as that denotes length of message. Then in a loop we read one byte
	// at a time and convert it to binary bitmap.

	for l := 0; l < bitmaplen; l++ {
		binary := convertDecimalToBinary(r[2+l])
		bitmap = append(binary, bitmap...)
	}

	// reversing the bitmap
	for i, j := 0, len(bitmap)-1; i < j; i, j = i+1, j-1 {
		bitmap[i], bitmap[j] = bitmap[j], bitmap[i]
	}

	// The order of fields in Select list is same as pg-tuple order (for catalog queries)
	// same as in pg-tuple-descriptor loaded into IRD in Desc_read_column_descriptions (T message)
	// Also same as in DBOS-tuple-descriptor loaded into tupdesc in here (X message)
	// But order of fields in DBOS tuples will be in different order (Y messages)
	// This mapping (to physical position in dbos-tuple) is given by 'field_physField's of tupdesc
	// Ordering of fields in Dbos-tuple:
	//	All the fixed-size fields are packed at beginning of tuple (relative ordering could also change)
	//	Size of these fields together is 'fixedFieldsSize' (used as a starting-point for var-length fields)
	//	Variable length fields will be stored with first 2 byte-lengths, in any order

	// Regarding alignment of data, if there are no data-types that are of length 12 (8+4)
	// like Interval, TIMETZ, then from the field onwards data is aligned
	// hence there is no need to copy the data to workspace and used it
	// But if any such data-types are present, that come first, alignment is lost
	// FIXME - we can optimize reading-data for above mentioned scenario

	for field_lf = 0; field_lf < numFields && cur_field < numFields; field_lf++ {

		fieldDataP := CTable_FieldAt(res.dbosTupleDescriptor, r, cur_field)

		// a bitmap with value of 1 denotes null column
		if bitmap[res.dbosTupleDescriptor.field_physField[field_lf]] == 1 && res.dbosTupleDescriptor.nullsAllowed != 0 {
			dest[field_lf] = nil
			if debugOn {
				elog.Debugf(chopPath(funName()), "field=%d, value= NULL", cur_field+1)
			}
			cur_field++
			continue
		}

		// Fldlen is byte-length of backend-datatype
		// memsize is byte-length of ODBC-datatype or internal-datatype for (Numeric/Interval)
		fldlen := CTable_i_fieldSize(res.dbosTupleDescriptor, cur_field)
		memsize := fldlen
		fldtype := CTable_i_fieldType(res.dbosTupleDescriptor, cur_field)

		switch fldtype {
		case NzTypeUnknown:
			fldtype = NzTypeVarChar
			fallthrough
		case NzTypeChar:
			fallthrough
		case NzTypeVarChar:
			fallthrough
		case NzTypeVarFixedChar:
			fallthrough
		case NzTypeGeometry:
			fallthrough
		case NzTypeVarBinary:
			memsize = memsize + 1
			break
		case NzTypeNChar:
			fallthrough
		case NzTypeNVarChar:
			fallthrough
		case NzTypeJson:
			fallthrough
		case NzTypeJsonb:
			fallthrough
		case NzTypeVector:
			fallthrough
		case NzTypeJsonpath:
			memsize *= 4
			memsize = memsize + 1 // for NULL-termination
			break
		case NzTypeDate:
			// converted to DATE struct from backend structure here itself
			memsize = 12
			break
		case NzTypeTime:
			// converted to TIME struct from backend structure here itself
			memsize = 8
			break
		case NzTypeInterval:
			// stored in backend format, but converted to string while retrieving
			memsize = 12
			break
		case NzTypeTimeTz:
			// converted to string from backend structure here itself
			memsize = 15
			break
		case NzTypeTimestamp:
			// converted to TIMESTAMP struct from backend structure here itself
			memsize = 8
			break
		case NzTypeBool:
			memsize = 1
		default:
			break
			// For all other data-types backend-format is same as ODBC-format
			// Hence fldlen == memsize
		}

		// FIXME: This memory allocation for tuples is freshly done for each batch
		// and freed before the next batch start. This is unneccessary, as we are
		// allocating MAX-size of each data-type. This should be done once-for-all-batchs
		// Hence should be moved to getDbosTupleDescriptor function
		// NOTE: With LOB support, we should be using seperate alloc-blocks for LOBs
		// and NOT allow rowset-size and cache-size to be greater than 1, as it woud not
		// be feasible to cache GBs/TBs of data; GetData should directly fetch the data
		// from the socket.

		switch fldtype {
		case NzTypeChar:
			dest[field_lf] = ""
			byteBuf := append([]byte(nil), fieldDataP.next(fldlen)...) //make a copy

			// Smart Associates fork: CHAR is LATIN9 on the wire — decode it
			// (upstream string(byteBuf) corrupted €/Š/ž/œ/Ÿ). #946: the
			// connection key char_varchar_encoding selects the decode.
			dest[field_lf] = decodeChar(byteBuf)
			if debugOn {
				elog.Debugf(chopPath(funName()), "field=%d, datatype=CHAR, value=%s, len=%d ", cur_field+1, dest[field_lf], fldlen)
			}

		case NzTypeVarFixedChar:
			// CHAR stored varying: LATIN9 on the wire, exactly like CHAR and
			// VARCHAR (see the C reference, T_VARFIXEDCHAR). This case used to
			// share the NCHAR block below and decode raw bytes -- invalid
			// UTF-8 for every non-ASCII character the CHAR/VARCHAR fix (the
			// fork's own LATIN9 change) already handles elsewhere. Pad with
			// spaces to the declared width, in bytes (LATIN9 = 1 byte/char).
			cursize := int(binary.LittleEndian.Uint16(fieldDataP)) - 2
			fieldDataP.next(2)
			byteBuf := append([]byte(nil), fieldDataP.next(cursize)...)
			decoded := decodeChar(byteBuf) // #946: char_varchar_encoding
			if fldlen > cursize {
				decoded += strings.Repeat(" ", fldlen-cursize)
			}
			dest[field_lf] = decoded
			if debugOn {
				elog.Debugf(chopPath(funName()), "field=%d, datatype=VARFIXEDCHAR, value=%s, len=%d ", cur_field+1, dest[field_lf], fldlen)
			}

		case NzTypeNChar:
			// UTF-8 on the wire. Pad to fldlen CHARACTERS (code points), not
			// bytes: one multi-byte character is one blank less.
			cursize := int(binary.LittleEndian.Uint16(fieldDataP)) - 2
			fieldDataP.next(2)
			byteBuf := append([]byte(nil), fieldDataP.next(cursize)...)
			cps := 0
			for _, bb := range byteBuf {
				if bb&0xC0 != 0x80 {
					cps++
				}
			}
			decoded := decodeUTF8(byteBuf, "NCHAR")
			// #376: measured on NPS 7.2 and 11.2, the DBOS size of NCHAR(n)
			// is n CHARACTERS, and the server strips the blanks on the wire.
			// The old fldlen/4 padded NCHAR(4) to 1 character.
			if fldlen > cps {
				decoded += strings.Repeat(" ", fldlen-cps)
			}
			dest[field_lf] = decoded
			if debugOn {
				elog.Debugf(chopPath(funName()), "field=%d, datatype=NCHAR, value=%s, len=%d ", cur_field+1, dest[field_lf], fldlen)
			}

		case NzTypeVarChar:
			// Smart Associates fork: VARCHAR is LATIN9 — split out of the
			// shared block below (which handles the UTF-8 types) so it can be
			// decoded. Upstream lumped it with NVARCHAR and did string(...),
			// corrupting €/Š/ž/œ/Ÿ.
			cursize := int(binary.LittleEndian.Uint16(fieldDataP)) - 2
			fieldDataP.next(2)
			byteBuf := append([]byte(nil), fieldDataP.next(cursize)...)
			dest[field_lf] = decodeChar(byteBuf) // #946: char_varchar_encoding
			fldlen = cursize
			if debugOn {
				elog.Debugf(chopPath(funName()), "field=%d, datatype=VARCHAR, value=%s, len=%d ", cur_field+1, dest[field_lf], fldlen)
			}

		case NzTypeNVarChar:
			// GH #428: NVARCHAR is UTF-8 text, a string, as on the text row
			// path. It shared the VARBINARY block and came back as []byte.
			cursize := int(binary.LittleEndian.Uint16(fieldDataP)) - 2
			fieldDataP.next(2)
			dest[field_lf] = decodeUTF8(fieldDataP.next(cursize), "NVARCHAR")
			fldlen = cursize
			if debugOn {
				elog.Debugf(chopPath(funName()), "field=%d, datatype=NVARCHAR, len=%d ", cur_field+1, fldlen)
			}

		case NzTypeVarBinary:
			// #374: VARBINARY is bytes. It shared the string block below, so a
			// caller got a string, and an 0xff byte became U+FFFD when the
			// caller converted it. Return a []byte copy.
			cursize := int(binary.LittleEndian.Uint16(fieldDataP)) - 2
			fieldDataP.next(2)
			dest[field_lf] = append([]byte{}, fieldDataP.next(cursize)...)
			fldlen = cursize
			if debugOn {
				elog.Debugf(chopPath(funName()), "field=%d, datatype=VARBINARY, len=%d ", cur_field+1, fldlen)
			}

		case NzTypeGeometry:
			fallthrough
		case NzTypeJson:
			fallthrough
		case NzTypeJsonb:
			fallthrough
		case NzTypeVector:
			fallthrough
		case NzTypeJsonpath:
			cursize := int(binary.LittleEndian.Uint16(fieldDataP)) - 2 //to ignore 2 bytes
			fieldDataP.next(2)                                         //ignoring 2 bytes
			dest[field_lf] = ""
			byteBuf := append([]byte(nil), fieldDataP.next(cursize)...) //make a copy

			switch fldtype {
			case NzTypeJson, NzTypeJsonb, NzTypeJsonpath:
				// #1063: UTF-8, else LATIN9, or what json_encoding forces.
				dest[field_lf] = decodeJSON(byteBuf, dataType[fldtype])
			default:
				dest[field_lf] = string(byteBuf)
			}
			fldlen = cursize
			if debugOn {
				elog.Debugf(chopPath(funName()), "field=%d, datatype=%s, value=%s, len=%d ", cur_field+1, dataType[fldtype], dest[field_lf], fldlen)
			}

		case NzTypeInt8: //int64
			byteBuf := fieldDataP.next(fldlen)
			dest[field_lf] = int64(binary.LittleEndian.Uint64(fixedField(byteBuf, 8)))
			if debugOn {
				elog.Debugf(chopPath(funName()), "field=%d, datatype=NzTypeInt8, value=%d, len=%d ", cur_field+1, dest[field_lf], fldlen)
			}

		case NzTypeInt: //int32
			byteBuf := fieldDataP.next(fldlen)
			// #374: int64 for every integer type, the database/sql
			// convention and what the text row decoder already returns.
			dest[field_lf] = int64(int32(binary.LittleEndian.Uint32(fixedField(byteBuf, 4))))
			if debugOn {
				elog.Debugf(chopPath(funName()), "field=%d, datatype=NzTypeInt(Int4), value=%d, len=%d ", cur_field+1, dest[field_lf], fldlen)
			}

		case NzTypeInt2: //int16
			byteBuf := fieldDataP.next(fldlen)
			dest[field_lf] = int64(int16(binary.LittleEndian.Uint16(fixedField(byteBuf, 2))))
			if debugOn {
				elog.Debugf(chopPath(funName()), "field=%d, datatype=NzTypeInt2, value=%d, len=%d ", cur_field+1, dest[field_lf], fldlen)
			}

		case NzTypeInt1: //int8
			byteBuf := fieldDataP.next(fldlen)
			dest[field_lf] = int64(int8(fixedField(byteBuf, 1)[0]))
			if debugOn {
				elog.Debugf(chopPath(funName()), "field=%d, datatype=NzTypeInt1, value=%d, len=%d ", cur_field+1, dest[field_lf], fldlen)
			}

		case NzTypeDouble: //double precision 64bits
			byteBuf := fieldDataP.next(fldlen)
			bits := binary.LittleEndian.Uint64(fixedField(byteBuf, 8))
			// #374: return the float64 itself. The old "%.15g" string cut
			// 17-digit values (1.7976931348623157e308 -> 1.79769313486232e+308,
			// 123456789012345.6 -> 123456789012346). doc.go promises float64,
			// and REAL already returns float32.
			dest[field_lf] = math.Float64frombits(bits)
			if debugOn {
				elog.Debugf(chopPath(funName()), "field=%d, datatype=NzTypeDouble, value=%v, len=%d ", cur_field+1, dest[field_lf], fldlen)
			}

		case NzTypeFloat: //double precision 32bits
			byteBuf := fieldDataP.next(fldlen)
			bits := binary.LittleEndian.Uint32(fixedField(byteBuf, 4))
			// GH #428: float64, as the text row path gives for FLOAT4. The
			// widening is exact, so no digit changes.
			dest[field_lf] = float64(math.Float32frombits(bits))
			if debugOn {
				elog.Debugf(chopPath(funName()), "field=%d, datatype=NzTypeFloat, value=%f, len=%d ", cur_field+1, dest[field_lf], fldlen)
			}

		case NzTypeDate:
			{
				date_value := DATE_STRUCT{
					year:  0,
					month: 0,
					day:   0,
				}
				byteBuf := fieldDataP[:fldlen]
				workspace = int64(int32(binary.LittleEndian.Uint32(fixedField(byteBuf, 4))))
				j2date((workspace + date2j(2000, 1, 1)), &date_value.year, &date_value.month, &date_value.day)
				// GH #428: a time.Time, as the text row path (parseTs) gives and
				// as ColumnTypeScanType says. Before, a table DATE was a string,
				// so Scan into time.Time failed. j2date gives the astronomical
				// year, so a BC date has year <= 0 (1 BC is year 0, 44 BC is
				// -43), exactly as ParseTimestamp gives for "0044-03-15 BC".
				dest[field_lf] = dbosTime428(date_value.year, date_value.month, date_value.day, 0, 0, 0, 0)
				if debugOn {
					elog.Debugf(chopPath(funName()), "field=%d, datatype=DATE, value=%v, len=%d ", cur_field+1, dest[field_lf], fldlen)
				}
				//fldlen = memsize
			}
			break

		case NzTypeTime:
			{
				time_value := TIME_STRUCT{
					hour:   0,
					minute: 0,
					second: 0,
				}
				workspace = int64(binary.LittleEndian.Uint64(fieldDataP[:fldlen]))
				time2struct(workspace, &time_value)
				// GH #428: a time.Time on 0000-01-01 UTC, as time.Parse gives on
				// the text row path. #374: keep the microseconds that
				// time2struct drops.
				dest[field_lf] = time.Date(0, time.January, 1, int(time_value.hour), int(time_value.minute),
					int(time_value.second), int(workspace%1000000)*1000, time.UTC)
				if debugOn {
					elog.Debugf(chopPath(funName()), "field=%d, datatype=TIME, value=%v, len=%d ", cur_field+1, dest[field_lf], fldlen)
				}
				fldlen = memsize
			}
			break

		case NzTypeInterval:

			interval := Interval{
				time:  0,
				month: 0,
			}
			interval.time = int64(binary.LittleEndian.Uint64(fieldDataP[:fldlen-4]))
			byteBuf := fieldDataP[fldlen-4 : fldlen]
			interval.month = int(int32(binary.LittleEndian.Uint32(fixedField(byteBuf, 4))))
			dest[field_lf] = IntervalToText(&interval)
			if debugOn {
				elog.Debugf(chopPath(funName()), "field=%d, datatype=INTERVAL, value=%s, len=%d ", cur_field+1, dest[field_lf], fldlen)
			}
			break

		case NzTypeTimeTz:
			timetz_value := TimeTzADT{
				time: 0,
				zone: 0,
			}

			timetz_value.time = int64(binary.LittleEndian.Uint64(fieldDataP[:fldlen-4]))
			byteBuf := fieldDataP[fldlen-4 : fldlen]
			timetz_value.zone = int(int32(binary.LittleEndian.Uint32(fixedField(byteBuf, 4))))
			/*** convert to TIME_STRUCT ***/
			// GH #428: a time.Time on 0000-01-01 in a fixed zone, as the text
			// row path gives. NPS stores the zone in seconds WEST of UTC, so
			// the Go offset is -zone.
			dest[field_lf] = time.Date(0, time.January, 1, 0, 0, 0, 0,
				time.FixedZone("", -timetz_value.zone)).Add(time.Duration(timetz_value.time) * time.Microsecond)
			if debugOn {
				elog.Debugf(chopPath(funName()), "field=%d, datatype=TIMETZ, value=%v, len=%d ", cur_field+1, dest[field_lf], fldlen)
			}
			break

		case NzTypeTimestamp:
			{
				timestamp_value := TIMESTAMP_STRUCT{
					year:     0,
					month:    0,
					day:      0,
					hour:     0,
					minute:   0,
					second:   0,
					fraction: 0,
				}
				if fldlen == 8 {
					workspace = int64(binary.LittleEndian.Uint64(fieldDataP[:fldlen]))
				} else if fldlen == 4 {
					workspace = int64(binary.LittleEndian.Uint32(fieldDataP[:fldlen]))
				}

				if fldlen == 8 {
					timestamp2struct(workspace, &timestamp_value)
				} else if fldlen == 4 {
					//could not find any case for the same and hence not implemented yet
					//abstime2struct(workspace, &timestamp_value)
				}
				// fraction is NANOseconds (timestamp2struct multiplies the wire's
				// microseconds by 1000 for ODBC). %02d neither rescaled nor
				// zero-padded it, so 12:00:00.000123 rendered as .123000 -- off by
				// 1000x for any fraction with leading zeros. Render microseconds
				// %06d with trailing zeros trimmed, exactly like the C reference
				// (fmt_time_us) and the Rust/JDBC/.NET ports.
				// GH #428: a time.Time, as the text row path gives (see DATE).
				// fraction is in nanoseconds (timestamp2struct multiplies the
				// wire microseconds by 1000).
				dest[field_lf] = dbosTime428(timestamp_value.year, timestamp_value.month, timestamp_value.day,
					timestamp_value.hour, timestamp_value.minute, timestamp_value.second, timestamp_value.fraction)
				fldlen = memsize
				if debugOn {
					elog.Debugf(chopPath(funName()), "field=%d, datatype=TIMESTAMP, value=%v, len=%d ", cur_field+1, dest[field_lf], fldlen)
				}
			}
			break

		case NzTypeNumeric:
			var buffer NumericVar
			var num_parts int
			tupdesc := res.dbosTupleDescriptor
			prec := CTable_i_fieldPrecision(tupdesc, cur_field)
			scale := CTable_i_fieldScale(tupdesc, cur_field)
			count := CTable_i_fieldNumericDigit32Count(tupdesc, cur_field)
			if prec <= 9 {
				num_parts = 1
			} else if prec <= 18 {
				num_parts = 2
			} else {
				num_parts = 4
			}

			var dataBuffer = make([]TNumericDigit, num_parts)

			if NDIGIT_INT64 {
				for i := 0; i < num_parts; i++ {
					dataBuffer[i] = TNumericDigit(TNumericDigit(binary.LittleEndian.Uint64(fieldDataP)))
					fieldDataP.next(8)
				}
			} else {
				for i := 0; i < num_parts; i++ {
					dataBuffer[i] = TNumericDigit(binary.LittleEndian.Uint32(fieldDataP))
					fieldDataP.next(4)
				}
			}

			GOLANG_numeric_load_var(&buffer, dataBuffer, prec, scale, count)
			nValStr := get_str_from_var(&buffer, buffer.rscale)
			dest[field_lf] = nValStr
			fldlen = len(nValStr)
			if debugOn {
				elog.Debugf(chopPath(funName()), "field=%d, datatype=NzTypeNumeric, value=%s, len=%d ", cur_field+1, dest[field_lf], fldlen)
			}
			break

		case NzTypeBool:
			// #374: a Go bool, as the text row decoder gives. The raw byte
			// (uint8 1/0) read as a number in a Scan into interface{}.
			dest[field_lf] = fieldDataP.byte() != 0
			if debugOn {
				elog.Debugf(chopPath(funName()), "field=%d, datatype=BOOL, value=%v, len=%d ", cur_field+1, dest[field_lf], fldlen)
			}
		}
		cur_field++
	}
	return decodeErr
}

// Conn_processAuthResponse reads the server messages after the password
// until ReadyForQuery. Every read error ends the loop: the connection is
// marked bad and the error goes to the caller (#49). Before #49 an EOF here
// made the loop spin forever, and so did an unexpected message type.
func (cn *conn) Conn_processAuthResponse() (status bool, err error) {
	fail := func(e error) (bool, error) {
		cn.bad = true
		return false, elog.Fatalf(chopPath(funName()), "authentication: %v", e)
	}
	for {
		t, err := cn.recvSingleByte()
		if err != nil {
			return fail(err)
		}
		elog.Debugf(chopPath(funName()), "Backend response  %c \n", t)
		if t != 'R' && t != 'N' && t != 'E' {
			if _, err := cn.recv_n_bytes(8); err != nil { // do not use this just ignore
				return fail(err)
			}
		}
		switch t {
		case 'R':
			x, err := cn.recv_n_bytes(4)
			if err != nil {
				return fail(err)
			}
			areq := x.int32()
			elog.Debugf(chopPath(funName()), "Backend response  %d \n", areq)

		case 'K':
			x, err := cn.recv_n_bytes(8)
			if err != nil {
				return fail(err)
			}
			// #182: keep the BackendKeyData (int32 pid, int32 key) for the
			// cancel request. Before, it was read and dropped, so a cancel
			// went out with zero keys and never stopped a query. The key
			// is not logged: with the pid it can cancel this session.
			cn.processID = x.int32()
			cn.secretKey = x.int32()
			cn.haveCancelKey = true
			elog.Debugf(chopPath(funName()), "Backend response PID  %d \n", cn.processID)

		case 'Z':
			elog.Debugln(chopPath(funName()), "Authentication Successful")
			return true, nil

		case 'E':
			// The server sends a short text and closes the session, so a read
			// error after part of the text is expected: report the text.
			// #273: the text has three forms (bare, framed, length only).
			errorString, rerr := cn.recvHandshakeError(nil)
			if errorString == "" && rerr != nil {
				return fail(rerr)
			}
			if errorString == "" {
				errorString = "the server refused the login and sent no text"
			}
			cn.bad = true
			elog.Fatalf(chopPath(funName()), "%s", errorString)
			return false, errors.New(errorString)

		case 'N':
			if _, err := cn.recv_n_bytes(4); err != nil { // ignore first 4 bytes
				return fail(err)
			}
			x, err := cn.recv_n_bytes(4)
			if err != nil {
				return fail(err)
			}
			len := x.int32()
			elog.Debugf(chopPath(funName()), "Backend message(Notice) length %d\n", len)
			responseBuf, err := cn.recv_n_bytes(len)
			if err != nil {
				return fail(err)
			}
			elog.Infof(chopPath(funName()), "Message(Notice) received %s\n", responseBuf.string())

		default:
			return fail(fmt.Errorf("unexpected response: %q", t))
		}
	}
}

func isJWT(token string) bool {
	_, _, err := new(jwt.Parser).ParseUnverified(token, jwt.MapClaims{})
	if err != nil {
		return false
	}
	return true
}

func (cn *conn) Conn_authenticate(o values) (status bool, err error) {

	var x readBuf
	t, err := cn.recvSingleByte() //Expecting 'R'
	if err == nil && t == 'N' {
		t, err = cn.recvSingleByte() //Expecting 'R'
	}
	if err != nil {
		cn.bad = true
		return false, err
	}
	elog.Debugf(chopPath(funName()), "Backend response  %c\n", t)

	if t != 'R' {
		cn.bad = true
		// #273: the error text has three forms: bare, framed (a wrong
		// database name) and length only. For any other byte the bytes read
		// still show the text, if there is one.
		var first []byte
		if t != 'E' {
			first = []byte{t}
		}
		errMsg, rerr := cn.recvHandshakeError(first)
		if errMsg == "" && rerr != nil {
			return false, rerr
		}
		if errMsg == "" {
			errMsg = "the server refused the login and sent no text"
		}
		return false, errors.New(errMsg)
	}

	if x, err = cn.recv_n_bytes(4); err != nil { //type of password
		cn.bad = true
		return false, err
	}

	res := true
	code := x.int32()
	// #979: with kerberos=true, Kerberos is required. A password code is a
	// downgrade: refuse it before the password or its digest goes out. A
	// bare AUTH_OK proves nothing about the server: any peer can send it.
	if kerberosRequested(o) {
		switch code {
		case AUTH_REQ_OK:
			cn.bad = true
			return false, elog.Fatalf(chopPath(funName()), "kerberos=true was requested, but the server sent AUTH_OK with no Kerberos exchange; the server is not authenticated, so the driver refuses the connection")
		case AUTH_REQ_PASSWORD, AUTH_REQ_CRYPT, AUTH_REQ_MD5, AUTH_REQ_SHA256:
			cn.bad = true
			return false, elog.Fatalf(chopPath(funName()), "kerberos=true was requested, but the server asks for a password (authentication code %d); this user does not use Kerberos on the server. The driver sent no password", code)
		}
	}
	switch code {
	case AUTH_REQ_OK:
		// OK
		//return result as true
		break
	case AUTH_REQ_PASSWORD: //plaintext password
		elog.Debugln(chopPath(funName()), "Password type PLAIN")
		w := cn.writeBuf('p')
		w.string(o["password"])
		// Never log the password, at any level: DEBUG previously wrote the
		// cleartext credential into a world-readable log file in the CWD.
		elog.Debugf(chopPath(funName()), "Password  (redacted)\n")
		err = cn.sendSecret(w)
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return false, err
		}

		res, err = cn.Conn_processAuthResponse()
		break

	case AUTH_REQ_MD5: //md5
		elog.Debugln(chopPath(funName()), "Password type MD5")
		// #273: "salt, err :=" made a new err in this case, so the error of
		// Conn_processAuthResponse below went to it and was lost: the caller
		// saw "connection setup failed at authentication" with no reason.
		var salt readBuf
		if salt, err = cn.recv_n_bytes(2); err != nil { //salt value
			cn.bad = true
			return false, err
		}
		saltStr := string(salt)
		w := cn.writeBuf('p')

		digest := md5.New()
		digest.Write([]byte(saltStr))
		digest.Write([]byte(o["password"]))
		md5Sum := digest.Sum(nil) //md5 sum in byte form (16)

		sEnc := b64.StdEncoding.EncodeToString(md5Sum) //Base 64 bit encoding (24 bytes)
		sFinal := strings.TrimRight(sEnc, "=")         //remove trailing '=' characters

		w.string(sFinal)
		err = cn.sendSecret(w) //send md5 encoded hash
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return false, err
		}

		res, err = cn.Conn_processAuthResponse() //process server response

	case AUTH_REQ_SHA256:
		elog.Debugln(chopPath(funName()), "Password type SHA256")
		// #273: "salt, err :=" made a new err in this case, so the error of
		// Conn_processAuthResponse below went to it and was lost: the caller
		// saw "connection setup failed at authentication" with no reason.
		var salt readBuf
		if salt, err = cn.recv_n_bytes(2); err != nil { //salt value
			cn.bad = true
			return false, err
		}
		saltStr := string(salt)
		w := cn.writeBuf('p')
		sFinal := ""
		const MinJWTTokenLen = 128 //Minimum length of the JWT token

		if len(o["password"]) > MinJWTTokenLen && isJWT(o["password"]) {
			sFinal = o["password"]
			elog.Debugln(chopPath(funName()), "Password is a JWT token")
		} else {
			digest := sha256.New()
			digest.Write([]byte(saltStr))
			digest.Write([]byte(o["password"]))
			sha256Sum := digest.Sum(nil)

			sEnc := b64.StdEncoding.EncodeToString(sha256Sum) //Base 64 bit encoding (24 bytes)
			sFinal = strings.TrimRight(sEnc, "=")             //remove trailing '=' characters
		}

		w.string(sFinal)
		err = cn.sendSecret(w) //send md5 encoded hash
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return false, err
		}
		res, err = cn.Conn_processAuthResponse() //process server response

	case AUTH_REQ_KRB5, AUTH_REQ_GSS:
		// #531, #786: NPS asks for Kerberos for a Kerberos user, and also
		// for a user that does not exist, so the text names both causes.
		// #979: Kerberos is opt in. A caller who gave a password must not
		// get a Kerberos login in silence.
		if !kerberosRequested(o) {
			err = elog.Fatalf(chopPath(funName()), "the server asks for Kerberos login for this user (authentication code %d). "+
				"NPS sends this code also when the user name does not exist: check the user name, "+
				"or connect with kerberos=true to use Kerberos", code)
			res = false
			break
		}
		if err = cn.krbLogin(o, code); err != nil {
			cn.bad = true
			res = false
			break
		}
		res, err = cn.Conn_processAuthResponse()
	case AUTH_REQ_KRB4:
		err = elog.Fatalf(chopPath(funName()), "the server asks for Kerberos 4 login (authentication code 1), which no smartwire driver supports")
		res = false
	default:
		err = elog.Fatalf(chopPath(funName()), "unsupported authentication method (code %d) requested by the server", code)
		res = false
	}
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return res, err
	}
	return res, nil
}

func (cn *conn) Conn_send_database(o values) (bool, error) {

	message := HSV2Msg{
		opcode:  HSV2_DB,
		payload: o["dbname"],
	}
	elog.Debugln(chopPath(funName()), "Database name ", message.payload)
	b := cn.writeBuf(0)

	b.int16(message.opcode)
	b.string(message.payload)
	err := cn.send(b)
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return false, err
	}

	beresp, _ := cn.recvSingleByte()
	elog.Debugf(chopPath(funName()), "Backend response %c \n", beresp)
	switch beresp {
	case 'N':
		return true, nil
	case 'E':
		return false, elog.Fatalf(chopPath(funName()), "ERROR_AUTHOR_BAD")
	default:
		return false, elog.Fatalf(chopPath(funName()), "Unknown response: %d", beresp)

	}
}

// tlsVerificationRequested reports whether the caller asked for certificate
// verification. A pre-TLS 'N' reply must then be fatal.
func tlsVerificationRequested(o values) bool {
	switch o["sslmode"] {
	case "verify-ca", "verify-full":
		return true
	}
	return o["sslrootcert"] != ""
}

/*
Cases which will fail:
Client-> Preferred secured; Server-> Only Unsecured
Client-> Preferred Unsecured; Server-> Only Secured
All other cases of client and server combination will be taken care of.
No fall back options for preferred cases.
*/
func (cn *conn) Conn_secure_session() (bool, error) {
	if _, err := requireForwardSecrecy(cn.opts); err != nil {
		return false, err
	}

	var upgrade func(conn net.Conn) (net.Conn, error)
	var err error
	message := HSV2Msg{
		opcode:  0,
		payload: "",
	}

	information := HSV2_SSL_NEGOTIATE

	for information != 0 {
		b := cn.writeBuf(0)
		switch information {
		case HSV2_SSL_NEGOTIATE:
			/* SecurityLevel meaning
			 * ---------------------------------------
			 *      0	Preferred Unsecured session
			 *      1	Only Unsecured session
			 *      2	Preferred Secured session
			 *      3	Only Secured session
			 */
			// #134 AMENDMENT 2 and #226: require_forward_secrecy and an
			// sslmode that demands TLS turn "prefer unsecured" (0, the
			// default) into "prefer secured" (2). With level 0 the server
			// answered 'N' and sslmode=require gave a cleartext session.
			// Level 1 with such a setting was refused before the dial.
			level := requestedSecurityLevel(cn.opts)
			message = HSV2Msg{
				opcode:  information,
				payload: level,
			}

		case HSV2_SSL_CONNECT:
			message = HSV2Msg{
				opcode: information,
			}
		}
		currSecLevel, _ := strconv.Atoi(message.payload)
		b.int16(message.opcode)
		b.int32(currSecLevel)
		elog.Debugln(chopPath(funName()), "Connection security ", message.opcode, message.payload)

		err = cn.send(b)
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return false, err
		}
		if information == HSV2_SSL_CONNECT {
			// Upgrade into a TEMPORARY, never straight into cn.c. On failure
			// upgrade() returns (nil, err), so the original code replaced the
			// live connection with nil, then fell through to recvSingleByte()
			// and dereferenced it: a TLS verification failure SEGFAULTED the
			// caller's process instead of returning an error. Reproduced with
			// sslmode=verify-ca and a deliberately wrong sslrootcert.
			upgraded, uerr := upgrade(cn.c)
			if uerr != nil {
				// #179: a protocol-version failure names its own fix.
				if hint := tlsVersionHint(uerr); hint != "" {
					return false, fmterrorf("TLS upgrade failed: %v%s", uerr, hint)
				}
				// And the failure must be RETURNED, not logged at debug and
				// discarded. A certificate that does not verify is the whole
				// point of asking for verification; swallowing it here left the
				// caller with a crash in place of a diagnosis.
				return false, fmterrorf(
					"TLS upgrade failed: %v. With sslmode=verify-ca or verify-full the "+
						"server certificate must be validated against sslrootcert; appliances "+
						"ship certificates that no system trust store contains, and a stock "+
						"one is long expired and has no subjectAltName, so point sslrootcert "+
						"at the appliance certificate (copy it from "+
						"<data-dir>/security/server-cert.pem) or use sslmode=require to "+
						"encrypt without verifying", uerr)
			}
			cn.c = upgraded
			// #134: read the negotiated protocol and cipher before any
			// authentication message, and refuse or warn on a session with
			// no forward secrecy.
			if err := cn.checkForwardSecrecy(); err != nil {
				_ = cn.c.Close()
				return false, err
			}
			elog.Debugf(chopPath(funName()), "Secured Connect Success")
			information = 0 //if upgrade success come out of the loop
		}

		if information != 0 {
			beresp, _ := cn.recvSingleByte()
			elog.Debugf(chopPath(funName()), "Backend response %c ", beresp)
			switch beresp {
			case 'S':
				elog.Debugln(chopPath(funName()), "Attempting Secured session")
				/* The backend sends 'S' only in 3 cases
				 * - Client requests strict SSL and backend supports it.
				 * - Client requests preffered SSL and backend supports it.
				 * - Client requests preffered non-SSL, but backend supports
				 *   only secured sessions.
				 */
				upgrade, err = ssl(cn.opts)
				if err == nil {
					information = HSV2_SSL_CONNECT

				} else {
					return false, elog.Fatalf(chopPath(funName()), "%s", err.Error())
					/* We failed to initialize SSL_context*/
				}
			case 'N':
				// The negotiation answer arrives in CLEARTEXT, before any TLS
				// exists, so an on-path attacker can flip 'S' to 'N' and strip
				// the encryption the caller demanded. securityLevel 3 means
				// "only secured session": accepting 'N' under it silently
				// voided the one guarantee the option makes -- including when
				// sslmode requested certificate verification, which then never
				// ran. Fail closed instead.
				// Review of PR #272: B1 (read the trimmed value) and N7
				// (close the socket on each refusal; no statement runs yet).
				if secLevel, _ := strconv.Atoi(securityLevelOf(cn.opts)); secLevel >= 3 {
					_ = cn.c.Close()
					return false, fmterrorf(
						"server (or an on-path attacker) refused TLS ('N') but " +
							"securityLevel=3 requires a secured session; refusing to " +
							"continue in cleartext")
				}
				// The same holds when the caller asked for verification:
				// sslmode=verify-ca or verify-full, or a root certificate.
				if tlsVerificationRequested(cn.opts) {
					_ = cn.c.Close()
					return false, fmterrorf(
						"server (or an on-path attacker) refused TLS ('N') but " +
							"certificate verification was requested (sslmode " +
							"verify-ca or verify-full, or sslrootcert); refusing to " +
							"continue in cleartext")
				}
				// #134 amendment: require_forward_secrecy demands TLS.
				if req, _ := requireForwardSecrecy(cn.opts); req {
					_ = cn.c.Close()
					return false, errForwardSecrecyNeedsTLS()
				}
				// #226: sslmode=require demands TLS too. No statement runs
				// yet, so the socket closes at once (no #188 cancel needed).
				if tlsDemanded(cn.opts) {
					_ = cn.c.Close()
					return false, fmterrorf(
						"server (or an on-path attacker) refused TLS ('N') but " +
							"sslmode=require requests an encrypted session; refusing to " +
							"continue in cleartext")
				}
				if information == HSV2_SSL_NEGOTIATE {
					elog.Infoln(chopPath(funName()), "Attempting Unsecured session")
				}
				information = 0
			case 'E':
				return false, elog.Fatalf(chopPath(funName()), "ERROR_CONN_FAIL")
			default:
				return false, elog.Fatalf(chopPath(funName()), "Unknown response: %c", beresp)
			}
		}
	}
	return true, nil
}

func (cn *conn) Conn_set_next_dataprotocol() bool {

	switch cn.protocol2 {
	case 0: // Latest-data-protocol to be tried first
		cn.protocol1 = PG_PROTOCOL_3
		cn.protocol2 = PG_PROTOCOL_5
		break

	case PG_PROTOCOL_5:
		cn.protocol1 = PG_PROTOCOL_3
		cn.protocol2 = PG_PROTOCOL_4
		break

	case PG_PROTOCOL_4:
		cn.protocol1 = PG_PROTOCOL_3
		cn.protocol2 = PG_PROTOCOL_3
		break
	}
	elog.Debugln(chopPath(funName()), "Connection protocol set to ", cn.protocol1, cn.protocol2)
	return true
}

func (cn *conn) Conn_send_handshake_version2(o values) (status bool, err error) {

	message := HSV2Msg{
		opcode:  0,
		payload: "",
	}
	information := HSV2_USER
	b := cn.writeBuf(0)

	for information != 0 {
		b = cn.writeBuf(0)
		switch information {
		case HSV2_USER: /* Username */
			message = HSV2Msg{
				opcode:  information,
				payload: o["user"],
			}

			b.int16(message.opcode)
			b.string(message.payload)
			elog.Debugln(chopPath(funName()), "Username ", message.payload)
			information = HSV2_PROTOCOL
			break

		case HSV2_PROTOCOL: /* Postgre data protocol */
			message = HSV2Msg{
				opcode: information,
			}

			b.int16(message.opcode)
			b.int16(cn.protocol1)
			b.int16(cn.protocol2)
			elog.Debugln(chopPath(funName()), "Postgres data protocol ", cn.protocol1, cn.protocol2)
			information = HSV2_REMOTE_PID
			break

		case HSV2_REMOTE_PID: /* Remote PID */
			message = HSV2Msg{
				opcode:  information,
				payload: strconv.Itoa(os.Getpid()),
			}
			b.int16(message.opcode)
			typ, _ := strconv.Atoi(message.payload)
			b.int32(typ)
			elog.Debugln(chopPath(funName()), "Remote PID ", message.payload)
			information = HSV2_CLIENT_TYPE
			break

		case HSV2_CLIENT_TYPE: /* ODBC (2) by default, see AnnouncedClientType */

			message = HSV2Msg{
				opcode:  information,
				payload: strconv.Itoa(cn.announcedClientType),
			}

			b.int16(message.opcode)
			typ, _ := strconv.Atoi(message.payload)
			b.int16(typ)
			elog.Debugln(chopPath(funName()), "Golang client ", message.payload)
			if cn.hsVersion == CP_VERSION_5 {
				information = HSV2_64BIT_VARLENA_ENABLED
			} else {
				information = HSV2_CLIENT_DONE
			}
			break

		case HSV2_64BIT_VARLENA_ENABLED:
			message = HSV2Msg{
				opcode:  information,
				payload: strconv.Itoa(IPS_CLIENT),
			}
			b.int16(message.opcode)
			typ, _ := strconv.Atoi(message.payload)
			b.int16(typ)
			elog.Debugln(chopPath(funName()), "IPS client ", message.payload)
			information = HSV2_CLIENT_DONE
			break

		case HSV2_CLIENT_DONE: /* Finished sending the information */
			message = HSV2Msg{
				opcode: information,
			}

			b = cn.writeBuf(0)
			b.int16(message.opcode)
			b.string(message.payload)
			elog.Debugln(chopPath(funName()), "Finishing sending information")
			information = 0
			break
		}

		err = cn.send(b)
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return false, err
		}
		if information != 0 {
			beresp, _ := cn.recvSingleByte()
			elog.Debugf(chopPath(funName()), "Backend response %c \n", beresp)
			switch beresp {
			case 'N':
				break
			case 'E':
				return false, elog.Fatalf(chopPath(funName()), "ERROR_CONN_FAIL")
			default:
				return false, elog.Fatalf(chopPath(funName()), "Unknown response: %d", beresp)
			}
		}
	}
	return true, nil
}

func (cn *conn) Conn_send_handshake_version4(o values) (status bool, err error) {

	message := HSV2Msg{
		opcode:  0,
		payload: "",
	}
	information := HSV2_USER
	b := cn.writeBuf(0)

	for information != 0 {
		b = cn.writeBuf(0)
		switch information {
		case HSV2_USER: /* Username */
			message = HSV2Msg{
				opcode:  information,
				payload: o["user"],
			}

			b.int16(message.opcode)
			b.string(message.payload)
			elog.Debugln(chopPath(funName()), "Username ", message.payload)
			information = HSV2_APPNAME
			break

		case HSV2_APPNAME: /* App name */
			message = HSV2Msg{
				opcode:  information,
				payload: cn.guardium_applName,
			}
			b.int16(message.opcode)
			b.string(message.payload)
			elog.Debugln(chopPath(funName()), "Appname ", message.payload)
			information = HSV2_CLIENT_OS
			break

		case HSV2_CLIENT_OS: /* OS name */
			message = HSV2Msg{
				opcode:  information,
				payload: cn.guardium_clientOS,
			}
			b.int16(message.opcode)
			b.string(message.payload)
			elog.Debugln(chopPath(funName()), "OS name ", message.payload)
			information = HSV2_CLIENT_HOST_NAME
			break

		case HSV2_CLIENT_HOST_NAME: /* Client Host name */
			message = HSV2Msg{
				opcode:  information,
				payload: cn.guardium_clientHostName,
			}
			b.int16(message.opcode)
			b.string(message.payload)
			elog.Debugln(chopPath(funName()), "Client hostname ", message.payload)
			information = HSV2_CLIENT_OS_USER
			break

		case HSV2_CLIENT_OS_USER: /* client OS User name */
			message = HSV2Msg{
				opcode:  information,
				payload: cn.guardium_clientOSUser,
			}
			b.int16(message.opcode)
			b.string(message.payload)
			elog.Debugln(chopPath(funName()), "ClientOS user ", message.payload)
			information = HSV2_PROTOCOL
			break

		case HSV2_PROTOCOL: /* Postgre data protocol */
			message = HSV2Msg{
				opcode: information,
			}

			b.int16(message.opcode)
			b.int16(cn.protocol1)
			b.int16(cn.protocol2)
			elog.Debugln(chopPath(funName()), "Postgres data protocol ", cn.protocol1, cn.protocol2)
			information = HSV2_REMOTE_PID
			break

		case HSV2_REMOTE_PID: /* Remote PID */
			message = HSV2Msg{
				opcode:  information,
				payload: strconv.Itoa(os.Getpid()),
			}
			b.int16(message.opcode)
			typ, _ := strconv.Atoi(message.payload)
			b.int32(typ)
			elog.Debugln(chopPath(funName()), "Remote PID ", message.payload)
			information = HSV2_CLIENT_TYPE
			break

		case HSV2_CLIENT_TYPE: /* ODBC (2) by default, see AnnouncedClientType */

			message = HSV2Msg{
				opcode:  information,
				payload: strconv.Itoa(cn.announcedClientType),
			}

			b.int16(message.opcode)
			typ, _ := strconv.Atoi(message.payload)
			b.int16(typ)
			elog.Debugln(chopPath(funName()), "Golang client ", message.payload)
			if cn.hsVersion == CP_VERSION_6 {
				information = HSV2_64BIT_VARLENA_ENABLED
			} else {
				information = HSV2_CLIENT_DONE
			}
			break

		case HSV2_64BIT_VARLENA_ENABLED:
			message = HSV2Msg{
				opcode:  information,
				payload: strconv.Itoa(IPS_CLIENT),
			}
			b.int16(message.opcode)
			typ, _ := strconv.Atoi(message.payload)
			b.int16(typ)
			elog.Debugln(chopPath(funName()), "IPS client ", message.payload)
			information = HSV2_CLIENT_DONE
			break

		case HSV2_CLIENT_DONE: /* Finished sending the information */
			message = HSV2Msg{
				opcode: information,
			}

			b = cn.writeBuf(0)
			b.int16(message.opcode)
			b.string(message.payload)
			elog.Debugln(chopPath(funName()), "Finishing sending information")
			information = 0
			break
		}

		err = cn.send(b)
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return false, err
		}
		if information != 0 {
			beresp, _ := cn.recvSingleByte()
			elog.Debugf(chopPath(funName()), "Backend response %c \n", beresp)
			switch beresp {
			case 'N':
				break
			case 'E':
				return false, elog.Fatalf(chopPath(funName()), "ERROR_CONN_FAIL")
			default:
				return false, elog.Fatalf(chopPath(funName()), "Unknown response: %d", beresp)
			}
		}
	}
	return true, nil
}

func (cn *conn) auth(r *readBuf, o values) (err error) {

	switch code := r.int32(); code {
	case 0:
		// OK
	case 3:
		w := cn.writeBuf('p')
		w.string(o["password"])
		err = cn.sendSecret(w)
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return err
		}

		t, r, err := cn.recv()
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return err
		}

		if t != 'R' {
			return elog.Fatalf(chopPath(funName()), "unexpected password response: %q", t)
		}

		if r.int32() != 0 {
			return elog.Fatalf(chopPath(funName()), "unexpected authentication response: %q", t)
		}
	case 5:
		s := string(r.next(4))
		w := cn.writeBuf('p')
		w.string("md5" + md5s(md5s(o["password"]+o["user"])+s))
		err = cn.sendSecret(w)
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return err
		}
		t, r, err := cn.recv()
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return err
		}

		if t != 'R' {
			return elog.Fatalf(chopPath(funName()), "unexpected password response: %q", t)
		}

		if r.int32() != 0 {
			return elog.Fatalf(chopPath(funName()), "unexpected authentication response: %q", t)
		}
	default:
		return elog.Fatalf(chopPath(funName()), "unknown authentication response: %d", code)
	}
	return nil
}

type format int

const formatText format = 0
const formatBinary format = 1

// One result-column format code with the value 1 (i.e. all binary).
var colFmtDataAllBinary = []byte{0, 1, 0, 1}

// No result-column format codes (i.e. all text).
var colFmtDataAllText = []byte{0, 0}

type stmt struct {
	cn   *conn
	name string
	rowsHeader
	colFmtData []byte
	paramTyps  []oid.Oid
	closed     bool
	query      string
}

func (st *stmt) Close() (err error) {

	if st.closed {
		return nil
	}
	if st.cn.bad {
		return driver.ErrBadConn
	}
	defer st.cn.errRecover(&err)

	st.closed = true

	return nil
}

func (st *stmt) Query(v []driver.Value) (r driver.Rows, err error) {
	if st.cn.bad {
		return nil, driver.ErrBadConn
	}
	if err := st.cn.refuseTxControl(st.query); err != nil { // port rule 10
		return nil, err
	}
	defer st.cn.errRecover(&err)
	r, err = st.execQuery(v)
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return r, err
	}
	return r, nil
}

func (st *stmt) Exec(v []driver.Value) (res driver.Result, err error) {
	if st.cn.bad {
		return nil, driver.ErrBadConn
	}
	if err := st.cn.refuseTxControl(st.query); err != nil { // port rule 10
		return nil, err
	}
	defer st.cn.errRecover(&err)

	res, _, err = st.exec(v)
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return res, err
	}
	return res, nil
}

// nzInterpolate substitutes each '?' placeholder in query with the
// corresponding arg, rendered as a safe SQL literal. Smart Associates fork:
// the upstream code did fmt.Sprintf("'%s'", arg) with NO escaping, so a
// value containing a single quote (e.g. "O'Brien") produced broken SQL and
// was a textbook SQL-injection vector; it also could not handle nil, bool
// or time.Time ("unknown type of parameter"). Now single quotes are doubled
// (Netezza treats backslash literally in string literals — verified against
// NPS 7.2 and 11.2 — so only the quote needs doubling), and nil/bool/time
// are rendered correctly.
func nzInterpolate(query string, arg []driver.Value) (string, error) {
	if len(arg) >= 65536 {
		return "", fmt.Errorf("got %d parameters but Netezza only supports 65535 parameters", len(arg))
	}
	renderArg := func(a driver.Value) (string, error) {
		switch v := a.(type) {
		case nil:
			return "NULL", nil
		case bool:
			if v {
				return "true", nil
			}
			return "false", nil
		case int, int8, int16, int32, int64, uint, uint8, uint16, uint32, uint64:
			return fmt.Sprintf(" %d", v), nil
		case []byte:
			// Hex-encode. The old %s printed the RAW bytes inside X'...':
			// any non-hex-text payload was invalid SQL, and a 0x27 byte
			// closed the literal early -- injection-shaped.
			return fmt.Sprintf("X'%x'", v), nil
		case float32, float64:
			// (#93) NaN and infinity have no SQL literal: %v gives NaN,
			// +Inf and -Inf, which the server reads as identifiers.
			f, _ := v.(float64)
			if f32, ok := v.(float32); ok {
				f = float64(f32)
			}
			if math.IsNaN(f) || math.IsInf(f, 0) {
				return "", fmt.Errorf("parameter value %v is not a finite number; NaN and infinity have no SQL literal", v)
			}
			// (#677) NPS reads a bare number as NUMERIC first. A double with 17
			// digits and a large or small exponent (1.2345678901234567e+38,
			// MaxFloat64, SmallestNonzeroNormal) then fails with "make_const:
			// numeric value out of range". The cast sends the shortest
			// round-trip text to the float8 input, which reads it back bit for
			// bit. JDBC does the same (#268/#358). A float32 goes as its exact
			// double value, which a REAL column stores unchanged.
			return " CAST('" + strconv.FormatFloat(f, 'g', -1, 64) + "' AS DOUBLE PRECISION)", nil
		case time.Time:
			return "'" + v.Format("2006-01-02 15:04:05.999999-07") + "'", nil
		case string:
			// GH #4. The simple-query wire message is the SQL text plus a
			// single trailing NUL, so the appliance reads the statement as a C
			// string: a NUL inside a parameter TRUNCATES the query there, and
			// the server executes a prefix of what we built -- silently
			// dropping any trailing predicate. Refuse it; a NUL has no
			// representation in a Netezza string literal to escape it into.
			if strings.ContainsRune(v, 0) {
				return "", fmt.Errorf("parameter value contains a NUL byte, which would truncate the query on the wire")
			}
			return "'" + strings.ReplaceAll(v, "'", "''") + "'", nil
		default:
			return "", fmt.Errorf("unknown type of parameter: %T", a)
		}
	}
	// One left-to-right pass (GH #80): scanSQLPlaceholders skips '...'
	// literals, "..." identifiers, -- and block comments the way the server
	// lexer does, so a '?' counts only outside all of them, and substituted
	// values are never re-scanned. (The older strings.Replace loop let a
	// bound value containing '?' swallow the next placeholder.)
	var out strings.Builder
	next := 0
	seg := 0
	err := scanSQLPlaceholders(query, func(i int) error {
		if next >= len(arg) {
			return fmt.Errorf("statement has more ? placeholders than the %d parameters supplied", len(arg))
		}
		str, err := renderArg(arg[next])
		if err != nil {
			return err
		}
		next++
		out.WriteString(query[seg:i])
		out.WriteString(str)
		seg = i + 1
		return nil
	})
	if err != nil {
		return "", err
	}
	out.WriteString(query[seg:])
	if next != len(arg) {
		return "", fmt.Errorf("got %d parameters but the statement has %d ? placeholders", len(arg), next)
	}
	return out.String(), nil
}

// scanSQLPlaceholders calls fn with the byte offset of each '?' placeholder
// in query. It skips '...' literals and "..." identifiers (a doubled quote
// is an escape), -- comments to end of line and block comments
// (GH #80). An unterminated literal, identifier or block comment is an
// error: a guess there is how a bound value becomes SQL.
func scanSQLPlaceholders(query string, fn func(i int) error) error {
	return scanSQLOutside(query, '?', fn)
}

// scanSQLOutside calls fn with the byte offset of each byte want that is
// outside all literals, quoted identifiers and comments. ExecBatch (#979)
// uses it to find a ';' with the same lexer as the placeholder scan.
func scanSQLOutside(query string, want byte, fn func(i int) error) error {
	n := len(query)
	for i := 0; i < n; {
		ch := query[i]
		switch {
		case ch == '\'' || ch == '"':
			i++
			for {
				if i >= n {
					if ch == '\'' {
						return fmt.Errorf("unterminated string literal in SQL text")
					}
					return fmt.Errorf("unterminated quoted identifier in SQL text")
				}
				if query[i] == ch {
					i++
					if i < n && query[i] == ch {
						i++
						continue
					}
					break
				}
				i++
			}
		case ch == '-' && i+1 < n && query[i+1] == '-':
			// PR #1034 review N1: NPS 7.2 and 11.2 end a -- comment at
			// '\r' too (measured: "SELECT 1 -- c\r, 2" gives 2 columns).
			// A lexer that ends it only at '\n' missed a ';' after a lone
			// '\r', and ExecBatch then sent a second statement.
			for i < n && query[i] != '\n' && query[i] != '\r' {
				i++
			}
		case ch == '/' && i+1 < n && query[i+1] == '*':
			// NPS block comments nest (proved live on NPS 7.2 and 11.2):
			// "/* a /* b */ ; */" is one comment. Count the depth, so a '?'
			// or a ';' inside a nested comment is not a placeholder or a
			// statement end, and a '?' after the outer end is one.
			depth := 0
			for {
				if i >= n {
					return fmt.Errorf("unterminated block comment in SQL text")
				}
				if query[i] == '/' && i+1 < n && query[i+1] == '*' {
					depth++
					i += 2
				} else if query[i] == '*' && i+1 < n && query[i+1] == '/' {
					depth--
					i += 2
					if depth == 0 {
						break
					}
				} else {
					i++
				}
			}
		case ch == want:
			if err := fn(i); err != nil {
				return err
			}
			i++
		default:
			i++
		}
	}
	return nil
}

func (st *stmt) execQuery(arg []driver.Value) (r driver.Rows, err error) {
	if len(arg) != len(st.paramTyps) {
		return nil, elog.Fatalf(chopPath(funName()), "got %d parameters but the statement requires %d", len(arg), len(st.paramTyps))
	}
	query, err := nzInterpolate(st.query, arg)
	if err != nil {
		return nil, elog.Fatalf(chopPath(funName()), "%s", err.Error())
	}
	return st.cn.simpleQuery(query)
}

func (st *stmt) exec(arg []driver.Value) (res driver.Result, commandTag string, err error) {
	if len(arg) != len(st.paramTyps) {
		return nil, "?", elog.Fatalf(chopPath(funName()), "got %d parameters but the statement requires %d", len(arg), len(st.paramTyps))
	}
	query, err := nzInterpolate(st.query, arg)
	if err != nil {
		return nil, "?", elog.Fatalf(chopPath(funName()), "%s", err.Error())
	}
	return st.cn.simpleExec(query)
}

func (st *stmt) NumInput() int {
	return len(st.paramTyps)
}

// parseComplete parses the "command tag" from a CommandComplete message, and
// returns the number of rows affected (if applicable) and a string
// identifying only the command that was executed, e.g. "ALTER TABLE".  If the
// command tag could not be parsed, parseComplete returns error.
// rowTotal is the RowsAffected of one Exec (#530). An Exec of several
// statements reported the count of the last statement only, so a caller
// that checked RowsAffected after a batch got a wrong number. The rule:
// the total of the INSERT, UPDATE and DELETE statements of the text; when
// the text has none of them, the count of the last statement (a single
// SELECT keeps its count, a DDL statement gives 0).
type rowTotal struct {
	sum int64
	dml bool
}

func (t *rowTotal) add(r driver.Result, tag string) driver.Result {
	switch tag {
	case "INSERT", "UPDATE", "DELETE":
		n, _ := r.RowsAffected()
		t.sum += n
		t.dml = true
	}
	if t.dml {
		return driver.RowsAffected(t.sum)
	}
	return r
}

func (cn *conn) parseComplete(commandTag string) (driver.Result, string, error) {
	commandsWithAffectedRows := []string{
		"SELECT ",
		// INSERT is handled below
		"UPDATE ",
		"DELETE ",
		"FETCH ",
		"MOVE ",
		"COPY ",
	}

	var affectedRows *string
	for _, tag := range commandsWithAffectedRows {
		if strings.HasPrefix(commandTag, tag) {
			t := commandTag[len(tag):]
			affectedRows = &t
			commandTag = tag[:len(tag)-1]
			break
		}
	}
	// INSERT also includes the oid of the inserted row in its command tag.
	// Oids in user tables are deprecated, and the oid is only returned when
	// exactly one row is inserted, so it's unlikely to be of value to any
	// real-world application and we can ignore it.
	if affectedRows == nil && strings.HasPrefix(commandTag, "INSERT ") {
		parts := strings.Split(commandTag, " ")
		if len(parts) != 3 {
			cn.bad = true
			return nil, commandTag, elog.Fatalf(chopPath(funName()), "unexpected INSERT command tag %s", commandTag)
		}
		affectedRows = &parts[len(parts)-1]
		commandTag = "INSERT"
	}
	// There should be no affected rows attached to the tag, just return it
	if affectedRows == nil {
		return driver.RowsAffected(0), commandTag, nil
	}
	n, err := strconv.ParseInt(*affectedRows, 10, 64)
	if err != nil {
		cn.bad = true
		return nil, commandTag, elog.Fatalf(chopPath(funName()), "could not parse commandTag: %s", err)
	}
	return driver.RowsAffected(n), commandTag, nil
}

type rowsHeader struct {
	colNames []string
	colTyps  []fieldDesc
	colFmts  []format
}

// errRowsDiscarded is the error of rows whose response was read by
// something else (GH #152 review: before, it was a clean io.EOF).
var errRowsDiscarded = errors.New("pq: the rows were discarded before they were read to the end")

type rows struct {
	cn     *conn
	finish func()
	ctx    context.Context // QueryContext: errors wrap its error
	rowsHeader
	// done: the response is read to its 'Z', or the rows are stale.
	// setDone: the current result set ended; next holds the row
	// description of the next set, if there is one.
	done    bool
	setDone bool
	gen     uint64
	rb      readBuf
	result  driver.Result
	tag     string

	next                *rowsHeader
	dbosTuple           bool
	status              int
	dbosTupleDescriptor DbosTupleDesc
}

// Close reads the rest of the response, so that the connection is ready for
// the next statement, and returns a server error that the rest contained.
func (rs *rows) Close() (err error) {
	if finish := rs.finish; finish != nil {
		defer finish()
	}
	if rs.done {
		return nil
	}
	rs.done = true
	if rs.stale() {
		return nil
	}
	if rs.cn.bad {
		return driver.ErrBadConn
	}
	return withCtxErr(rs.ctx, rs.cn.drainResponse())
}

func (rs *rows) Columns() []string {
	return rs.colNames
}

func (rs *rows) Result() driver.Result {
	if rs.result == nil {
		return emptyRows
	}
	return rs.result
}

func (rs *rows) Tag() string {
	return rs.tag
}

func (rs *rows) HasNextResultSet() bool {
	return rs.next != nil
}

// NextResultSet moves to the next result set of a multi-statement query
// (GH #152). Rows of the current set that were not read are discarded.
func (rs *rows) NextResultSet() error {
	for !rs.done && !rs.setDone {
		if err := rs.Next(nil); err != nil && err != io.EOF {
			return err
		}
	}
	if rs.next == nil {
		return io.EOF
	}
	rs.rowsHeader = *rs.next
	rs.next = nil
	rs.setDone = false
	rs.result = nil
	rs.tag = ""
	rs.dbosTuple = false
	rs.dbosTupleDescriptor = DbosTupleDesc{}
	return nil
}

// QuoteIdentifier quotes an "identifier" (e.g. a table or a column name) to be
// used as part of an SQL statement.  For example:
//
//	tblname := "my_table"
//	data := "my_data"
//	quoted := pq.QuoteIdentifier(tblname)
//	err := db.Exec(fmt.Sprintf("INSERT INTO %s VALUES ($1)", quoted), data)
//
// Any double quotes in name will be escaped.  The quoted identifier will be
// case sensitive when used in a query.  If the input string contains a zero
// byte, the result will be truncated immediately before it.
func QuoteIdentifier(name string) string {
	end := strings.IndexRune(name, 0)
	if end > -1 {
		name = name[:end]
	}
	return `"` + strings.Replace(name, `"`, `""`, -1) + `"`
}

func md5s(s string) string {
	h := md5.New()
	h.Write([]byte(s))
	return fmt.Sprintf("%x", h.Sum(nil))
}

func (cn *conn) sendBinaryParameters(b *writeBuf, args []driver.Value) {
	// Do one pass over the parameters to see if we're going to send any of
	// them over in binary.  If we are, create a paramFormats array at the
	// same time.
	var paramFormats []int
	for i, x := range args {
		_, ok := x.([]byte)
		if ok {
			if paramFormats == nil {
				paramFormats = make([]int, len(args))
			}
			paramFormats[i] = 1
		}
	}
	if paramFormats == nil {
		b.int16(0)
	} else {
		b.int16(len(paramFormats))
		for _, x := range paramFormats {
			b.int16(x)
		}
	}

	b.int16(len(args))
	for _, x := range args {
		if x == nil {
			b.int32(-1)
		} else {
			datum := binaryEncode(&cn.parameterStatus, x)
			b.int32(len(datum))
			b.bytes(datum)
		}
	}
}

func (cn *conn) sendBinaryModeQuery(query string, args []driver.Value) error {
	if len(args) >= 65536 {
		return elog.Fatalf(chopPath(funName()), "got %d parameters but PostgreSQL only supports 65535 parameters", len(args))
	}

	b := cn.writeBuf('P')
	b.byte(0) // unnamed statement
	b.string(query)
	b.int16(0)

	b.next('B')
	b.int16(0) // unnamed portal and statement
	cn.sendBinaryParameters(b, args)
	b.bytes(colFmtDataAllText)

	b.next('D')
	b.byte('P')
	b.byte(0) // unnamed portal

	b.next('E')
	b.byte(0)
	b.int32(0)

	b.next('S')
	err := cn.send(b)
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return err
	}

	return nil
}

func (cn *conn) processParameterStatus(r *readBuf) {
	var err error
	param := r.string()
	switch param {
	case "server_version":
		var major1 int
		var major2 int
		var minor int
		_, err = fmt.Sscanf(r.string(), "%d.%d.%d", &major1, &major2, &minor)
		if err == nil {
			cn.parameterStatus.serverVersion = major1*10000 + major2*100 + minor
		}

	case "TimeZone":
		cn.parameterStatus.currentLocation, err = time.LoadLocation(r.string())
		if err != nil {
			cn.parameterStatus.currentLocation = nil
		}

	default:
		// ignore
	}
}

func (cn *conn) processReadyForQuery(r *readBuf) {
	// NPS sends ReadyForQuery with an empty body: there is no transaction
	// status byte, and the driver keeps the state from the command tags
	// (GH #152).
	if len(*r) > 0 {
		cn.txnStatus = transactionStatus(r.byte())
	}
}

func (cn *conn) readReadyForQuery() error {
	t, r := cn.recv1()
	switch t {
	case 'Z':
		cn.processReadyForQuery(r)
		return nil
	default:
		cn.bad = true
		return elog.Fatalf(chopPath(funName()), "unexpected message %q; expected ReadyForQuery", t)
	}
}

func (cn *conn) processBackendKeyData(r *readBuf) {
	cn.processID = r.int32()
	cn.secretKey = r.int32()
}

func (cn *conn) readParseResponse() error {
	t, r := cn.recv1()
	switch t {
	case '1':
		return nil
	case 'E':
		err := parseError(r)
		cn.readReadyForQuery()
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return err
		}
		return nil
	default:
		cn.bad = true
		return elog.Fatalf(chopPath(funName()), "unexpected Parse response %q", t)
	}
}

func (cn *conn) readStatementDescribeResponse() (paramTyps []oid.Oid, colNames []string, colTyps []fieldDesc, err error) {
	for {
		t, r := cn.recv1()
		switch t {
		case 't':
			nparams := r.int16()
			paramTyps = make([]oid.Oid, nparams)
			for i := range paramTyps {
				paramTyps[i] = r.oid()
			}
		case 'n':
			return paramTyps, nil, nil, nil
		case 'T':
			colNames, colTyps = parseStatementRowDescribe(r)
			return paramTyps, colNames, colTyps, nil
		case 'E':
			err := parseError(r)
			cn.readReadyForQuery()
			if err != nil {
				elog.Fatalf(chopPath(funName()), "%s", err.Error())
				return nil, nil, nil, err
			}
			return nil, nil, nil, nil
		default:
			cn.bad = true
			return nil, nil, nil, elog.Fatalf(chopPath(funName()), "unexpected Describe statement response %q", t)
		}
	}
}

func (cn *conn) readPortalDescribeResponse() (rowsHeader, error) {
	t, r := cn.recv1()
	switch t {
	case 'T':
		return parsePortalRowDescribe(r), nil
	case 'n':
		return rowsHeader{}, nil
	case 'E':
		err := parseError(r)
		cn.readReadyForQuery()
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return rowsHeader{}, err
		}
		return rowsHeader{}, nil
	default:
		cn.bad = true
		return rowsHeader{}, elog.Fatalf(chopPath(funName()), "unexpected Describe response %q", t)
	}
}

func (cn *conn) readBindResponse() error {
	t, r := cn.recv1()
	switch t {
	case '2':
		return nil
	case 'E':
		err := parseError(r)
		cn.readReadyForQuery()
		if err != nil {
			elog.Fatalf(chopPath(funName()), "%s", err.Error())
			return err
		}
		return nil
	default:
		cn.bad = true
		return elog.Fatalf(chopPath(funName()), "unexpected Bind response %q", t)
	}
}

func (cn *conn) postExecuteWorkaround() error {
	// Work around a bug in sql.DB.QueryRow: in Go 1.2 and earlier it ignores
	// any errors from rows.Next, which masks errors that happened during the
	// execution of the query.  To avoid the problem in common cases, we wait
	// here for one more message from the database.  If it's not an error the
	// query will likely succeed (or perhaps has already, if it's a
	// CommandComplete), so we push the message into the conn struct; recv1
	// will return it as the next message for rows.Next or rows.Close.
	// However, if it's an error, we wait until ReadyForQuery and then return
	// the error to our caller.

	for {
		t, r := cn.recv1()
		switch t {
		case 'E':
			err := parseError(r)
			cn.readReadyForQuery()
			if err != nil {
				elog.Fatalf(chopPath(funName()), "%s", err.Error())
				return err
			}
			return nil
		case 'C', 'D', 'I':
			// the query didn't fail, but we can't process this message
			err := cn.saveMessage(t, r)
			if err != nil {
				elog.Fatalf(chopPath(funName()), "%s", err.Error())
				return err
			}
			return nil
		default:
			cn.bad = true
			return elog.Fatalf(chopPath(funName()), "unexpected message during extended query execution: %q", t)
		}
	}
}

// Only for Exec(), since we ignore the returned data
func (cn *conn) readExecuteResponse(protocolState string) (res driver.Result, commandTag string, err error) {
	var total rowTotal
	for {
		t, r := cn.recv1()
		switch t {
		case 'C':
			if err != nil {
				cn.bad = true
				return nil, "", elog.Fatalf(chopPath(funName()), "unexpected CommandComplete after error %s", err)
			}
			res, commandTag, err = cn.parseComplete(r.string())
			if err == nil {
				res = total.add(res, commandTag)
			}
		case 'Z':
			cn.processReadyForQuery(r)
			if res == nil && err == nil {
				err = errUnexpectedReady
			}
			if err != nil {
				elog.Fatalf(chopPath(funName()), "%s", err.Error())
				return res, commandTag, err
			}
			return res, commandTag, nil
		case 'E':
			err = parseError(r)
		case 'T', 'D', 'I':
			if err != nil {
				cn.bad = true
				return nil, "", elog.Fatalf(chopPath(funName()), "unexpected %q after error %s", t, err)
			}
			if t == 'I' {
				res = emptyRows
			}
			// ignore any results
		default:
			cn.bad = true
			return nil, "", elog.Fatalf(chopPath(funName()), "unknown %s response: %q", protocolState, t)
		}
	}
}

func parseStatementRowDescribe(r *readBuf) (colNames []string, colTyps []fieldDesc) {
	n := r.int16()
	colNames = make([]string, n)
	colTyps = make([]fieldDesc, n)
	for i := range colNames {
		colNames[i] = r.string()
		r.next(6)
		colTyps[i].OID = r.oid()
		colTyps[i].Len = r.int16()
		colTyps[i].Mod = r.int32()
		// format code not known when describing a statement; always 0
		r.next(2)
	}
	return
}

func parsePortalRowDescribe(r *readBuf) rowsHeader {
	n := r.int16()
	colNames := make([]string, n)
	colFmts := make([]format, n)
	colTyps := make([]fieldDesc, n)
	for i := range colNames {
		colNames[i] = r.string()
		//r.next(6)
		colTyps[i].OID = r.oid()
		colTyps[i].Len = r.int16()
		colTyps[i].Mod = r.int32()
		colFmts[i] = format(r.byte())
	}
	return rowsHeader{
		colNames: colNames,
		colFmts:  colFmts,
		colTyps:  colTyps,
	}
}

// parseEnviron tries to mimic some of libpq's environment handling
//
// To ease testing, it does not directly reference os.Environ, but is
// designed to accept its output.
//
// Environment-set connection information is intended to have a higher
// precedence than a library default but lower than any explicitly
// passed information (such as in the URL or connection string).
func parseEnviron(env []string) (out map[string]string) {

	out = make(map[string]string)

	for _, v := range env {
		parts := strings.SplitN(v, "=", 2)

		accrue := func(keyname string) {
			out[keyname] = parts[1]
		}
		unsupported := func() {
			elog.Infof(chopPath(funName()), "setting %v not supported", parts[0])
		}

		// The order of these is the same as is seen in the
		// PostgreSQL 9.1 manual. Unsupported but well-defined
		// keys logged as error; these should be unset prior to
		// execution. Options which pq expects to be set to a
		// certain value are allowed, but must be set to that
		// value if present (they can, of course, be absent).
		switch parts[0] {
		case "PGHOST":
			accrue("host")
		case "PGHOSTADDR":
			unsupported()
		case "PGPORT":
			accrue("port")
		case "PGDATABASE":
			accrue("dbname")
		case "PGUSER":
			accrue("user")
		case "PGPASSWORD":
			accrue("password")
		case "PGSERVICE", "PGSERVICEFILE", "PGREALM":
			unsupported()
		case "PGOPTIONS":
			accrue("options")
		case "PGAPPNAME":
			accrue("application_name")
		case "PGSSLMODE":
			accrue("sslmode")
		case "PGSSLCERT":
			accrue("sslcert")
		case "PGSSLKEY":
			accrue("sslkey")
		case "PGSSLROOTCERT":
			accrue("sslrootcert")
		case "PGREQUIRESSL", "PGSSLCRL":
			unsupported()
		case "PGREQUIREPEER":
			unsupported()
		case "PGKRBSRVNAME", "PGGSSLIB":
			unsupported()
		case "PGCONNECT_TIMEOUT":
			accrue("connect_timeout")
		case "PGCLIENTENCODING":
			accrue("client_encoding")
		case "PGDATESTYLE":
			accrue("datestyle")
		case "PGTZ":
			accrue("timezone")
		case "PGGEQO":
			accrue("geqo")
		case "PGSYSCONFDIR", "PGLOCALEDIR":
			unsupported()
		}
	}
	return out
}

// isUTF8 returns whether name is a fuzzy variation of the string "UTF-8".
func isUTF8(name string) bool {
	// Recognize all sorts of silly things as "UTF-8", like Postgres does
	s := strings.Map(alnumLowerASCII, name)
	return s == "utf8" || s == "unicode"
}

func alnumLowerASCII(ch rune) rune {
	if 'A' <= ch && ch <= 'Z' {
		return ch + ('a' - 'A')
	}
	if 'a' <= ch && ch <= 'z' || '0' <= ch && ch <= '9' {
		return ch
	}
	return -1 // discard
}

// measureTypmodHeader finds the typmod header of this session (#312). The
// typmod of VARCHAR(1) is 1 plus the header, so the header is the typmod
// minus 1 (the JDBC driver does the same). A failed probe leaves the header
// unknown (0) and is logged: the column length and precision are then not
// reported, never guessed.
func (cn *conn) measureTypmodHeader() {
	cn.typmodHeader = 0
	rows, err := cn.simpleQuery("SELECT CAST('' AS VARCHAR(1))")
	if err != nil {
		elog.Infof(chopPath(funName()), "typmod header probe failed: %v; column lengths are not reported", err)
		return
	}
	if len(rows.colTyps) == 1 && rows.colTyps[0].Mod > 1 {
		cn.typmodHeader = rows.colTyps[0].Mod - 1
	} else {
		elog.Infof(chopPath(funName()), "typmod header probe gave no usable typmod; column lengths are not reported")
	}
	noofcols := make([]driver.Value, len(rows.Columns()))
	rows.NextForCatalogueQuery(noofcols)
	rows.Close() // the next statement refuses open rows
}
