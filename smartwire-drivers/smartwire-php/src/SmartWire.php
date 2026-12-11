<?php
/*
 * SmartWire.php — Smart Associates PHP driver for IBM Netezza (NPS).
 *
 * A thin, safe PHP layer over smartwire (the Smart Associates open-source C
 * client library) via PHP's built-in FFI extension — no ODBC, no PDO_ODBC
 * bridge, no compiled PHP extension to install. The heavy lifting (wire
 * protocol, auth, dbos decoding, external tables, TLS) lives in
 * libsmartwire.so; this file just marshals PHP values across the FFI
 * boundary and presents an idiomatic API.
 *
 * Requirements: ext-ffi enabled (php.ini `ffi.enable=1`, or `-d ffi.enable=1`)
 * and the smartassociates-libnz package installed for your platform (or
 * pass an explicit path to SmartWire::connect(), or set SMARTWIRE_LIB).
 *
 * Verified live against NPS 7.2 (MD5 auth) and NPS 11.2 (SHA-256 auth) via
 * smartwire. See ../smartwire-c for the C library and the
 * program's PROTOCOL.md for the wire specification.
 *
 *   $nz = SmartWire::connect('nps-host', 'DEVELOPMENT', 'admin', 'secret');
 *   foreach ($nz->query('SELECT id, name FROM customers') as $row) {
 *       echo $row['ID'], ' ', $row['NAME'] ?? 'NULL', "\n";  // null = SQL NULL
 *   }
 *   $nz->queryParams('SELECT * FROM t WHERE name = ?', ["O'Brien"]);
 *   $n = $nz->execute('UPDATE t SET active = false');
 *   $nz->close();
 */

namespace SmartAssociates\SmartWire;

/**
 * Thrown on any connection or query failure — carries smartwire's message.
 * (#175) getSqlState() gives the SQLSTATE when smartwire names one: '25P02'
 * for a statement in a failed transaction, '40000' for a COMMIT that the
 * library turned into a ROLLBACK. (#286) '40000' also for a COMMIT that the
 * server answered with ROLLBACK or ignored, and '08007' when the answer to
 * COMMIT broke off: the COMMIT may or may not have taken effect, so check
 * the data before a retry. (#817) For a server error it is the SQLSTATE
 * that libsmartwire maps from the server text with the rows of
 * error-rules.json ('42P01' for a missing table, '22012' for divide by 0).
 * NPS sends no SQLSTATE itself, so a text that matches no row gives null:
 * the driver never guesses. The message keeps the server text unchanged.
 * getResults() gives the results of the
 * statements before the failed one of a queryMulti() call.
 */
class SmartWireException extends \RuntimeException
{
    private ?string $sqlState;
    /** @var list<SmartWireResult> */
    private array $results;
    private ?int $failedSet;

    public function __construct(string $message = '', ?string $sqlState = null,
                                array $results = [], ?\Throwable $previous = null,
                                ?int $failedSet = null)
    {
        parent::__construct($message, 0, $previous);
        $this->sqlState = $sqlState;
        $this->results = $results;
        $this->failedSet = $failedSet;
    }

    public function getSqlState(): ?string { return $this->sqlState; }

    /**
     * (#985) For a failed executeBatch(): the number of the parameter set
     * that failed (1 = the first), or null when no set failed (a refused
     * batch or a failed COMMIT). Every other exception gives null.
     */
    public function getFailedSet(): ?int { return $this->failedSet; }

    /** @return list<SmartWireResult> */
    public function getResults(): array { return $this->results; }
}

/**
 * (#175) The result of one statement of a queryMulti() or queryResult() call.
 * (#235) It keeps every value by column position, so two columns with the
 * same name ("SELECT 1 AS a, 2 AS a") lose nothing: use getValues().
 */
final class SmartWireResult
{
    /** @var list<list<?string>> */
    private array $values;
    private array $columns;
    private ?string $tag;
    private int $updateCount;
    /** @var list<int> */
    private array $types;

    /**
     * @param list<list<mixed>> $values the rows, each a list of values in column order
     * @param list<string> $columns the column names in order
     * @param list<int> $types (#985) the type OID of each column
     */
    public function __construct(array $values, array $columns, ?string $tag, int $updateCount,
                                array $types = [])
    {
        $this->values = $values;
        $this->columns = $columns;
        $this->tag = $tag;
        $this->updateCount = $updateCount;
        $this->types = $types;
    }

    /**
     * (#985) The PG-style type OID of each column, in order (INTEGER 23,
     * VARCHAR 1043, NUMERIC 1700, DATE 1082, TIMESTAMP 1184, BOOLEAN 16,
     * BYTEINT 2500, NVARCHAR 2530, ...).
     * @return list<int>
     */
    public function getColumnTypes(): array { return $this->types; }

    /**
     * @return list<array<string,?string>> rows keyed by column name, as query() gives them
     * @throws SmartWireException when two columns have the same name. A row
     *         keyed by name can hold only one of them, so the other value
     *         would be lost in silence. getValues() keeps both; or give each
     *         column its own name with AS.
     */
    public function getRows(): array
    {
        $seen = [];
        foreach ($this->columns as $i => $name) {
            if (isset($seen[$name])) {
                throw new SmartWireException(sprintf(
                    'the result has two columns named "%s" (column %d and column %d); rows keyed '
                    . 'by name would lose a value. Give each column its own name with AS, or use '
                    . 'queryResult() and getValues() to read the values by position',
                    $name, $seen[$name] + 1, $i + 1));
            }
            $seen[$name] = $i;
        }
        $rows = [];
        foreach ($this->values as $vals) {
            $rows[] = array_combine($this->columns, $vals);
        }
        return $rows;
    }

    /**
     * (#235) The rows as lists of values in column order: $values[$row][$col],
     * with the names in getColumns(). This works also when two columns
     * have the same name. Values are strings (typed values after
     * SmartWire::setTypedFetch(true), #985); null = SQL NULL.
     * @return list<list<mixed>>
     */
    public function getValues(): array { return $this->values; }

    /** @return list<string> the column names in order; [] for DDL/DML */
    public function getColumns(): array { return $this->columns; }

    /** The command tag ("SELECT", "INSERT 0 5", "EXPLAIN"), or null for comment-only SQL. */
    public function getTag(): ?string { return $this->tag; }

    /** The affected-row count of this statement, or -1 when its tag carries none. */
    public function getUpdateCount(): int { return $this->updateCount; }
}

/**
 * (#985) A prepared statement: SmartWire::prepare() makes it. libsmartwire
 * checked the SQL text and found its '?' placeholders once; each execute
 * binds the values on the client (NPS has no server-side prepare on this
 * protocol) and runs on the connection that prepared it. It holds no
 * server resource. close() (or the end of the object) frees the C handle.
 */
final class SmartWireStatement
{
    /** @var \FFI\CData|null the smartwire_stmt*; null after close() */
    private $st;
    private string $sql;
    private int $nparams;
    /** @var \Closure the connection's private call path (SmartWire::prepare()) */
    private \Closure $run;

    /** @internal SmartWire::prepare() makes the statement. */
    public function __construct($st, string $sql, int $nparams, \Closure $run)
    {
        $this->st = $st;
        $this->sql = $sql;
        $this->nparams = $nparams;
        $this->run = $run;
    }

    /** The number of '?' placeholders. */
    public function paramCount(): int { return $this->nparams; }

    /** The SQL text as prepared. */
    public function getSql(): string { return $this->sql; }

    /**
     * Run the statement with one value per placeholder (a list; null = SQL
     * NULL; the rules of SmartWire::queryParams()).
     * @param list<?scalar> $params
     */
    public function execute(array $params = []): SmartWireResult
    {
        return ($this->run)('stmtExecute', $this->handle(), $this->sql, $params);
    }

    /**
     * Run the statement and give the rows keyed by column name, as
     * SmartWire::query() does.
     * @param list<?scalar> $params
     * @return list<array<string,mixed>>
     */
    public function query(array $params = []): array
    {
        return $this->execute($params)->getRows();
    }

    /**
     * Run the statement and give its rows one at a time, as
     * SmartWire::stream() does (flat memory; a break drains with no cancel).
     * @param list<?scalar> $params
     * @return \Generator<int, array<string,mixed>>
     */
    public function stream(array $params = []): \Generator
    {
        return ($this->run)('stmtStream', $this->handle(), $this->sql, $params);
    }

    /**
     * Run the statement once for each parameter set; see
     * SmartWire::executeBatch(). The statement must be one INSERT, UPDATE
     * or DELETE.
     * @param list<list<?scalar>> $sets
     * @return list<int> the row count of each set
     */
    public function executeBatch(array $sets): array
    {
        return ($this->run)('stmtBatch', $this->handle(), $this->sql, $this->nparams, $sets);
    }

    /**
     * @internal (#985) For SmartWirePDOStatement: a stream whose first value
     * (key 'meta') is [column names, type OIDs], then each row as a list.
     * $mode is the value mode (SmartWire::VALUES_*) of this stream only.
     * $onEnd(int $closeRc, int $updateCount, ?string $error, ?string $sqlState)
     * runs when the stream ends: see SmartWire::streamRows().
     */
    public function streamValues(array $params, int $mode, ?\Closure $onEnd = null): \Generator
    {
        return ($this->run)('stmtStream', $this->handle(), $this->sql, $params, false, $mode, $onEnd);
    }

    /** Free the C handle. Later calls throw. A second close() does nothing. */
    public function close(): void
    {
        if ($this->st !== null) {
            $st = $this->st;
            $this->st = null;
            ($this->run)('stmtFree', $st);
        }
    }

    public function __destruct()
    {
        $this->close();
    }

    private function handle()
    {
        if ($this->st === null) {
            throw new SmartWireException('the prepared statement is closed');
        }
        return $this->st;
    }
}

/**
 * One NPS connection. Backed by an opaque smartwire handle; one in-flight
 * statement at a time (the protocol is request/response).
 */
final class SmartWire
{
    /* Version surface for package verification — the installer's smoke test
       reads this to prove which SmartWire.php actually landed on disk. */
    public const VERSION = '0.2.12';

    /** (#175) Transaction states, as smartwire_transaction_status() gives them. */
    public const TX_IDLE = 0;     // no transaction open
    public const TX_ACTIVE = 1;   // a BEGIN is open
    public const TX_FAILED = 2;   // a statement failed in it; only ROLLBACK is sent

    /** The FFI\CData smartwire_conn* handle. */
    private $conn;

    /** @var list<string> (#175) the notices of the last query call */
    private array $notices = [];

    /** @var callable|null (#175) called once per notice after each query call */
    private $noticeHandler = null;

    /** (#985) How rows give values: one of the VALUES_* constants. */
    private int $valueMode = self::VALUES_TEXT;

    /** @internal (#985) value modes: text; int/float/bool (PDO); also DateTimeImmutable */
    public const VALUES_TEXT = 0;
    public const VALUES_SCALAR = 1;
    public const VALUES_TYPED = 2;

    /** Shared FFI binding to smartwire (created once per process). */
    private static ?\FFI $ffi = null;

    private const CDEF = <<<'C'
        typedef struct smartwire_conn smartwire_conn;
        typedef struct smartwire_result smartwire_result;
        smartwire_conn *smartwire_connect(const char *host, int port, const char *database,
                            const char *user, const char *password,
                            int security_level, char *errbuf, size_t errlen);
        smartwire_conn *smartwire_connect_kerberos(const char *host, int port, const char *database,
                            const char *user, int security_level, char *errbuf, size_t errlen);
        typedef struct {
            const char *host;
            int         port;
            const char *database;
            const char *user;
            const char *password;
            int         security_level;
            int         kerberos;
            const char *ssl_verify;
            const char *ssl_root_cert;
            const char *local_data_dir;
            int         tcp_keepalive;
            int         tcp_keepalive_idle;
            int         tcp_keepalive_interval;
            int         tcp_keepalive_count;
            const char *char_varchar_encoding;
            const char *const *session;
        } smartwire_opts;
        smartwire_conn *smartwire_connect_opts(const smartwire_opts *opts,
                            char *errbuf, size_t errlen);
        void smartwire_close(smartwire_conn *c);
        smartwire_result *smartwire_query(smartwire_conn *c, const char *sql);
        smartwire_result *smartwire_query_params(smartwire_conn *c, const char *sql,
                                   int nparams, const char *const *params);
        long long smartwire_update_count(const smartwire_conn *c);
        const char *smartwire_error(const smartwire_conn *c);
        int smartwire_ncols(const smartwire_result *r);
        int smartwire_nrows(const smartwire_result *r);
        const char *smartwire_col_name(const smartwire_result *r, int col);
        int smartwire_col_oid(const smartwire_result *r, int col);
        const void *smartwire_value(const smartwire_result *r, int row, int col);
        long long smartwire_value_len(const smartwire_result *r, int row, int col);
        void smartwire_result_free(smartwire_result *r);
        smartwire_result *smartwire_query_multi(smartwire_conn *c, const char *sql);
        smartwire_result *smartwire_next_result(smartwire_conn *c);
        const char *smartwire_result_tag(const smartwire_result *r);
        long long smartwire_result_update_count(const smartwire_result *r);
        int smartwire_transaction_status(const smartwire_conn *c);
        int smartwire_notice_count(const smartwire_conn *c);
        const char *smartwire_notice(const smartwire_conn *c, int i);
        smartwire_conn *smartwire_connect_opts2(const smartwire_opts *opts, size_t opts_size,
                            unsigned int flags, char *errbuf, size_t errlen);
        smartwire_conn *smartwire_connect_opts_flags(const smartwire_opts *opts,
                            unsigned int flags, char *errbuf, size_t errlen);
        const char *smartwire_tls_protocol(const smartwire_conn *c);
        const char *smartwire_tls_cipher(const smartwire_conn *c);
        int smartwire_tls_forward_secret(const smartwire_conn *c);
        void smartwire_set_query_timeout(smartwire_conn *c, int timeout_ms);
        int smartwire_set_unload_overwrite(smartwire_conn *c, int on);
        int smartwire_set_unload_timestamp(smartwire_conn *c, int on);
        void smartwire_set_drain_timeout(smartwire_conn *c, int timeout_ms);
        typedef struct smartwire_stream smartwire_stream;
        smartwire_stream *smartwire_stream_open(smartwire_conn *c, const char *sql);
        int smartwire_stream_next(smartwire_stream *s);
        const smartwire_result *smartwire_stream_result(const smartwire_stream *s);
        int smartwire_stream_close(smartwire_stream *s);
        const char *smartwire_stream_error(const smartwire_stream *s);
        const char *smartwire_sqlstate(const smartwire_conn *c);
        const char *smartwire_libversion(void);
        int smartwire_cancel(smartwire_conn *c, char *errbuf, size_t errlen);
        smartwire_stream *smartwire_stream_open_params(smartwire_conn *c, const char *sql,
                                   int nparams, const char *const *params);
        int smartwire_begin(smartwire_conn *c);
        int smartwire_commit(smartwire_conn *c);
        int smartwire_rollback(smartwire_conn *c);
        int smartwire_get_int64(const smartwire_result *r, int row, int col, long long *out);
        int smartwire_get_double(const smartwire_result *r, int row, int col, double *out);
        int smartwire_get_bool(const smartwire_result *r, int row, int col, int *out);
        typedef struct {
            int year, month, day;
            int hour, minute, second, microsecond;
            int has_offset;
            int offset_seconds;
        } smartwire_datetime;
        int smartwire_get_datetime(const smartwire_result *r, int row, int col,
                                   smartwire_datetime *out, size_t out_size);
        typedef struct smartwire_stmt smartwire_stmt;
        smartwire_stmt *smartwire_prepare(smartwire_conn *c, const char *sql);
        int smartwire_stmt_nparams(const smartwire_stmt *st);
        smartwire_result *smartwire_stmt_execute(smartwire_conn *c, const smartwire_stmt *st,
                                   int nparams, const char *const *params);
        smartwire_stream *smartwire_stmt_stream(smartwire_conn *c, const smartwire_stmt *st,
                                   int nparams, const char *const *params);
        int smartwire_execute_batch(smartwire_conn *c, const smartwire_stmt *st, int nsets,
                                   const char *const *params, long long *counts, int *failed_set);
        void smartwire_stmt_free(smartwire_stmt *st);
        C;

    /** (#134) SMARTWIRE_REQUIRE_FORWARD_SECRECY in smartwire.h */
    private const FLAG_REQUIRE_FORWARD_SECRECY = 0x1;

    private function __construct($conn) { $this->conn = $conn; }

    /**
     * Open a connection.
     * @param int $securityLevel 0 prefer unsecured (default), 1 only
     *        unsecured, 2 prefer TLS, 3 only TLS.
     * @param string|null $libPath explicit path to libsmartwire.so/.dylib/smartwire.dll
     *        (else libraryPath() resolves it from the libnz package's
     *        install location, or SMARTWIRE_LIB).
     * @param string|null $localDataDir external-table containment (#48): when
     *        set, smartwire refuses any external-table file path from the
     *        server ('u' unload, 'l' load, 'e' log) that resolves outside
     *        this directory. null (default) = unrestricted, as before. This
     *        is defence in depth against a compromised or spoofed appliance,
     *        which TLS without verification cannot exclude.
     * @param string|null $sslVerify TLS certificate verification (#88):
     *        null or 'none' (default) = encrypt without verification; 'ca' =
     *        verify the chain against $sslRootCert or the system trust store;
     *        'full' = 'ca' plus the hostname check. 'ca' and 'full' REQUIRE
     *        TLS: a cleartext answer to the TLS request fails the connect.
     * @param string|null $sslRootCert PEM file with the appliance certificate
     *        or its issuing CA. Setting it implies 'ca'.
     * @param bool $requireForwardSecrecy (#134) refuse a TLS session without
     *        forward secrecy. NPS 7.2 picks TLS 1.2 AES256-SHA256, a static
     *        RSA key exchange: a recorded session can be decrypted later with
     *        the server's RSA key. When true, smartwire closes such a session
     *        before it sends the user name or the password, and connect()
     *        throws an error that names the protocol and the cipher. It also
     *        demands TLS: at $securityLevel 0 it asks for TLS like level 2;
     *        when the server declines TLS, connect() throws before any login
     *        byte; $securityLevel 1 throws before any network I/O. When false
     *        (default), smartwire
     *        connects and writes one WARNING per connection to stderr;
     *        tlsInfo() gives the same fact.
     * @param string|null $charVarcharEncoding (#952) the decode of CHAR,
     *        VARCHAR and VARFIXEDCHAR bytes. null or 'latin9' (also
     *        'latin-9', 'iso-8859-15') = LATIN9, the NPS default; 'latin1'
     *        (also 'latin', 'iso-8859-1') = LATIN1; 'utf8' (also 'utf-8') =
     *        UTF-8. Case is ignored. The returned PHP strings are UTF-8.
     *        NCHAR, NVARCHAR and JSON are always UTF-8. An unknown value
     *        throws before any network I/O. Under 'utf8', a value that is
     *        not valid UTF-8 fails the statement with SQLSTATE 22021 and the
     *        column name, never a silent wrong value.
     * @param array<string, string|int|float|bool> $session (#985) NPS session
     *        settings of this connection, name => value, for example
     *        ['time_zone' => 'Europe/Warsaw', 'priority' => 'LOW',
     *        'query_timeout' => 600]. The names and the rules are the
     *        catalog session-settings.json; docs/session-settings.md is the
     *        contract. libsmartwire checks every name and value before any
     *        network I/O (an unknown name or a bad value throws, and no
     *        socket opens) and runs one SET per setting after the login. A
     *        failed SET fails the connect. These values replace the ones of
     *        /etc/smartwire/session.conf, ~/.smartwire/session.conf and the
     *        SMARTWIRE_SESSION_<NAME> variables, setting by setting.
     *        query_timeout (seconds) is the default of setQueryTimeout().
     *        false is sent as false and true as true; a float as its exact
     *        shortest text.
     */
    public static function connect(string $host, string $database, string $user,
                                   #[\SensitiveParameter] string $password, int $port = 5480,
                                   int $securityLevel = 0,
                                   ?string $libPath = null,
                                   ?string $localDataDir = null,
                                   ?string $sslVerify = null,
                                   ?string $sslRootCert = null,
                                   bool $requireForwardSecrecy = false,
                                   int $drainTimeoutMs = 60000,
                                   ?string $charVarcharEncoding = null,
                                   array $session = []): self
    {
        return self::connectOpts([
            'host' => $host, 'port' => $port, 'database' => $database,
            'user' => $user, 'password' => $password, 'session' => $session,
            'security_level' => $securityLevel, 'kerberos' => 0,
            'local_data_dir' => $localDataDir,
            'ssl_verify' => $sslVerify, 'ssl_root_cert' => $sslRootCert,
            'require_forward_secrecy' => $requireForwardSecrecy,
            'drain_timeout_ms' => $drainTimeoutMs,
            'char_varchar_encoding' => $charVarcharEncoding,
        ], $libPath, 'connect failed');
    }

    /**
     * One path for both connect methods: fill a smartwire_opts struct and
     * call smartwire_connect_opts, the only C entry point that takes
     * local_data_dir. FFI does not copy strings into a struct, so every
     * field string is an owned C buffer that lives until the call returns.
     */
    private static function connectOpts(#[\SensitiveParameter] array $o, ?string $libPath,
                                        string $fallback): self
    {
        // (#747) The C library took 70000 as 4464 and turned a port of zero or
        // less into 5480, so the login went to another service. Refuse a bad
        // port here, before the library loads and before any network I/O.
        if (!is_int($o['port']) || $o['port'] < 1 || $o['port'] > 65535) {
            throw new SmartWireException(
                'port must be an integer from 1 to 65535 (got ' . var_export($o['port'], true)
                . '); nothing was sent');
        }
        $dt = $o['drain_timeout_ms'] ?? 60000;
        if ($dt < 0 || $dt > 2147483647) {
            throw new SmartWireException('the drain timeout must be 0 (none) to 2147483647 milliseconds; nothing was sent');
        }
        if (self::$ffi === null) {
            self::$libLoaded = $libPath ?? self::libraryPath();
            self::$ffi = self::load(self::$libLoaded);
        }
        $ffi = self::$ffi;
        // (#952) An older libsmartwire ignores char_varchar_encoding and
        // decodes CHAR and VARCHAR as LATIN9. Then 'utf8' would give wrong
        // characters with no error. Refuse the connect, before any I/O.
        if (($o['char_varchar_encoding'] ?? null) !== null && !self::libraryReadsEncoding($ffi)) {
            throw new SmartWireException(sprintf(
                'libsmartwire at %s (version %s) does not read char_varchar_encoding, so it would '
                . 'decode CHAR and VARCHAR as LATIN9 in silence; install a newer libnz package, or '
                . 'set SMARTWIRE_LIB or $libPath to a newer library; no connection was opened',
                self::$libLoaded, self::libVersion($ffi)));
        }
        $opts = $ffi->new('smartwire_opts');     // zeroed: every unset field = old behaviour
        $owned = [];
        try {
            foreach (['host', 'database', 'user', 'password', 'local_data_dir',
                      'ssl_verify', 'ssl_root_cert', 'char_varchar_encoding'] as $f) {
                $v = $o[$f] ?? null;
                if ($v === null) {
                    continue;
                }
                // A NUL would cut the C string short, so for local_data_dir
                // the containment root would silently become a different
                // directory. Refused, as in queryParams.
                if (strpos($v, "\0") !== false) {
                    throw new SmartWireException("$f contains a NUL byte");
                }
                $n = strlen($v);
                $buf = $ffi->new('char[' . ($n + 1) . ']', false);
                if ($n > 0) {
                    \FFI::memcpy($buf, $v, $n);
                }
                $buf[$n] = "\0";
                $owned[] = $buf;
                // The instance form: the static FFI::cast() is deprecated from PHP 8.3.
                $opts->$f = $ffi->cast('char*', $buf);
            }
            // (#985) The session settings: name, value, ..., NULL. The
            // array and its strings are owned here and live until the call
            // returns. CDEF binds only a library of 0.2.12 or later (see
            // MIN_LIBRARY_VERSION), so the library reads this field.
            $session = $o['session'] ?? [];
            if ($session !== []) {
                $pairs = self::sessionPairs($session);
                $sess = $ffi->new('char*[' . (count($pairs) + 1) . ']');   // zeroed: the last entry is NULL
                foreach ($pairs as $i => $text) {
                    $buf = $ffi->new('char[' . (strlen($text) + 1) . ']', false);
                    \FFI::memcpy($buf, $text . "\0", strlen($text) + 1);
                    $owned[] = $buf;
                    $sess[$i] = $ffi->cast('char*', $buf);
                }
                $opts->session = $ffi->cast('const char *const *', \FFI::addr($sess[0]));
            }
            $opts->port = $o['port'];
            $opts->security_level = $o['security_level'];
            $opts->kerberos = $o['kerberos'];
            // errbuf is written by smartwire on failure — 512 bytes matches its cap.
            $errbuf = $ffi->new('char[512]');
            $flags = empty($o['require_forward_secrecy']) ? 0 : self::FLAG_REQUIRE_FORWARD_SECRECY;
            $conn = $ffi->smartwire_connect_opts2(\FFI::addr($opts), \FFI::sizeof($opts), $flags, $errbuf, 512);
            if ($conn === null || \FFI::isNull($conn)) {
                // Surface smartwire's own message verbatim — never swallow it or
                // substitute a generic message, since the specific reason
                // (missing libgssapi vs no ticket vs KDC unreachable) is
                // exactly what an operator needs to act on.
                throw new SmartWireException(\FFI::string($errbuf) ?: $fallback);
            }
            $nz = new self($conn);
            $nz->setDrainTimeout($o['drain_timeout_ms'] ?? 60000);
            return $nz;
        } finally {
            foreach ($owned as $buf) \FFI::free($buf);
        }
    }

    /**
     * Open a connection authenticating with Kerberos instead of a password,
     * using the ambient credential cache (whatever `kinit` populated,
     * honouring KRB5CCNAME) — no password parameter exists on this path
     * because none is accepted by the wire exchange it drives.
     *
     * `host` MUST be the appliance's fully-qualified name as it appears in
     * the appliance's own keytab — it is also the host component of the
     * service principal netezza/<host>@<REALM> smartwire requests a ticket
     * for. An IP or short name gets "Server not found in Kerberos database"
     * from the KDC (this is the C driver's behaviour, unchanged here).
     *
     * Kerberos is a RUNTIME capability in the C driver (libgssapi is
     * dlopen()ed lazily on first use) — this PHP method carries the same
     * property: it declares no Kerberos dependency of its own, it just
     * exposes the C entry point. A host with no Kerberos runtime, or a
     * caller with no ticket, gets smartwire's own actual error text back
     * (see connect() for why we never substitute a generic message).
     *
     * @param string $user Optional principal name for the appliance-side
     *        NPS user (empty string lets smartwire derive it from the
     *        ticket's principal, matching nzsql after a bare kinit).
     * @param int $securityLevel 0 prefer unsecured (default), 1 only
     *        unsecured, 2 prefer TLS, 3 only TLS.
     * @param string|null $libPath explicit path to libsmartwire.so/.dylib/smartwire.dll
     *        (else libraryPath() resolves it from the libnz package's
     *        install location, or SMARTWIRE_LIB).
     * @param string|null $localDataDir external-table containment; see connect().
     * @param string|null $sslVerify see connect().
     * @param string|null $sslRootCert see connect().
     * @param bool $requireForwardSecrecy see connect(). With it, no Kerberos
     *        token leaves the client on a non-forward-secret session.
     * @param string|null $charVarcharEncoding (#952) see connect().
     * @param array<string, string|int|float|bool> $session (#985) see connect().
     */
    public static function connectKerberos(string $host, string $database,
                                   string $user = '', int $port = 5480,
                                   int $securityLevel = 0,
                                   ?string $libPath = null,
                                   ?string $localDataDir = null,
                                   ?string $sslVerify = null,
                                   ?string $sslRootCert = null,
                                   bool $requireForwardSecrecy = false,
                                   int $drainTimeoutMs = 60000,
                                   ?string $charVarcharEncoding = null,
                                   array $session = []): self
    {
        // kerberos = 1: smartwire ignores password by contract, so none is set.
        // errbuf (in connectOpts) includes the explicit "run kinit" text when
        // no ticket is present.
        return self::connectOpts([
            'host' => $host, 'port' => $port, 'database' => $database,
            'user' => $user, 'password' => null, 'session' => $session,
            'security_level' => $securityLevel, 'kerberos' => 1,
            'local_data_dir' => $localDataDir,
            'ssl_verify' => $sslVerify, 'ssl_root_cert' => $sslRootCert,
            'require_forward_secrecy' => $requireForwardSecrecy,
            'drain_timeout_ms' => $drainTimeoutMs,
            'char_varchar_encoding' => $charVarcharEncoding,
        ], $libPath, 'kerberos connect failed');
    }

    /**
     * (#985) The session parameter as a flat list: name, value, name, ...
     * Refuse what C cannot see as given, before any network I/O: a key that
     * is not a name (a list), a value that is not a scalar, and a NUL byte
     * (C would read the string only to the NUL). libsmartwire checks the
     * names and the values against the catalog.
     * @return list<string>
     */
    private static function sessionPairs(array $session): array
    {
        $out = [];
        foreach ($session as $name => $value) {
            if (!is_string($name)) {
                throw new SmartWireException('session settings must be name => value pairs (got the key '
                    . var_export($name, true) . '); no connection was opened');
            }
            if (is_bool($value)) {
                $text = $value ? 'true' : 'false';
            } elseif (is_float($value)) {
                try {
                    $text = self::floatText($value, 0);
                } catch (SmartWireException $e) {
                    throw new SmartWireException("session setting '$name': " . $e->getMessage()
                        . '; no connection was opened');
                }
            } elseif (is_int($value) || is_string($value)) {
                $text = (string) $value;
            } else {
                throw new SmartWireException("session setting '$name' must be a string, int, float or bool (got "
                    . get_debug_type($value) . '); no connection was opened');
            }
            foreach ([$name, $text] as $t) {
                if (strpos($t, "\0") !== false) {
                    throw new SmartWireException("session setting '$name' contains a NUL byte; no connection was opened");
                }
            }
            $out[] = $name;
            $out[] = $text;
        }
        return $out;
    }

    /** (#952) Path of the bound library, for error texts. */
    private static ?string $libLoaded = null;

    /** (#952) Cached result of libraryReadsEncoding() for the bound library. */
    private static ?bool $encodingRead = null;

    /**
     * (#952) True when the bound libsmartwire reads
     * smartwire_opts.char_varchar_encoding. The library version does not
     * tell: the field came without a new function or version. So ask the
     * library: connect with an unknown encoding and with forward secrecy at
     * security_level 1. A library that reads the field refuses the encoding
     * first. An older library refuses the forward-secrecy combination. Both
     * checks run before any network I/O. Any other answer counts as "does
     * not read", so the caller gets an error and never a silent LATIN9.
     */
    private static function libraryReadsEncoding(\FFI $ffi): bool
    {
        if (self::$encodingRead !== null) {
            return self::$encodingRead;
        }
        $owned = [];
        $cstr = function (string $v) use ($ffi, &$owned) {
            $buf = $ffi->new('char[' . (strlen($v) + 1) . ']', false);
            \FFI::memcpy($buf, $v . "\0", strlen($v) + 1);
            $owned[] = $buf;
            return $ffi->cast('char*', $buf);
        };
        try {
            $opts = $ffi->new('smartwire_opts');
            $opts->host = $cstr('127.0.0.1');
            $opts->database = $cstr('probe');
            $opts->user = $cstr('probe');
            $opts->port = 1;
            $opts->security_level = 1;
            $opts->char_varchar_encoding = $cstr('?probe');
            $errbuf = $ffi->new('char[512]');
            $conn = $ffi->smartwire_connect_opts2(\FFI::addr($opts), \FFI::sizeof($opts),
                                                  self::FLAG_REQUIRE_FORWARD_SECRECY, $errbuf, 512);
            if (!self::isNullPtr($conn)) {
                $ffi->smartwire_close($conn);
                return self::$encodingRead = false;
            }
            return self::$encodingRead =
                str_starts_with(\FFI::string($errbuf), 'invalid char_varchar_encoding');
        } finally {
            foreach ($owned as $buf) \FFI::free($buf);
        }
    }

    /**
     * (#985) The version of the bound libsmartwire (smartwire_libversion()),
     * for example '0.2.12'. Throws before the first connect, when no library
     * is bound yet.
     */
    public static function libraryVersion(): string
    {
        if (self::$ffi === null) {
            throw new SmartWireException('no libsmartwire is bound yet: connect first');
        }
        return (string) self::cstr(self::$ffi->smartwire_libversion());
    }

    /** (#952) The version text of the bound library, or '?' when it has none. */
    private static function libVersion(\FFI $ffi): string
    {
        try {
            return (string) (self::cstr(\FFI::cdef('const char *smartwire_libversion(void);',
                                                   (string) self::$libLoaded)->smartwire_libversion()) ?? '?');
        } catch (\FFI\Exception $e) {
            return '?';
        }
    }

    /**
     * Oldest libsmartwire that has every function in CDEF. (#985) The
     * transaction, typed-value, prepare and batch functions came with
     * 0.2.12 (#981), in the same change as smartwire_opts.session. So a
     * library that binds CDEF also reads the session field: an older
     * library, which would ignore the session settings in silence, fails
     * the bind with an error that names this version.
     */
    public const MIN_LIBRARY_VERSION = '0.2.12';

    /**
     * Bind CDEF to the library. FFI::cdef resolves EVERY function at once,
     * so an older libsmartwire (for example without
     * smartwire_connect_opts_flags, #134) fails every connect with a bare
     * "Failed resolving C function". Turn that into an error that names the
     * library, the missing function and the minimum version.
     */
    private static function load(string $path): \FFI
    {
        try {
            return \FFI::cdef(self::CDEF, $path);
        } catch (\FFI\Exception $e) {
            if (!preg_match("/Failed resolving C function '([^']+)'/", $e->getMessage(), $m)) {
                throw $e;
            }
            $found = 'an unknown version';
            try {
                $v = \FFI::cdef('const char *smartwire_libversion(void);', $path)->smartwire_libversion();
                $found = 'version ' . (self::cstr($v) ?? '?');
            } catch (\FFI\Exception $e2) {
                // older than smartwire_libversion itself: keep "an unknown version"
            }
            throw new SmartWireException(sprintf(
                'libsmartwire at %s (%s) is too old: it has no %s(). smartwire-php needs '
                . 'libsmartwire %s or later; install the matching libnz package, or set '
                . 'SMARTWIRE_LIB or $libPath to a newer library.',
                $path, $found, $m[1], self::MIN_LIBRARY_VERSION), null, [], $e);
        }
    }

    /* Resolve smartwire from where the libnz PACKAGE installs it, per platform.
       A vendored .so cannot be shipped cross-platform, so the PHP package
       declares a dependency on the libnz package and we look there. The
       SMARTWIRE_LIB env var is the escape hatch for non-standard prefixes. */
    private static function libraryPath(): string
    {
        $override = getenv('SMARTWIRE_LIB');
        if ($override !== false && $override !== '') {
            return $override;
        }
        $candidates = [
            '/usr/local/lib/libsmartwire.so',      // Linux, libnz package
            '/usr/local/lib/libsmartwire.dylib',   // macOS, libnz package
            'C:\\Program Files\\Smart Associates\\Netezza\\bin\\smartwire.dll',
        ];
        foreach ($candidates as $path) {
            if (file_exists($path)) {
                return $path;
            }
        }
        throw new SmartWireException(
            'libnz not found. Install the smartassociates-libnz package, or '
            . 'set SMARTWIRE_LIB to the full path of libsmartwire.so/.dylib/smartwire.dll. '
            . 'Looked in: ' . implode(', ', $candidates)
        );
    }

    /**
     * Run a SQL statement.
     * @return list<array<string,?string>> rows keyed by column name
     *         (values are strings; null = SQL NULL). Empty for DDL/DML —
     *         see updateCount(). For a multi-statement text: the rows of the
     *         last statement that returns rows, else the last result; use
     *         queryMulti() for every result.
     * @throws SmartWireException on a server error: smartwire reads the
     *         answer to ReadyForQuery, so the connection stays usable. On an
     *         I/O error, or an answer that smartwire cannot decode, smartwire
     *         CLOSES the connection (the message ends with "; connection
     *         closed") and every later call throws "connection closed".
     *         Also thrown, with nothing sent, for empty or blank SQL and for
     *         a statement in a failed transaction (see transactionStatus()).
     *         (#235) Also thrown, after the statement ran, when two columns
     *         have the same name: use queryResult() for such a statement.
     */
    public function query(string $sql): array
    {
        return $this->queryResult($sql)->getRows();
    }

    /**
     * (#816) Run a SQL statement and give its rows one at a time, keyed by
     * column name as query() gives them. query() holds the WHOLE result in
     * PHP memory (1M one-column rows: about 800 MB, which fails at the
     * default memory_limit of 128M). stream() reads one row from the socket
     * for each row the foreach takes, so the memory stays flat:
     *
     *   foreach ($nz->stream('SELECT id, name FROM big_table') as $row) { ... }
     *
     * - It is a generator: the SQL is sent when the foreach starts.
     * - A break out of the foreach (or unset() of the generator) reads the
     *   rest of the answer and drops it. It sends no cancel (owner
     *   decision): the time of the break grows with the rows that are left.
     *   libsmartwire never closes the socket mid-answer (NPS 7.2 restarts
     *   when a client does, #188). To stop the statement, call cancel() in
     *   the foreach body (#985).
     * - While the stream is open, every other query call on this connection
     *   throws "a stream is open on this connection".
     * - It gives the rows of ONE statement.
     * - (#985) $params binds '?' placeholders as queryParams() does
     *   (smartwire_stream_open_params()).
     * - The query timeout counts only the time the driver waits for the
     *   server, not the time the caller holds a row.
     * @param list<?scalar> $params
     * @return \Generator<int, array<string,mixed>>
     * @throws SmartWireException as query() does, also in the middle of the
     *         rows: the rows before the error were already given.
     */
    public function stream(string $sql, array $params = []): \Generator
    {
        $ffi = self::$ffi;
        return $this->streamRows($sql, $params,
            fn($arr, int $n) => $n === 0 ? $ffi->smartwire_stream_open($this->conn, $sql)
                                         : $ffi->smartwire_stream_open_params($this->conn, $sql, $n, $arr));
    }

    /**
     * (#816, #985) The generator of stream() and SmartWireStatement::stream():
     * $open($cParams, $n) opens the libsmartwire stream.
     * $valueMode (VALUES_*) applies to this stream only; null = the mode of
     * the connection. $onEnd, when given, receives the outcome of the
     * stream close: ($closeRc, $updateCount, $error, $sqlState). $error is
     * null when the connection is ready again. The PDO layer needs it,
     * because a generator cannot throw from the close: closeCursor() must
     * report a failed drain, and rowCount() must keep the count of THIS
     * statement, not read the count of a later one.
     */
    private function streamRows(string $sql, array $params, callable $open, bool $byName = true,
                                ?int $valueMode = null, ?\Closure $onEnd = null): \Generator
    {
        $this->notices = [];
        $this->requireOpen();
        self::refuseNulInSql($sql);
        $ffi = self::$ffi;
        $owned = [];
        try {
            [$arr, $n] = $this->cParams($params, $owned);
            $s = $open($arr, $n);
        } finally {
            foreach ($owned as $buf) \FFI::free($buf);
        }
        if (self::isNullPtr($s)) {
            try {
                throw self::failure((string) self::cstr($ffi->smartwire_error($this->conn)), $sql, [],
                                    $this->libSqlState());
            } finally {
                $this->takeNotices();
            }
        }
        $conn = $this->conn;
        $key = self::registerStream($s);
        try {
            $res = $ffi->smartwire_stream_result($s);
            $ncols = $ffi->smartwire_ncols($res);
            $names = [];
            $oids = [];
            for ($c = 0; $c < $ncols; $c++) {
                $names[$c] = self::cstr($ffi->smartwire_col_name($res, $c));
                $oids[$c] = (int) $ffi->smartwire_col_oid($res, $c);
            }
            // (#235) Rows keyed by name: two columns with the same name throw,
            // as getRows() does. The finally block drains the answer.
            if ($byName) {
                (new SmartWireResult([], $names, null, -1))->getRows();
            } else {
                // (#985) The PDO layer needs the columns before the first row.
                yield 'meta' => [$names, $oids];
            }
            $mode = $valueMode ?? $this->valueMode;
            while (($rc = $ffi->smartwire_stream_next($s)) === 1) {
                $vals = self::rowValues($res, 0, $ncols, $mode, $oids);
                yield $byName ? array_combine($names, $vals) : $vals;
            }
            if ($rc < 0) {
                // After close() of the connection the stream fails too: the
                // rows that libsmartwire drained are lost, and that must never
                // read as the end of the result.
                throw self::failure((string) self::cstr($ffi->smartwire_stream_error($s)), $sql, [],
                                    $this->libSqlState());
            }
        } finally {
            // Before the end this reads the rest of the answer (or cancels,
            // then reads it). After close() libsmartwire already did that,
            // and this only frees the stream.
            // The shutdown function may have closed it already (a fatal
            // error skips this block until the engine frees the generator).
            if (!isset(self::$openStreams[$key])) {
                return;
            }
            unset(self::$openStreams[$key]);
            $crc = $ffi->smartwire_stream_close($s);
            // After close() the handle $conn is freed: never read through it.
            $gone = $this->conn !== $conn || $conn === null;
            if ($onEnd !== null) {
                $onEnd($crc, $crc === 0 && !$gone ? (int) $ffi->smartwire_update_count($conn) : -1,
                       $gone ? 'the connection was closed before the end of the result'
                             : ($crc !== 0 ? (string) self::cstr($ffi->smartwire_error($conn)) : null),
                       $gone ? '08003' : ($crc !== 0 ? ($this->libSqlState() ?: 'HY000') : null));
            } elseif ($crc !== 0 && !$gone) {
                error_log('SmartWire WARNING: the close of a stream ' . ($crc < 0
                    ? 'failed, and the connection is closed: ' : 'read an error in the rest of the answer: ')
                    . self::cstr($ffi->smartwire_error($conn)));
            }
            if ($this->conn !== null) {
                $this->takeNotices();
            }
        }
    }

    /** @var array<int, \FFI\CData> (#816) the streams that are still open */
    private static array $openStreams = [];
    private static int $streamSeq = 0;
    private static bool $shutdownSet = false;
    private static ?string $shutdownReserve = null;

    /**
     * (#816) Keep the stream in a list that a shutdown function drains. A
     * fatal error (memory_limit, max_execution_time) inside the foreach does
     * not run the generator's finally block, so without this the process
     * would end with the socket in the middle of an answer. NPS 7.2 restarts
     * when a client closes its socket under a running statement (#188).
     */
    private static function registerStream($s): int
    {
        if (!self::$shutdownSet) {
            self::$shutdownSet = true;
            register_shutdown_function([self::class, 'drainOpenStreams']);
            self::$shutdownReserve = str_repeat("\0", 256 * 1024);
        }
        $key = ++self::$streamSeq;
        self::$openStreams[$key] = $s;
        return $key;
    }

    /** @internal (#816) The shutdown function: read the rest of every open stream. */
    public static function drainOpenStreams(): void
    {
        // A memory_limit fatal error leaves no free memory: give back the
        // reserve first, so this function can run at all.
        self::$shutdownReserve = null;
        foreach (self::$openStreams as $key => $s) {
            unset(self::$openStreams[$key]);
            self::$ffi->smartwire_stream_close($s);
        }
    }

    /**
     * (#175) Run a SQL text that may hold several statements and return one
     * SmartWireResult per statement, in order ("SELECT 1; SELECT 2" gives
     * two). query() of the same text gives only one result.
     * @return list<SmartWireResult>
     * @throws SmartWireException when a statement fails. NPS runs no
     *         statement after the failed one. getResults() on the exception
     *         gives the results of the statements before it.
     */
    public function queryMulti(string $sql): array
    {
        $this->notices = [];
        $this->requireOpen();
        self::refuseNulInSql($sql);
        return $this->afterCall(function () use ($sql): array {
            $ffi = self::$ffi;
            $results = [];
            // Read to the NULL, then check the error: smartwire hands out
            // the results of statements 1..k-1 before the error of statement k.
            $r = $ffi->smartwire_query_multi($this->conn, $sql);
            while (!self::isNullPtr($r)) {
                $results[] = $this->toResult($r);
                $r = $ffi->smartwire_next_result($this->conn);
            }
            $err = self::cstr($ffi->smartwire_error($this->conn));
            if ($err !== null && $err !== '') {
                throw self::failure($err, $sql, $results, $this->libSqlState());
            }
            if ($results === []) {
                // smartwire always gives at least one result on success.
                throw new SmartWireException("smartwire returned no result (sql: $sql)");
            }
            return $results;
        });
    }

    /**
     * (#175) The notices of the last query call, oldest first: EXPLAIN plans,
     * SHOW answers, GROOM progress, "already a transaction in progress" and
     * so on, as the server text ("NOTICE:  ...\n"). smartwire keeps the newest
     * 100 notices of a call, at most 1 MiB. Every query call clears them, also
     * a call that is refused before anything is sent.
     * @return list<string>
     */
    public function notices(): array
    {
        return $this->notices;
    }

    /**
     * (#175) Call $handler(string $notice) once for each notice, after every
     * query call. The handler runs after smartwire has read the whole answer
     * and updated the transaction state, and before the call returns or
     * throws. An exception from the handler is logged at WARNING (error_log)
     * and dropped: it never replaces the server error or changes the state.
     * null removes the handler.
     */
    public function setNoticeHandler(?callable $handler): void
    {
        $this->noticeHandler = $handler;
    }

    /**
     * (#985) Cancel the statement that runs on this connection. PHP runs
     * one call at a time, so a statement runs while PHP code runs only
     * inside a stream: call cancel() in the foreach body of stream() (or
     * between fetch() calls of an unbuffered SmartWirePDOStatement) to stop
     * a statement whose other rows you do not need. A break alone does not
     * stop it: the break reads the rest of the answer, with no cancel.
     *
     * libsmartwire (smartwire_cancel()) sends the NPS CancelRequest on a new
     * socket and waits until the server applied it. It never closes the
     * socket of the connection (NPS 7.2 restarts when a client does,
     * #188). The next row read then throws the server text with SQLSTATE
     * 57014, after libsmartwire read the answer to its end, and the
     * connection stays usable. The cancel key goes in plaintext, also on a
     * TLS session (NPS has no TLS cancel). A cancel during row delivery on
     * NPS 7.2 is under investigation (#1045).
     *
     * @return bool true when the request was sent; false when no statement
     *         runs (nothing is sent)
     * @throws SmartWireException when the request could not be sent, and
     *         after close()
     */
    public function cancel(): bool
    {
        $this->requireOpen();
        $ffi = self::$ffi;
        $errbuf = $ffi->new('char[512]');
        $rc = (int) $ffi->smartwire_cancel($this->conn, $errbuf, 512);
        if ($rc === 0) {
            return true;
        }
        if ($rc === 1) {
            return false;
        }
        // A failed send must never read as "nothing to cancel".
        throw new SmartWireException('cancel failed: ' . (\FFI::string($errbuf) ?: 'no reason given'));
    }

    /**
     * (#816) The drain timeout of an early stream end: the longest wait for
     * the next data while a break out of stream() reads the rest of the
     * answer. Default 60000 ms (also the connect() parameter
     * $drainTimeoutMs); 0 = no limit. It counts again from each read, so a
     * slow server that keeps sending is read to the end. When it passes,
     * libsmartwire closes the connection with no cancel; the error says that
     * the server may still run the statement and rolls back an open
     * transaction.
     */
    public function setDrainTimeout(int $milliseconds): void
    {
        $this->requireOpen();
        if ($milliseconds < 0 || $milliseconds > 2147483647) {
            throw new SmartWireException('the drain timeout must be 0 (none) to 2147483647 milliseconds');
        }
        self::$ffi->smartwire_set_drain_timeout($this->conn, $milliseconds);
    }

    /**
     * (#188) Statement timeout in milliseconds; 0 (default) = none. When a
     * statement runs longer, libsmartwire sends the NPS cancel request on a
     * new socket, reads the rest of the answer to the end (at most 10 s),
     * and closes the connection only if that fails: NPS 7.2 restarts the
     * whole system when a client closes its socket while a query runs. The
     * call then throws "query timed out after N ms and was cancelled: ..."
     * and the connection stays usable. A transaction that the cancelled call
     * itself opened is rolled back; one you opened earlier stays failed
     * (TX_FAILED) until your ROLLBACK.
     *
     * PHP runs one call at a time, so no PHP code can run while a query()
     * call waits: the timeout is the way to stop such a statement. Inside a
     * stream, cancel() stops it too (#985).
     */
    public function setQueryTimeout(int $milliseconds): void
    {
        $this->requireOpen();
        // The C parameter is an int: FFI cuts a bigger PHP int to 32 bits,
        // and 3000000000 becomes negative (measured).
        if ($milliseconds < 0 || $milliseconds > 2147483647) {
            throw new SmartWireException('the query timeout must be 0 (none) to 2147483647 milliseconds');
        }
        self::$ffi->smartwire_set_query_timeout($this->conn, $milliseconds);
    }

    /**
     * (#656) Unload overwrite policy. By default an unload (an external
     * table that writes a client file) creates a NEW file and fails when
     * the file exists already: the existing file keeps its content. The
     * server names that path, so a silent replace could destroy any client
     * file. Call setUnloadOverwrite(true) to let an unload replace an
     * existing file. libsmartwire applies the rule; this sets its option.
     */
    public function setUnloadOverwrite(bool $on): void
    {
        $this->requireOpen();
        self::$ffi->smartwire_set_unload_overwrite($this->conn, $on ? 1 : 0);
    }

    /**
     * (#656) Unload timestamp option, off by default. With true, an unload
     * to a name that is taken writes NAME.YYYYMMDD-HHMMSS (local time), then
     * .2, .3 and so on, and a WARNING names the new file. Each name is
     * created exclusively, and no symlink is followed. setUnloadOverwrite(true)
     * wins when both are on.
     */
    public function setUnloadTimestamp(bool $on): void
    {
        $this->requireOpen();
        self::$ffi->smartwire_set_unload_timestamp($this->conn, $on ? 1 : 0);
    }

    /**
     * (#985) Open a transaction: smartwire_begin() sends BEGIN. With a
     * transaction open (also a failed one) it sends nothing and throws
     * SQLSTATE 25001: NPS answers a second BEGIN with a notice only, so a
     * nested BEGIN would read as a new transaction.
     * @throws SmartWireException
     */
    public function beginTransaction(): void
    {
        $this->txCall('smartwire_begin', 'BEGIN');
    }

    /**
     * (#985) Commit the open transaction (smartwire_commit()). With no
     * transaction open it sends nothing and throws 25P01: NPS answers such a
     * COMMIT with a success tag, so a lost BEGIN would look like a commit.
     * In a failed transaction (TX_FAILED) libsmartwire sends ROLLBACK and
     * this throws 40000. A COMMIT that the server rolls back throws 40000;
     * a COMMIT whose answer breaks off throws 08007 (outcome unknown: check
     * the data before a retry). After it returns, no transaction is open.
     * @throws SmartWireException
     */
    public function commit(): void
    {
        $this->txCall('smartwire_commit', 'COMMIT');
    }

    /**
     * (#985) Roll back (smartwire_rollback()). It sends ROLLBACK also with no
     * transaction open (the server then sends a notice), so it is safe in a
     * clean-up path. After it returns, no transaction is open.
     * @throws SmartWireException
     */
    public function rollBack(): void
    {
        $this->txCall('smartwire_rollback', 'ROLLBACK');
    }

    /** (#985) True while a transaction is open (TX_ACTIVE or TX_FAILED). */
    public function inTransaction(): bool
    {
        return $this->transactionStatus() !== self::TX_IDLE;
    }

    /**
     * (#985) Run $fn($this) in a transaction: BEGIN, then COMMIT when $fn
     * returns, and its value. When $fn throws, roll back and throw the SAME
     * exception. A failed roll-back is logged at WARNING (error_log) and
     * never replaces the exception of $fn. A failed COMMIT throws (40000 or
     * 08007, see commit()). Inside an open transaction it throws 25001 and
     * does not run $fn.
     * @template T
     * @param callable(SmartWire): T $fn
     * @return T
     */
    public function transaction(callable $fn)
    {
        $this->beginTransaction();
        try {
            $result = $fn($this);
        } catch (\Throwable $e) {
            try {
                $this->rollBack();
            } catch (\Throwable $r) {
                error_log('SmartWire WARNING: the roll-back after a failed transaction() failed: '
                          . $r->getMessage());
            }
            throw $e;
        }
        $this->commit();
        return $result;
    }

    /** (#985) One libsmartwire transaction call: 0, or -1 with the error. */
    private function txCall(string $fn, string $what): void
    {
        $this->notices = [];
        $this->requireOpen();
        $this->afterCall(function () use ($fn, $what): void {
            if ((int) self::$ffi->$fn($this->conn) !== 0) {
                throw self::failure((string) self::cstr(self::$ffi->smartwire_error($this->conn)), $what, [],
                                    $this->libSqlState());
            }
        });
    }

    /**
     * (#175) The transaction state: TX_IDLE, TX_ACTIVE or TX_FAILED. NPS sends
     * no transaction status, so smartwire keeps it from the command tags and
     * errors. In TX_FAILED every statement except ROLLBACK throws SQLSTATE
     * 25P02 and is not sent; COMMIT sends ROLLBACK and throws SQLSTATE 40000.
     * A closed connection is TX_IDLE (the server rolls back an open
     * transaction when the session ends).
     */
    public function transactionStatus(): int
    {
        if ($this->conn === null) {
            return self::TX_IDLE;
        }
        return (int) self::$ffi->smartwire_transaction_status($this->conn);
    }

    /**
     * Run a query with '?' placeholders bound by smartwire's injection-safe
     * client-side interpolation (quotes doubled; NULL entry = SQL NULL).
     * (#235) $params must be a list. true binds as '1', false as '0', an
     * object with __toString() as its string. (#280) A float binds as the
     * shortest text that reads back as the same float, whatever the
     * 'precision' ini setting is; NAN, INF and -INF throw. An array, any other object
     * or a resource throws before anything is sent.
     * @param list<?scalar> $params
     * @return list<array<string,?string>> rows keyed by column name, as query()
     * @throws SmartWireException as query(), also for duplicate column names
     */
    public function queryParams(string $sql, array $params): array
    {
        return $this->queryResult($sql, $params)->getRows();
    }

    /**
     * (#235) Run a statement, with optional '?' parameters as queryParams(),
     * and return its whole result: getValues() gives each row as a list in
     * column order, getColumns() the names, getTag() and getUpdateCount()
     * the command tag and the count. Use it when two columns can have the
     * same name: query() and queryParams() key a row by name and throw then.
     * For a multi-statement text it gives the result that query() gives.
     * @param list<?scalar> $params
     */
    public function queryResult(string $sql, array $params = []): SmartWireResult
    {
        $ffi = self::$ffi;
        // (#175) Clear the notices of the previous call first, also when this
        // call is refused below before anything is sent.
        $this->notices = [];
        $this->requireOpen();
        self::refuseNulInSql($sql);
        $owned = [];
        try {
            // (#235) The try covers the parameter loop: a refused parameter
            // must also free the unmanaged buffers of the parameters before it.
            [$arr, $n] = $this->cParams($params, $owned);
            // Zero parameters means there is nothing to bind (FFI cannot make
            // a zero-size array): same statement, same result, plain query.
            return $this->afterCall(fn() => $this->collect($n === 0
                ? $ffi->smartwire_query($this->conn, $sql)
                : $ffi->smartwire_query_params($this->conn, $sql, $n, $arr), $sql));
        } finally {
            foreach ($owned as $buf) \FFI::free($buf);  // free the manual bufs
        }
    }

    /**
     * Build the C char*[] of the string-rendered parameters; null stays
     * NULL so smartwire emits SQL NULL. The per-parameter buffers go into
     * $owned: FFI does not copy them, so the caller frees them after the
     * call. Returns [array or null, count].
     * @return array{0: ?\FFI\CData, 1: int}
     */
    private function cParams(array $params, array &$owned): array
    {
        $n = count($params);
        if ($n === 0) {
            return [null, 0];
        }
        // (#235) Read $params[0..n-1] only from a list. A key such as 'x' or
        // a list that starts at 1 made $params[$i] a missing value, which
        // PHP reads as null: the value was sent as SQL NULL in silence.
        if (array_values($params) !== $params) {
            throw new SmartWireException(
                'the parameters must be a list (keys 0, 1, 2, ...); named or shifted keys are not supported');
        }
        return [self::fillParams($params, $owned, 0), $n];
    }

    /**
     * (#985) Fill a new C char*[] with the texts of $values (a list), each
     * in an unmanaged buffer added to $owned. $base numbers the values in
     * error texts (a batch passes the offset of the set).
     */
    private static function fillParams(array $values, array &$owned, int $base): \FFI\CData
    {
        $ffi = self::$ffi;
        $n = count($values);
        $arr = $ffi->new("char*[$n]");
        foreach ($values as $i => $p) {
            if ($p === null) {
                $arr[$i] = null;
                continue;
            }
            $s = self::paramText($p, $base + $i);
            // GH #4. PHP strings are length-counted and may contain NUL;
            // the C API below takes NUL-TERMINATED char*, so an embedded
            // NUL is where the two string models disagree. libsmartwire's
            // interpolation loop stops at the first NUL, so the parameter
            // would be silently TRUNCATED mid-value and a shortened literal
            // sent to the appliance -- no error, wrong query. This layer is
            // the only one that still knows the true byte length, so the
            // check has to happen here: by the time C sees a char* the
            // information is already gone. Refused, not escaped -- a NUL
            // has no representation in a Netezza string literal.
            if (strpos($s, "\0") !== false) {
                throw new SmartWireException(
                    'parameter value contains a NUL byte, which would truncate the query on the wire'
                );
            }
            $buf = $ffi->new('char[' . (strlen($s) + 1) . ']', false);
            $owned[] = $buf;
            \FFI::memcpy($buf, $s . "\0", strlen($s) + 1);
            $arr[$i] = $ffi->cast('char*', $buf);  // instance form (static is deprecated in PHP 8.3)
        }
        return $arr;
    }

    /**
     * (#985) Prepare a statement with '?' placeholders. libsmartwire
     * (smartwire_prepare()) checks the SQL text and finds the placeholders
     * ONCE, and sends nothing: NPS has no server-side prepare on this
     * protocol, so each execute binds the values on the client, as
     * queryParams() does (quotes doubled, NULL as NULL). Use it for a
     * statement that runs many times, and for executeBatch().
     * @throws SmartWireException for empty SQL or an unterminated literal,
     *         identifier or block comment
     */
    public function prepare(string $sql): SmartWireStatement
    {
        $this->requireOpen();
        self::refuseNulInSql($sql);
        $ffi = self::$ffi;
        $st = $ffi->smartwire_prepare($this->conn, $sql);
        if (self::isNullPtr($st)) {
            throw self::failure((string) self::cstr($ffi->smartwire_error($this->conn)), $sql, [],
                                $this->libSqlState());
        }
        // The statement calls back into this connection through $run, a
        // closure in the scope of this class: the C handles stay private.
        $run = function (string $op, ...$args) {
            return $this->$op(...$args);
        };
        return new SmartWireStatement($st, $sql, (int) $ffi->smartwire_stmt_nparams($st), $run);
    }

    /**
     * (#985) Run one INSERT, UPDATE or DELETE once for each parameter set:
     * $nz->executeBatch('INSERT INTO t VALUES (?, ?)', [[1, 'a'], [2, 'b']]).
     * libsmartwire (smartwire_execute_batch()) sends many sets in one
     * message (at most 1000 sets or 64 KiB of SQL text), so a batch takes
     * one round trip per message, not per set. NPS still runs each set as
     * its own statement; for a bulk load use an external table.
     * - No transaction open: BEGIN first, COMMIT at the end; a failure rolls
     *   back every set (all or nothing).
     * - A transaction open: the sets run in it; a failed set fails it, and
     *   you must roll it back.
     * - A failed transaction: nothing is sent (25P02).
     * @param list<list<?scalar>> $sets each set holds one value per placeholder
     * @return list<int> the row count of each set; updateCount() is the total
     * @throws SmartWireException on a failure; getFailedSet() names the set
     */
    public function executeBatch(string $sql, array $sets): array
    {
        $st = $this->prepare($sql);
        try {
            return $st->executeBatch($sets);
        } finally {
            $st->close();
        }
    }

    /** @internal (#985) SmartWireStatement::execute() */
    private function stmtExecute(\FFI\CData $st, string $sql, array $params): SmartWireResult
    {
        $this->notices = [];
        $this->requireOpen();
        $ffi = self::$ffi;
        $owned = [];
        try {
            [$arr, $n] = $this->cParams($params, $owned);
            return $this->afterCall(fn() => $this->collect(
                $ffi->smartwire_stmt_execute($this->conn, $st, $n, $arr), $sql));
        } finally {
            foreach ($owned as $buf) \FFI::free($buf);
        }
    }

    /** @internal (#985) SmartWireStatement::stream() and streamValues() */
    private function stmtStream(\FFI\CData $st, string $sql, array $params, bool $byName = true,
                                ?int $valueMode = null, ?\Closure $onEnd = null): \Generator
    {
        $ffi = self::$ffi;
        return $this->streamRows($sql, $params,
            fn($arr, int $n) => $ffi->smartwire_stmt_stream($this->conn, $st, $n, $arr), $byName, $valueMode, $onEnd);
    }

    /** @internal (#985) SmartWireStatement::executeBatch() */
    private function stmtBatch(\FFI\CData $st, string $sql, int $nparams, array $sets): array
    {
        $this->notices = [];
        $this->requireOpen();
        // C takes one flat array of nsets * nparams values and cannot see
        // where one set ends: a set with one value too few would shift every
        // later value into the wrong column and the wrong row. So check each
        // set here, before anything is sent.
        if (array_values($sets) !== $sets) {
            throw new SmartWireException('the parameter sets must be a list (keys 0, 1, 2, ...); nothing was sent');
        }
        $flat = [];
        foreach ($sets as $k => $set) {
            if (!is_array($set) || array_values($set) !== $set) {
                throw new SmartWireException(sprintf('parameter set %d is %s, not a list of values; nothing was sent',
                    $k + 1, is_array($set) ? 'an array with keys' : get_debug_type($set)));
            }
            if (count($set) !== $nparams) {
                throw new SmartWireException(sprintf(
                    'parameter set %d has %d values, but the statement has %d placeholders; nothing was sent',
                    $k + 1, count($set), $nparams));
            }
            foreach ($set as $v) {
                $flat[] = $v;
            }
        }
        $nsets = count($sets);
        if ($nsets === 0) {
            return [];      // no set, no statement: nothing to send
        }
        if ($nsets > 2147483647 || count($flat) > 2147483647) {
            throw new SmartWireException('too many parameter sets for one batch; nothing was sent');
        }
        $ffi = self::$ffi;
        $owned = [];
        try {
            $arr = $flat === [] ? null : self::fillParams($flat, $owned, 0);
            $counts = $ffi->new("long long[$nsets]");
            $failed = $ffi->new('int');
            return $this->afterCall(function () use ($ffi, $st, $sql, $nsets, $arr, $counts, $failed): array {
                if ((int) $ffi->smartwire_execute_batch($this->conn, $st, $nsets, $arr, $counts,
                                                         \FFI::addr($failed)) !== 0) {
                    $e = self::failure((string) self::cstr($ffi->smartwire_error($this->conn)), $sql, [],
                                       $this->libSqlState());
                    throw new SmartWireException($e->getMessage(), $e->getSqlState(), [], null,
                                                 $failed->cdata > 0 ? (int) $failed->cdata : null);
                }
                $out = [];
                for ($i = 0; $i < $nsets; $i++) {
                    $out[] = (int) $counts[$i];
                }
                return $out;
            });
        } finally {
            foreach ($owned as $buf) \FFI::free($buf);
        }
    }

    /** @internal (#985) SmartWireStatement::close() */
    private static function stmtFree(\FFI\CData $st): void
    {
        self::$ffi->smartwire_stmt_free($st);
    }

    /**
     * (#985) Give typed values: with true, query(), queryParams(),
     * queryResult(), queryMulti(), stream() and prepared statements give
     *   - int for BYTEINT, SMALLINT, INTEGER and BIGINT,
     *   - float for REAL and DOUBLE PRECISION,
     *   - bool for BOOLEAN,
     *   - \DateTimeImmutable in UTC for DATE (time 00:00:00) and TIMESTAMP
     *     (with microseconds); the year is astronomical (44 BC is -43).
     *     UTC, because NPS sends no zone: the wall-clock value is kept as is.
     * NUMERIC stays exact decimal text (PHP has no decimal type). TIME,
     * TIME WITH TIME ZONE, INTERVAL, the character types and the binary
     * types stay strings. null is SQL NULL. libsmartwire converts each value
     * (smartwire_get_int64() and so on); a value that does not convert
     * exactly throws, never a zero. Default false: every value is a string.
     */
    public function setTypedFetch(bool $on): void
    {
        $this->valueMode = $on ? self::VALUES_TYPED : self::VALUES_TEXT;
    }

    /** (#985) True when setTypedFetch(true) is in effect. */
    public function typedFetch(): bool
    {
        return $this->valueMode === self::VALUES_TYPED;
    }

    /**
     * @internal (#985) Run $fn with the value mode $mode (VALUES_*), then
     * restore the mode of the connection. The PDO layer reads scalars, but
     * it must not change what getSmartWire()->query() gives to other code
     * on the same connection. Only for buffered calls: a stream takes its
     * mode as an argument, because its rows are read after $fn returns.
     */
    public function withValueMode(int $mode, callable $fn)
    {
        $saved = $this->valueMode;
        $this->valueMode = $mode;
        try {
            return $fn();
        } finally {
            $this->valueMode = $saved;
        }
    }

    /** DDL/DML helper: the affected-row count (0 when the tag carries none). For a text with several statements it is the total of the INSERT, UPDATE and DELETE counts (#635). */
    public function execute(string $sql): int
    {
        // queryResult(), not query(): execute() discards the rows, so two
        // columns with the same name are no error here (#235).
        $this->queryResult($sql);
        return max(0, $this->updateCount());
    }

    /**
     * (#134) The TLS session of this connection, or null when it is not TLS
     * (or the connection is closed):
     * ['protocol' => 'TLSv1.2', 'cipher' => 'AES256-SHA256',
     *  'forward_secret' => false]. forward_secret is true for TLS 1.3 and
     * TLS 1.2 ECDHE/DHE, false for a static RSA key exchange.
     * @return array{protocol: string, cipher: string, forward_secret: bool}|null
     */
    public function tlsInfo(): ?array
    {
        if ($this->conn === null) {
            return null;
        }
        $ffi = self::$ffi;
        $fs = (int) $ffi->smartwire_tls_forward_secret($this->conn);
        if ($fs < 0) {
            return null;
        }
        return [
            'protocol' => (string) self::cstr($ffi->smartwire_tls_protocol($this->conn)),
            'cipher' => (string) self::cstr($ffi->smartwire_tls_cipher($this->conn)),
            'forward_secret' => $fs === 1,
        ];
    }

    /** Affected-row count of the last call: the total of its INSERT, UPDATE and DELETE counts (#635); -1 if none. */
    public function updateCount(): int
    {
        $this->requireOpen();
        return (int) self::$ffi->smartwire_update_count($this->conn);
    }

    /**
     * (#235) Throw "connection closed" after close(). close() sets the handle
     * to null, and libsmartwire functions such as smartwire_error() and
     * smartwire_update_count() read through the handle without a NULL check:
     * a NULL handle crashed PHP with a segmentation fault. Every method that
     * passes the handle to C calls this first.
     */
    private function requireOpen(): void
    {
        if ($this->conn === null) {
            throw new SmartWireException('connection closed');
        }
    }

    /**
     * (#235) Refuse SQL text with a NUL byte before anything is sent. FFI
     * passes a PHP string to a `const char *` parameter as is, and
     * libsmartwire reads it only to the first NUL: "SELECT 1 AS a\0, 2 AS b"
     * ran as "SELECT 1 AS a" with no error, and queryMulti() dropped every
     * statement after the NUL. The C API takes no length, so this layer is
     * the last one that knows the true length. A NUL has no meaning in NPS
     * SQL text, so a refusal loses nothing.
     */
    private static function refuseNulInSql(string $sql): void
    {
        if (strpos($sql, "\0") !== false) {
            throw new SmartWireException(
                'the SQL text contains a NUL byte at offset ' . strpos($sql, "\0")
                . ', which would truncate the statement on the wire; nothing was sent'
            );
        }
    }

    public function close(): void
    {
        if ($this->conn !== null) {
            self::$ffi->smartwire_close($this->conn);
            $this->conn = null;
        }
    }

    /** Turn a smartwire smartwire_result* into a SmartWireResult and free it; throw on NULL. */
    private function collect($res, string $sql): SmartWireResult
    {
        // A failed statement returns a NULL smartwire_result*, which PHP FFI may
        // surface as either PHP null or a CData NULL pointer — treat both as
        // the error signal and read smartwire's message.
        if (self::isNullPtr($res)) {
            throw self::failure((string) self::cstr(self::$ffi->smartwire_error($this->conn)), $sql, [],
                                $this->libSqlState());
        }
        return $this->toResult($res);
    }

    /** (#817) The SQLSTATE that libsmartwire gives for the last error ("" = none). */
    private function libSqlState(): ?string
    {
        return $this->conn === null ? null : self::cstr(self::$ffi->smartwire_sqlstate($this->conn));
    }

    /**
     * (#816) The values of row $r of a smartwire_result*, by column position.
     * (#985) $mode VALUES_SCALAR or VALUES_TYPED converts by the type OID in
     * $oids.
     */
    private static function rowValues($res, int $r, int $ncols, int $mode = self::VALUES_TEXT,
                                      array $oids = []): array
    {
        $ffi = self::$ffi;
        $row = [];
        for ($c = 0; $c < $ncols; $c++) {
            // (#532) smartwire_value is declared as void*, so PHP never
            // converts it to a string at the first NUL byte. The byte
            // length comes from smartwire_value_len(): a VARBINARY
            // x'00ff00' must not become "". NULL (SQL NULL) is null.
            $v = $ffi->smartwire_value($res, $r, $c);
            $len = $ffi->smartwire_value_len($res, $r, $c);
            if ($v === null || \FFI::isNull($v) || $len < 0) {
                $row[] = null;
                continue;
            }
            $text = $len === 0 ? '' : \FFI::string($v, (int) $len);
            $row[] = $mode === self::VALUES_TEXT ? $text
                : self::typedValue($res, $r, $c, $oids[$c] ?? 0, $text, $mode === self::VALUES_TYPED);
        }
        return $row;
    }

    /** @var array<string, \FFI\CData> (#985) out buffers of the typed accessors */
    private static array $outBufs = [];
    private static ?\DateTimeImmutable $utcEpoch = null;

    /**
     * (#985) One non-null value as a PHP type, by its type OID. The C
     * accessor converts the text form; SMARTWIRE_ECONVERT (-2) throws, so a
     * value that does not convert is never a zero.
     */
    private static function typedValue($res, int $r, int $c, int $oid, string $text, bool $dates)
    {
        $ffi = self::$ffi;
        switch ($oid) {
            case 20: case 21: case 23: case 2500:   // BIGINT, SMALLINT, INTEGER, BYTEINT
                $out = self::$outBufs['i64'] ??= $ffi->new('long long');
                $rc = (int) $ffi->smartwire_get_int64($res, $r, $c, \FFI::addr($out));
                break;
            case 700: case 701:                     // REAL, DOUBLE PRECISION
                $out = self::$outBufs['dbl'] ??= $ffi->new('double');
                $rc = (int) $ffi->smartwire_get_double($res, $r, $c, \FFI::addr($out));
                break;
            case 16:                                // BOOLEAN
                $out = self::$outBufs['int'] ??= $ffi->new('int');
                $rc = (int) $ffi->smartwire_get_bool($res, $r, $c, \FFI::addr($out));
                break;
            // DATE, TIMESTAMP. NPS 7.2 and 11.2 send TIMESTAMP with OID 1184
            // (measured 2026-12-11), not 1114; both are mapped.
            case 1082: case 1114: case 1184:
                if (!$dates) {
                    return $text;
                }
                $out = self::$outBufs['dt'] ??= $ffi->new('smartwire_datetime');
                $rc = (int) $ffi->smartwire_get_datetime($res, $r, $c, \FFI::addr($out), \FFI::sizeof($out));
                break;
            default:
                return $text;
        }
        if ($rc !== 0) {
            throw new SmartWireException(sprintf(
                'column %d: the value %s does not convert to a PHP value of its type (OID %d, accessor code %d)',
                $c + 1, var_export($text, true), $oid, $rc));
        }
        switch ($oid) {
            case 16:
                return $out->cdata !== 0;
            case 700: case 701:
                return (float) $out->cdata;
            case 1082: case 1114: case 1184:
                // setDate() takes year 0 and negative years; the zone is UTC
                // so no daylight-saving gap can move the wall-clock time.
                self::$utcEpoch ??= new \DateTimeImmutable('1970-01-01 00:00:00', new \DateTimeZone('UTC'));
                $base = self::$utcEpoch;
                if ($out->has_offset) {
                    // A value with its own offset keeps it.
                    $o = (int) $out->offset_seconds;
                    $base = $base->setTimezone(new \DateTimeZone(sprintf('%s%02d:%02d', $o < 0 ? '-' : '+',
                                                                          intdiv(abs($o), 3600), intdiv(abs($o) % 3600, 60))));
                }
                return $base
                    ->setDate($out->year, $out->month, $out->day)
                    ->setTime($out->hour, $out->minute, $out->second, $out->microsecond);
            default:
                return (int) $out->cdata;
        }
    }

    /** (#175) Copy one smartwire_result* into a SmartWireResult and free it. */
    private function toResult($res): SmartWireResult
    {
        $ffi = self::$ffi;
        try {
            $ncols = $ffi->smartwire_ncols($res);
            $nrows = $ffi->smartwire_nrows($res);
            $names = [];
            $oids = [];
            for ($c = 0; $c < $ncols; $c++) {
                $names[$c] = self::cstr($ffi->smartwire_col_name($res, $c));
                $oids[$c] = (int) $ffi->smartwire_col_oid($res, $c);
            }
            // (#235) Keep the values by position. A row keyed by name kept
            // only the last of two columns with the same name, in silence.
            $rows = [];
            for ($r = 0; $r < $nrows; $r++) {
                $rows[] = self::rowValues($res, $r, $ncols, $this->valueMode, $oids);
            }
            return new SmartWireResult($rows, $names, self::cstr($ffi->smartwire_result_tag($res)),
                                       (int) $ffi->smartwire_result_update_count($res), $oids);
        } finally {
            $ffi->smartwire_result_free($res);
        }
    }

    /**
     * (#175) Run one query call, then take its notices and give them to the
     * notice handler. The finally block runs after the C call has returned,
     * so smartwire has read to ReadyForQuery and set the transaction state
     * before any user code runs. The handler is PHP code called from PHP,
     * never an FFI callback: a PHP exception thrown out of an FFI callback is
     * a fatal error, which would leave the C connection marked busy.
     */
    private function afterCall(callable $call)
    {
        try {
            return $call();
        } finally {
            $this->takeNotices();
        }
    }

    private function takeNotices(): void
    {
        $notices = [];
        if ($this->conn !== null) {
            $ffi = self::$ffi;
            $n = (int) $ffi->smartwire_notice_count($this->conn);
            for ($i = 0; $i < $n; $i++) {
                $t = self::cstr($ffi->smartwire_notice($this->conn, $i));
                if ($t !== null) {
                    $notices[] = $t;
                }
            }
        }
        $this->notices = $notices;
        $handler = $this->noticeHandler;
        if ($handler === null) {
            return;
        }
        foreach ($notices as $t) {
            try {
                $handler($t);
            } catch (\Throwable $e) {
                // A user handler never replaces the server error and never
                // skips the state update. error_log, not trigger_error: a
                // framework error handler can turn a PHP warning into an
                // exception, which would escape from here.
                error_log('SmartWire WARNING: the notice handler threw '
                          . get_class($e) . ': ' . $e->getMessage());
            }
        }
    }

    /**
     * (#175) The exact error texts that libsmartwire itself writes for a
     * failed transaction (smartwire.c: SW_ABORTED_MSG and the COMMIT
     * refusal), mapped to their SQLSTATE. The match is on the WHOLE text, not
     * a search: a server error message can hold user data (a value in a
     * constraint error), so "SQLSTATE 25P02" inside it must never set a
     * driver state. NPS server errors start with "ERROR:", so they never
     * equal one of these texts.
     */
    private const DRIVER_SQLSTATES = [
        'the transaction is aborted because an earlier statement failed; roll back (SQLSTATE 25P02)' => '25P02',
        'the server ignored the statement: the transaction is aborted because an earlier statement failed; roll back (SQLSTATE 25P02)' => '25P02',
        'the transaction was rolled back, not committed: a statement in it failed (SQLSTATE 40000)' => '40000',
        // (#286, C #251) the server answered COMMIT with the tag ROLLBACK
        'the transaction was rolled back, not committed: the server answered COMMIT with ROLLBACK (SQLSTATE 40000)' => '40000',
    ];

    /**
     * (#286) The libsmartwire texts that end with a variable tail: the NPS
     * notice (C #282) or the cause of the broken read (C #251). A whole-text
     * match cannot see them, so getSqlState() was null and a caller could
     * not tell "rolled back" from "outcome unknown". Match the driver part
     * as a PREFIX, up to and with the ': ' that starts the tail. The prefix
     * is still safe from server text: every NPS server error starts with
     * "ERROR:", so a server text never starts with one of these prefixes.
     */
    private const DRIVER_SQLSTATE_PREFIXES = [
        'the transaction was rolled back, not committed: the server ignored COMMIT (SQLSTATE 40000): ' => '40000',
        'commit outcome unknown: the answer to COMMIT broke off (SQLSTATE 08007): ' => '08007',
    ];

    /** (#175) A SmartWireException with the SQLSTATE of a libsmartwire transaction error. */
    private static function failure(string $err, string $sql, array $results,
                                    ?string $libState = null): SmartWireException
    {
        // (#656) libsmartwire names its C function; a PHP user sets the
        // option with setUnloadOverwrite(), so the message names that.
        $err = str_replace('smartwire_set_unload_overwrite(conn, 1)', 'setUnloadOverwrite(true)', $err);
        $state = self::DRIVER_SQLSTATES[$err] ?? null;
        if ($state === null) {
            foreach (self::DRIVER_SQLSTATE_PREFIXES as $prefix => $s) {
                if (str_starts_with($err, $prefix)) {
                    $state = $s;
                    break;
                }
            }
        }
        // (#817) A server error: the SQLSTATE that libsmartwire mapped from
        // the server text (smartwire_sqlstate(); "" = no rule matched).
        if ($state === null && $libState !== null && $libState !== '') {
            $state = $libState;
        }
        return new SmartWireException("$err (sql: $sql)", $state, $results);
    }

    /**
     * (#235) The text of one non-null parameter value. libsmartwire sends it
     * as a quoted string literal and NPS converts it to the column type.
     * - false is '0' and true is '1'. (string) false is '', which NPS
     *   refuses for a boolean ("Bad boolean external representation ''")
     *   and which is a wrong value for a text column. '0' is a valid
     *   boolean and integer literal, as '1' is for true.
     * - An object with __toString() is its string, as PHP casts it.
     * - An array, an object without __toString() and a resource are
     *   refused. (string) of an array is the text "Array" plus a PHP
     *   warning, and it was sent as data. There is no array binding.
     */
    private static function paramText($p, int $i): string
    {
        if ($p === false) {
            return '0';
        }
        if (is_float($p)) {
            return self::floatText($p, $i);
        }
        if (is_scalar($p)) {
            return (string) $p;
        }
        if (is_object($p) && method_exists($p, '__toString')) {
            return (string) $p;
        }
        throw new SmartWireException(sprintf(
            'parameter %d is %s; only null, bool, int, float, string and objects with '
            . '__toString() can be bound (there is no array binding)',
            $i + 1, get_debug_type($p)));
    }

    /**
     * (#280) The shortest text that reads back as exactly the same float.
     * (string) $p obeys the 'precision' ini setting (14 digits by default),
     * so 1.2345678901234567 was sent as '1.2345678901235' and a different
     * number was stored with no error. var_export() and json_encode() obey
     * 'serialize_precision', which an application can change too. So this
     * function uses no ini setting: sprintf('%.Ne') is not locale aware and
     * gives N+1 significant digits, and the loop takes the fewest digits that
     * read back as $p (17 digits always do for an IEEE double).
     * The layout is the one that (string) gives: plain decimals for an
     * exponent from -4 to 14, so 3.0 is '3' and an integer column accepts
     * it, else a mantissa and 'E+NN'.
     * NAN, INF and -INF have no NPS numeric literal: refuse them before
     * anything is sent, as the other smartwire drivers do (#93).
     */
    private static function floatText(float $p, int $i): string
    {
        if (!is_finite($p)) {
            throw new SmartWireException(sprintf(
                'parameter %d is %s; only a finite float can be bound (NPS has no literal for NaN or infinity)',
                $i + 1, is_nan($p) ? 'NAN' : ($p > 0 ? 'INF' : '-INF')));
        }
        if ($p == 0.0) {
            // sprintf('%e') drops the sign of -0.0; 1/-0.0 is -INF.
            return fdiv(1.0, $p) < 0 ? '-0' : '0';
        }
        for ($digits = 1; $digits <= 17; $digits++) {
            $e = sprintf('%.' . ($digits - 1) . 'e', $p);
            if ((float) $e === $p) {
                break;
            }
        }
        // $e is "-d.ddde+N" or "de-N": split it into sign, digits, exponent.
        if (!preg_match('/^(-?)(\d)(?:\.(\d+))?e([+-]\d+)$/', $e, $m)) {
            throw new SmartWireException("parameter " . ($i + 1) . ": cannot render the float as a literal ($e)");
        }
        $sign = $m[1];
        $mant = rtrim($m[2] . ($m[3] ?? ''), '0');
        $exp = (int) $m[4];
        if ($exp >= -4 && $exp < 15) {
            if ($exp < 0) {
                $text = '0.' . str_repeat('0', -$exp - 1) . $mant;
            } else {
                $int = str_pad(substr($mant, 0, $exp + 1), $exp + 1, '0');
                $frac = substr($mant, $exp + 1);
                $text = $int . ($frac !== '' ? '.' . $frac : '');
            }
        } else {
            $text = $mant[0] . '.' . (strlen($mant) > 1 ? substr($mant, 1) : '0')
                  . 'E' . ($exp < 0 ? '-' : '+') . abs($exp);
        }
        $text = $sign . $text;
        // A last check: a text that does not read back is never sent.
        if ((float) $text !== $p) {
            throw new SmartWireException("parameter " . ($i + 1) . ": the float text $text does not read back exactly");
        }
        return $text;
    }

    private static function isNullPtr($p): bool
    {
        return $p === null || \FFI::isNull($p);
    }

    /**
     * Normalise a smartwire `const char *` return to PHP string|null. PHP 8.0's
     * FFI auto-converts char* returns to PHP string (NULL → null); other
     * builds return an FFI\CData pointer. Handle both so the driver is
     * portable across PHP FFI versions.
     */
    private static function cstr($v): ?string
    {
        if ($v === null) return null;                 // NULL char* (auto-converted)
        if (is_string($v)) return $v;                 // non-null (auto-converted)
        return \FFI::isNull($v) ? null : \FFI::string($v);  // CData pointer
    }
}

/*
 * (#985) PDO-compatible classes. A real PDO driver ("new PDO('smartwire:...')")
 * must be a compiled C extension, built for each PHP minor version, each
 * thread-safety build and each platform, which the SmartWire packages cannot
 * ship next to a pure-PHP FFI driver. These userland classes EXTEND \PDO and
 * \PDOStatement instead, so code that type-hints \PDO or \PDOStatement
 * accepts them, and they keep the PDO contract: the same methods, fetch
 * modes, attributes, error modes and PDOException with the SQLSTATE as its
 * code. They do not call the \PDO constructor: no PDO driver is registered.
 * They need ext-pdo (in every common PHP build; RHEL: the php-pdo package);
 * without it, the classes do not exist and the SmartWire API still works.
 */
if (\class_exists(\PDO::class)) {

/**
 * (#985) The PDOException of SmartWirePDO: getCode() is the SQLSTATE
 * ('HY000' when libsmartwire names none), errorInfo is [SQLSTATE, null,
 * message], and getPrevious() is the SmartWireException, when there is one.
 */
class SmartWirePDOException extends \PDOException
{
    public function __construct(string $message, string $sqlState, ?\Throwable $previous = null)
    {
        parent::__construct("SQLSTATE[$sqlState]: $message", 0, $previous);
        // PDOException keeps the SQLSTATE string in $code (PDO does the same).
        $this->code = $sqlState;
        $this->errorInfo = [$sqlState, null, $message];
    }
}

/**
 * (#985) The PDOStatement of SmartWirePDO. A buffered statement (the
 * default) reads the whole result at execute(), as pdo_pgsql does; with
 * SmartWirePDO::ATTR_UNBUFFERED it reads one row from the socket per
 * fetch() (flat memory), and the connection takes no other statement until
 * the last row or closeCursor(). closeCursor() before the end reads the rest
 * of the answer with no cancel (NPS 7.2 restarts when a client closes its
 * socket under a running statement); call
 * $pdo->getSmartWire()->cancel() between two fetch() calls to stop it.
 * A statement without parameters reads every rowset of a multi-statement
 * text (nextRowset()); with parameters it gives the result of the last
 * statement that returns rows, as SmartWire::queryParams().
 */
class SmartWirePDOStatement extends \PDOStatement
{
    private SmartWirePDO $pdo;
    private SmartWire $nz;
    private SmartWireStatement $st;
    private string $sql;
    /** @var list<string>|null */
    private ?array $names;
    private int $count;
    private bool $unbuffered;
    /** @var array<int|string, array{0: mixed, 1: int}> */
    private array $bound = [];
    /** @var array<int|string, array{0: mixed, 1: int}> by reference */
    private array $boundRefs = [];
    /** @var array<int|string, mixed> bindColumn() references */
    private array $boundCols = [];
    private array $fetchMode;
    private array $errorInfo = ['00000', null, null];
    private array $attrs = [];

    /** @var list<SmartWireResult> buffered rowsets */
    private array $results = [];
    private int $rowset = 0;
    private int $pos = 0;
    private ?\Generator $gen = null;
    private array $cols = [];
    private array $types = [];
    private int $streamed = 0;
    private bool $executed = false;
    /**
     * The end of the current unbuffered result: {count, error, state}. The
     * stream writes it when it closes. A small object, not a closure on
     * $this: a cycle statement -> stream -> statement would keep the stream
     * open (and the connection busy) until the cycle collector runs.
     */
    private ?\stdClass $end = null;

    /** fetch() and fetchAll() default: PDO::FETCH_DEFAULT, which PHP 8.0.0 to 8.0.6 do not define. */
    private const FETCH_DEFAULT = 0;

    /**
     * @internal SmartWirePDO::prepare() calls this before the constructor
     * of a subclass (ATTR_STATEMENT_CLASS), as PDO does.
     */
    private function init(SmartWirePDO $pdo, SmartWire $nz, string $query, SmartWireStatement $st,
                          ?array $names, int $count, bool $unbuffered): void
    {
        $this->pdo = $pdo;
        $this->nz = $nz;
        $this->sql = $query;
        $this->st = $st;
        $this->names = $names;
        $this->count = $count;
        $this->unbuffered = $unbuffered;
        $this->fetchMode = [$pdo->attr(\PDO::ATTR_DEFAULT_FETCH_MODE)];
        try {
            $this->queryString = $query;
        } catch (\Error $e) {
            // PHP 8.0 makes queryString read-only for a userland subclass;
            // getQueryString() gives the text on every PHP version.
        }
    }

    /** The SQL text as prepared (queryString is read-only on PHP 8.0). */
    public function getQueryString(): string
    {
        return $this->sql;
    }

    private function fail(\Throwable $e): bool
    {
        $this->errorInfo = SmartWirePDO::infoOf($e);
        return $this->pdo->fail($e);
    }

    private function ok(): void
    {
        $this->errorInfo = ['00000', null, null];
        $this->pdo->clearError();
    }

    public function errorCode(): ?string
    {
        return $this->errorInfo[0];
    }

    public function errorInfo(): array
    {
        return $this->errorInfo;
    }

    /** A parameter key: 1-based int for '?', the name without ':' for :name. */
    private function key($param)
    {
        if ($this->names === null) {
            if (!is_int($param) || $param < 1 || $param > $this->count) {
                throw new SmartWirePDOException('Invalid parameter number: ' . var_export($param, true)
                    . " (the statement has {$this->count} '?' placeholders, numbered from 1)", 'HY093');
            }
            return $param;
        }
        $name = ltrim((string) $param, ':');
        if (!in_array($name, $this->names, true)) {
            throw new SmartWirePDOException("Invalid parameter number: parameter :$name was not defined", 'HY093');
        }
        return $name;
    }

    public function bindValue(string|int $param, mixed $value, int $type = \PDO::PARAM_STR): bool
    {
        try {
            $k = $this->key($param);
            unset($this->boundRefs[$k]);
            $this->bound[$k] = [$value, $type];
            return true;
        } catch (SmartWirePDOException $e) {
            return $this->fail($e);
        }
    }

    public function bindParam(string|int $param, mixed &$var, int $type = \PDO::PARAM_STR, int $maxLength = 0,
                              mixed $driverOptions = null): bool
    {
        try {
            $k = $this->key($param);
            unset($this->bound[$k]);
            $this->boundRefs[$k] = [&$var, $type];
            return true;
        } catch (SmartWirePDOException $e) {
            return $this->fail($e);
        }
    }

    public function bindColumn(string|int $column, mixed &$var, int $type = \PDO::PARAM_STR, int $maxLength = 0,
                               mixed $driverOptions = null): bool
    {
        $this->boundCols[$column] = &$var;
        return true;
    }

    /** The value of one bound parameter, by its PDO type. */
    private static function paramValue($value, int $type)
    {
        if ($value === null || ($type & ~\PDO::PARAM_INPUT_OUTPUT) === \PDO::PARAM_NULL) {
            return null;
        }
        switch ($type & ~\PDO::PARAM_INPUT_OUTPUT) {
            case \PDO::PARAM_BOOL:
                return (bool) $value;
            case \PDO::PARAM_INT:
                return is_bool($value) ? (int) $value : $value;
            case \PDO::PARAM_LOB:
                if (is_resource($value)) {
                    $s = stream_get_contents($value);
                    if ($s === false) {
                        throw new SmartWirePDOException('PARAM_LOB: the stream could not be read', 'HY000');
                    }
                    return $s;
                }
                return $value;
        }
        return $value;
    }

    /** The values in placeholder order. */
    private function paramList(?array $params): array
    {
        if ($params !== null) {
            // execute($params) replaces every binding, as in PDO.
            $byKey = [];
            if ($this->names === null) {
                if (array_values($params) !== $params || count($params) !== $this->count) {
                    throw new SmartWirePDOException(sprintf('Invalid parameter number: %d values for %d placeholders',
                        count($params), $this->count), 'HY093');
                }
                return array_values($params);
            }
            foreach ($params as $k => $v) {
                $name = ltrim((string) $k, ':');
                if (!in_array($name, $this->names, true)) {
                    throw new SmartWirePDOException("Invalid parameter number: parameter :$name was not defined",
                                                    'HY093');
                }
                $byKey[$name] = $v;
            }
        } else {
            $byKey = [];
            foreach ($this->bound as $k => [$v, $t]) {
                $byKey[$k] = self::paramValue($v, $t);
            }
            foreach ($this->boundRefs as $k => $ref) {
                $byKey[$k] = self::paramValue($ref[0], $ref[1]);
            }
        }
        $out = [];
        if ($this->names === null) {
            for ($i = 1; $i <= $this->count; $i++) {
                if (!array_key_exists($i, $byKey)) {
                    throw new SmartWirePDOException("Invalid parameter number: parameter $i was not bound", 'HY093');
                }
                $out[] = $byKey[$i];
            }
            return $out;
        }
        foreach ($this->names as $name) {
            if (!array_key_exists($name, $byKey)) {
                throw new SmartWirePDOException("Invalid parameter number: parameter :$name was not bound", 'HY093');
            }
            $out[] = $byKey[$name];
        }
        return $out;
    }

    /** The value mode of this statement: scalars unless ATTR_STRINGIFY_FETCHES. */
    private function valueMode(): int
    {
        return $this->pdo->attr(\PDO::ATTR_STRINGIFY_FETCHES) ? SmartWire::VALUES_TEXT : SmartWire::VALUES_SCALAR;
    }

    public function execute(?array $params = null): bool
    {
        try {
            $values = $this->paramList($params);
            // The rest of an earlier unbuffered result must be read first.
            // A failed drain fails this execute(): the connection is not
            // ready, and the next statement must not run on it in silence.
            $drain = $this->endResult();
            if ($drain !== null) {
                throw $drain;
            }
            $mode = $this->valueMode();
            if ($this->unbuffered) {
                // The stream writes the end of the result into $end: the
                // update count of THIS statement, and a failed drain.
                $end = $this->end = (object) ['count' => null, 'error' => null, 'state' => null];
                $this->gen = $this->st->streamValues($values, $mode,
                    static function (int $rc, int $count, ?string $error, ?string $state) use ($end): void {
                        $end->count = $count;
                        $end->error = $error;
                        $end->state = $state;
                    });
                // Start the generator: it sends the SQL and reads to the row
                // descriptor, so a statement error fails execute(), as in PDO.
                $meta = $this->gen->current();
                if ($this->gen->key() !== 'meta') {
                    throw new SmartWirePDOException('internal error: the stream gave no column list', 'HY000');
                }
                [$this->cols, $this->types] = $meta;
                $this->gen->next();
            } else {
                $this->results = $this->nz->withValueMode($mode, fn() => $values === [] && $this->count === 0
                    ? $this->nz->queryMulti($this->st->getSql())
                    : [$this->st->execute($values)]);
                $this->setRowset(0);
            }
            $this->executed = true;
            $this->ok();
            return true;
        } catch (SmartWireException | SmartWirePDOException $e) {
            $this->gen = null;
            return $this->fail($e);
        }
    }

    private function setRowset(int $i): void
    {
        $this->rowset = $i;
        $this->pos = 0;
        $r = $this->results[$i];
        $this->cols = $r->getColumns();
        $this->types = $r->getColumnTypes();
    }

    /** The next row as a list, or null at the end. */
    private function nextValues(): ?array
    {
        if ($this->gen !== null) {
            if (!$this->gen->valid()) {
                $this->gen = null;
                return null;
            }
            $row = $this->gen->current();
            $this->gen->next();
            $this->streamed++;
            return $row;
        }
        if ($this->results === []) {
            return null;
        }
        $vals = $this->results[$this->rowset]->getValues();
        return $vals[$this->pos++] ?? null;
    }

    /** Column names after ATTR_CASE. */
    private function names(): array
    {
        $case = $this->pdo->attr(\PDO::ATTR_CASE);
        return array_map(fn($n) => $case === \PDO::CASE_LOWER ? strtolower($n)
            : ($case === \PDO::CASE_UPPER ? strtoupper($n) : $n), $this->cols);
    }

    /** Values after ATTR_ORACLE_NULLS. */
    private function nulls(array $row): array
    {
        $on = $this->pdo->attr(\PDO::ATTR_ORACLE_NULLS);
        if ($on === \PDO::NULL_EMPTY_STRING) {
            return array_map(fn($v) => $v === '' ? null : $v, $row);
        }
        if ($on === \PDO::NULL_TO_STRING) {
            return array_map(fn($v) => $v ?? '', $row);
        }
        return $row;
    }

    /** One row in a fetch mode; $args are the setFetchMode() arguments. */
    private function shape(array $row, int $mode, array $args)
    {
        $names = $this->names();
        switch ($mode & ~(\PDO::FETCH_PROPS_LATE)) {
            case \PDO::FETCH_ASSOC:
                return array_combine($names, $row);
            case \PDO::FETCH_NUM:
                return $row;
            case \PDO::FETCH_BOTH:
                $out = [];
                foreach ($row as $i => $v) {
                    $out[$names[$i]] = $v;
                    $out[$i] = $v;
                }
                return $out;
            case \PDO::FETCH_NAMED:
                // Two columns with one name give a list of both values.
                $out = [];
                $multi = [];
                foreach ($row as $i => $v) {
                    $n = $names[$i];
                    if (!array_key_exists($n, $out)) {
                        $out[$n] = $v;
                    } elseif (isset($multi[$n])) {
                        $out[$n][] = $v;
                    } else {
                        $out[$n] = [$out[$n], $v];
                        $multi[$n] = true;
                    }
                }
                return $out;
            case \PDO::FETCH_OBJ:
                return (object) array_combine($names, $row);
            case \PDO::FETCH_COLUMN:
                $c = (int) ($args[0] ?? 0);
                if (!array_key_exists($c, $row)) {
                    throw new SmartWirePDOException("Invalid column index $c", 'HY000');
                }
                return $row[$c];
            case \PDO::FETCH_CLASS:
                $class = $args[0] ?? \stdClass::class;
                $ctor = $args[1] ?? [];
                $ref = new \ReflectionClass($class);
                $obj = $ref->newInstanceWithoutConstructor();
                $late = ($mode & \PDO::FETCH_PROPS_LATE) !== 0;
                $ctorFn = $ref->getConstructor();
                if ($late && $ctorFn) {
                    $ctorFn->invokeArgs($obj, $ctor);
                }
                self::setProps($obj, $class, array_combine($names, $row));
                if (!$late && $ctorFn) {
                    $ctorFn->invokeArgs($obj, $ctor);
                }
                return $obj;
            case \PDO::FETCH_INTO:
                $obj = $args[0] ?? null;
                if (!is_object($obj)) {
                    throw new SmartWirePDOException('FETCH_INTO needs an object (setFetchMode(FETCH_INTO, $obj))', 'HY000');
                }
                self::setProps($obj, get_class($obj), array_combine($names, $row));
                return $obj;
            case \PDO::FETCH_BOUND:
                foreach ($this->boundCols as $col => &$var) {
                    $i = is_int($col) ? $col - 1 : array_search($col, $names, true);
                    if ($i === false || !array_key_exists($i, $row)) {
                        throw new SmartWirePDOException("bindColumn(): no column " . var_export($col, true), 'HY000');
                    }
                    $var = $row[$i];
                }
                unset($var);
                return true;
        }
        throw new SmartWirePDOException("fetch mode $mode is not supported", 'IM001');
    }

    /** Set properties as PDO does: also private and protected ones of $class. */
    private static function setProps(object $obj, string $class, array $props): void
    {
        if ((new \ReflectionClass($class))->isInternal()) {
            // stdClass and other internal classes: no private scope to enter.
            foreach ($props as $k => $v) {
                $obj->$k = $v;
            }
            return;
        }
        $set = function (array $props) {
            foreach ($props as $k => $v) {
                $this->$k = $v;
            }
        };
        \Closure::bind($set, $obj, $class)($props);
    }

    private function mode(int $mode): array
    {
        if ($mode === self::FETCH_DEFAULT) {
            return $this->fetchMode;
        }
        return [$mode];
    }

    public function fetch(int $mode = self::FETCH_DEFAULT, int $cursorOrientation = \PDO::FETCH_ORI_NEXT,
                          int $cursorOffset = 0): mixed
    {
        try {
            if ($cursorOrientation !== \PDO::FETCH_ORI_NEXT) {
                throw new SmartWirePDOException('scrollable cursors are not supported: only FETCH_ORI_NEXT', 'IM001');
            }
            $m = $this->mode($mode);
            if (in_array($m[0] & 0xFFFF, [\PDO::FETCH_LAZY, \PDO::FETCH_KEY_PAIR, \PDO::FETCH_FUNC], true)) {
                throw new SmartWirePDOException('fetch(): mode ' . $m[0] . ' is not supported here'
                    . ($m[0] === \PDO::FETCH_LAZY ? '' : '; use fetchAll()'), 'IM001');
            }
            $row = $this->nextValues();
            if ($row === null) {
                $this->ok();
                return false;
            }
            $out = $this->shape($this->nulls($row), $m[0], array_slice($m, 1));
            $this->ok();
            return $out;
        } catch (SmartWireException | SmartWirePDOException $e) {
            return $this->fail($e);
        }
    }

    public function fetchAll(int $mode = self::FETCH_DEFAULT, mixed ...$args): array
    {
        try {
            $m = $mode === self::FETCH_DEFAULT ? $this->fetchMode : array_merge([$mode], $args);
            $mode = $m[0];
            $args = array_slice($m, 1);
            $group = ($mode & \PDO::FETCH_GROUP) !== 0;
            $unique = ($mode & \PDO::FETCH_UNIQUE) === \PDO::FETCH_UNIQUE;
            $base = $mode & ~(\PDO::FETCH_GROUP | \PDO::FETCH_UNIQUE);
            if ($base === \PDO::FETCH_LAZY) {
                throw new SmartWirePDOException('FETCH_LAZY is not supported', 'IM001');
            }
            if ($base === self::FETCH_DEFAULT) {
                $base = \PDO::FETCH_BOTH;
            }
            $out = [];
            while (($row = $this->nextValues()) !== null) {
                $row = $this->nulls($row);
                if ($base === \PDO::FETCH_KEY_PAIR) {
                    if (count($row) !== 2) {
                        throw new SmartWirePDOException('FETCH_KEY_PAIR needs exactly 2 columns (got '
                            . count($row) . ')', 'HY000');
                    }
                    $out[$row[0]] = $row[1];
                    continue;
                }
                if ($base === \PDO::FETCH_FUNC) {
                    $fn = $args[0] ?? null;
                    if (!is_callable($fn)) {
                        throw new SmartWirePDOException('FETCH_FUNC needs a callable', 'HY000');
                    }
                    $out[] = $fn(...$row);
                    continue;
                }
                if (($group || $unique) && $base === \PDO::FETCH_COLUMN) {
                    // The rules of PDO (measured with pdo_sqlite on PHP 8.1
                    // and 8.4): UNIQUE keys by column 0 and gives column $n
                    // (default 1). GROUP alone gives column 1 by column 0;
                    // with an explicit $n it keys by column $n and gives
                    // column 0.
                    $n = isset($args[0]) ? (int) $args[0] : null;
                    [$kc, $vc] = $unique ? [0, $n ?? 1] : ($n === null ? [0, 1] : [$n, 0]);
                    if (!array_key_exists($kc, $row) || !array_key_exists($vc, $row)) {
                        throw new SmartWirePDOException('FETCH_COLUMN: column ' . max($kc, $vc)
                            . ' does not exist (the result has ' . count($row) . ')', 'HY000');
                    }
                    if ($unique) {
                        $out[$row[$kc]] = $row[$vc];
                    } else {
                        $out[$row[$kc]][] = $row[$vc];
                    }
                    continue;
                }
                if ($group || $unique) {
                    $key = array_shift($row);
                    $saved = $this->cols;
                    $this->cols = array_slice($this->cols, 1);
                    try {
                        $v = $this->shape($row, $base, $args);
                    } finally {
                        $this->cols = $saved;
                    }
                    if ($unique) {
                        $out[$key] = $v;
                    } else {
                        $out[$key][] = $v;
                    }
                    continue;
                }
                $out[] = $this->shape($row, $base, $args);
            }
            $this->ok();
            return $out;
        } catch (SmartWireException | SmartWirePDOException $e) {
            $this->fail($e);
            return [];   // reached only in ERRMODE_SILENT and WARNING, with errorInfo() set
        }
    }

    public function fetchColumn(int $column = 0): mixed
    {
        $saved = $this->fetchMode;
        $this->fetchMode = [\PDO::FETCH_COLUMN, $column];
        try {
            return $this->fetch();
        } finally {
            $this->fetchMode = $saved;
        }
    }

    public function fetchObject(?string $class = 'stdClass', array $constructorArgs = []): object|false
    {
        $saved = $this->fetchMode;
        $this->fetchMode = [\PDO::FETCH_CLASS, $class ?? \stdClass::class, $constructorArgs];
        try {
            return $this->fetch();
        } finally {
            $this->fetchMode = $saved;
        }
    }

    #[\ReturnTypeWillChange]
    public function setFetchMode(int $mode, mixed ...$args): bool
    {
        if ($mode === \PDO::FETCH_LAZY) {
            return $this->fail(new SmartWirePDOException('FETCH_LAZY is not supported', 'IM001'));
        }
        $this->fetchMode = array_merge([$mode], $args);
        return true;
    }

    public function rowCount(): int
    {
        if ($this->gen !== null || ($this->executed && $this->results === [])) {
            // Unbuffered: the rows read so far; a statement with no columns
            // (INSERT, UPDATE, DELETE) gives its row count. The count comes
            // from the end of THIS result: the count of the connection
            // belongs to the last statement, which can be a later one.
            return $this->cols === [] ? max(0, (int) ($this->end->count ?? 0)) : $this->streamed;
        }
        if ($this->results === []) {
            return 0;
        }
        $r = $this->results[$this->rowset];
        return $r->getColumns() !== [] ? count($r->getValues()) : max(0, $r->getUpdateCount());
    }

    public function columnCount(): int
    {
        return count($this->cols);
    }

    public function getColumnMeta(int $column): array|false
    {
        if (!isset($this->cols[$column])) {
            return false;
        }
        $oid = $this->types[$column] ?? 0;
        $native = [16 => 'BOOL', 20 => 'INT8', 21 => 'INT2', 23 => 'INT4', 2500 => 'BYTEINT', 700 => 'FLOAT4',
                   701 => 'FLOAT8', 1700 => 'NUMERIC', 1082 => 'DATE', 1083 => 'TIME', 1114 => 'TIMESTAMP', 1184 => 'TIMESTAMP',
                   1266 => 'TIMETZ', 1186 => 'INTERVAL', 1042 => 'BPCHAR', 1043 => 'VARCHAR', 2522 => 'NCHAR',
                   2530 => 'NVARCHAR', 2568 => 'VARBINARY', 2569 => 'VARBINARY', 25 => 'TEXT'][$oid] ?? 'UNKNOWN';
        $pdoType = in_array($oid, [20, 21, 23, 2500], true) ? \PDO::PARAM_INT
            : ($oid === 16 ? \PDO::PARAM_BOOL : \PDO::PARAM_STR);
        return ['name' => $this->names()[$column], 'native_type' => $native, 'pdo_type' => $pdoType,
                'len' => -1, 'precision' => 0, 'flags' => [], 'table' => '', 'smartwire:oid' => $oid];
    }

    public function nextRowset(): bool
    {
        if ($this->gen !== null || $this->rowset + 1 >= count($this->results)) {
            return false;
        }
        $this->setRowset($this->rowset + 1);
        return true;
    }

    /**
     * End the result. An unbuffered statement reads the rest of the answer
     * (no cancel), so the connection takes statements again.
     */
    public function closeCursor(): bool
    {
        $e = $this->endResult();
        // A failed drain leaves the connection not ready (or closed): that
        // must never read as a clean close.
        return $e === null ? true : $this->fail($e);
    }

    /** End the current result; the error of a failed drain, else null. */
    private function endResult(): ?SmartWirePDOException
    {
        $gen = $this->gen;
        $end = $this->end;
        $this->gen = null;
        $this->results = [];
        $this->rowset = 0;
        $this->pos = 0;
        $this->streamed = 0;
        $this->executed = false;
        if ($gen === null) {
            return null;
        }
        // Freeing the generator runs its finally block: the drain, which
        // writes its outcome into $end.
        unset($gen);
        if ($end !== null && $end->error !== null) {
            return new SmartWirePDOException('the rest of the unbuffered result could not be read: ' . $end->error,
                                             (string) $end->state);
        }
        return null;
    }

    public function getIterator(): \Iterator
    {
        return (function () {
            while (($row = $this->fetch()) !== false) {
                yield $row;
            }
        })();
    }

    public function getAttribute(int $name): mixed
    {
        return $this->attrs[$name] ?? ($name === SmartWirePDO::ATTR_UNBUFFERED ? $this->unbuffered : null);
    }

    public function setAttribute(int $attribute, mixed $value): bool
    {
        if ($attribute === SmartWirePDO::ATTR_UNBUFFERED) {
            $this->unbuffered = (bool) $value;
            return true;
        }
        return $this->fail(new SmartWirePDOException("statement attribute $attribute is not supported", 'IM001'));
    }

    public function debugDumpParams(): ?bool
    {
        echo 'SQL: [' . strlen($this->sql) . '] ' . $this->sql . "\n";
        echo 'Params:  ' . (count($this->bound) + count($this->boundRefs)) . "\n";
        foreach ($this->bound + $this->boundRefs as $k => $b) {
            echo 'Key: ' . (is_int($k) ? "Position #$k" : "Name: :$k") . "\n";
            echo 'paramtype=' . $b[1] . "\n";
        }
        return true;
    }
}


/**
 * (#985) A PDO for NPS over libsmartwire.
 *
 *   $pdo = new SmartWirePDO('smartwire:host=nps;port=5480;dbname=SALES', $user, $password);
 *   $st = $pdo->prepare('SELECT id, name FROM customers WHERE region = :r');
 *   $st->execute(['r' => 'EU']);
 *   foreach ($st as $row) { ... }
 *
 * DSN keys: host, port (5480), dbname (also database), security_level (0-3,
 * see SmartWire::connect()), kerberos (1 = Kerberos login, no password),
 * ssl_verify, ssl_root_cert, local_data_dir, char_varchar_encoding,
 * require_forward_secrecy (0/1), drain_timeout_ms. An unknown key, a key
 * given twice and 'lib' throw: the library path comes only from the option
 * ATTR_LIB_PATH or SMARTWIRE_LIB, because a DSN often comes from
 * configuration that a less-trusted party can edit.
 *
 * NPS has no server-side prepare on this protocol: every statement binds
 * its values on the client, injection-safe (quotes doubled; '?' and :name
 * found with the lexer rules of libsmartwire: literals, quoted
 * identifiers and comments are skipped, and '::' is a cast).
 * ATTR_EMULATE_PREPARES is accepted for compatibility and always reads true.
 */
class SmartWirePDO extends \PDO
{
    /* Driver attributes start at 1000, PDO_ATTR_DRIVER_SPECIFIC of php-src
       (PHP has no constant for it). */
    /** Statement and connection attribute: true = rows stream from the socket (flat memory). */
    public const ATTR_UNBUFFERED = 1001;
    /** Constructor option: session settings, name => value (see SmartWire::connect()). */
    public const ATTR_SESSION = 1002;
    /** Connection attribute: the query timeout in milliseconds (SmartWire::setQueryTimeout()). */
    public const ATTR_QUERY_TIMEOUT_MS = 1003;
    /**
     * Constructor option: the path of libsmartwire. Else SMARTWIRE_LIB, else
     * the install location of the libnz package. The DSN cannot name it.
     */
    public const ATTR_LIB_PATH = 1004;

    private const DSN_KEYS = ['host', 'port', 'dbname', 'database', 'security_level', 'kerberos', 'ssl_verify',
                              'ssl_root_cert', 'local_data_dir', 'char_varchar_encoding',
                              'require_forward_secrecy', 'drain_timeout_ms'];

    private SmartWire $nz;
    /** @var array<int, mixed> */
    private array $attrs = [
        \PDO::ATTR_ERRMODE => \PDO::ERRMODE_EXCEPTION,
        \PDO::ATTR_CASE => \PDO::CASE_NATURAL,
        \PDO::ATTR_ORACLE_NULLS => \PDO::NULL_NATURAL,
        \PDO::ATTR_STRINGIFY_FETCHES => false,
        \PDO::ATTR_DEFAULT_FETCH_MODE => \PDO::FETCH_BOTH,
        \PDO::ATTR_STATEMENT_CLASS => [SmartWirePDOStatement::class],
        self::ATTR_UNBUFFERED => false,
        self::ATTR_QUERY_TIMEOUT_MS => 0,
    ];
    private array $errorInfo = ['00000', null, null];
    private string $serverVersion;
    private string $where;

    /**
     * @param array<int, mixed>|null $options PDO attributes, and ATTR_SESSION
     * @throws \PDOException always on a failure, whatever ATTR_ERRMODE says (as PDO)
     */
    public function __construct(#[\SensitiveParameter] string $dsn, ?string $username = null,
                                #[\SensitiveParameter] ?string $password = null,
                                #[\SensitiveParameter] ?array $options = null)
    {
        // Do NOT call parent::__construct(): no PDO driver named smartwire is
        // registered, and this class overrides every method of \PDO.
        $options ??= [];
        if (!empty($options[\PDO::ATTR_PERSISTENT])) {
            throw new SmartWirePDOException('ATTR_PERSISTENT is not supported: SmartWire keeps no '
                . 'connection between requests', 'IM001');
        }
        $d = self::parseDsn($dsn);
        $this->where = ($d['host'] ?? '?') . ':' . ($d['port'] ?? 5480);
        $session = $options[self::ATTR_SESSION] ?? [];
        if (!is_array($session)) {
            throw new SmartWirePDOException('ATTR_SESSION must be an array of name => value', 'HY000');
        }
        // The library path comes only from this option or SMARTWIRE_LIB,
        // never from the DSN: a DSN often comes from configuration that a
        // less-trusted party can edit, and loading a native library runs
        // its code.
        $lib = $options[self::ATTR_LIB_PATH] ?? null;
        if ($lib !== null && !is_string($lib)) {
            throw new SmartWirePDOException('ATTR_LIB_PATH must be a string path', 'HY000');
        }
        unset($options[self::ATTR_SESSION], $options[self::ATTR_LIB_PATH], $options[\PDO::ATTR_PERSISTENT]);
        try {
            $int = static function (string $k, int $default) use ($d): int {
                if (!isset($d[$k])) {
                    return $default;
                }
                if (!preg_match('/^-?\d+$/', $d[$k])) {
                    throw new SmartWirePDOException("DSN key $k must be an integer (got '{$d[$k]}')", 'HY000');
                }
                return (int) $d[$k];
            };
            if (!isset($d['host']) || $d['host'] === '') {
                throw new SmartWirePDOException('the DSN has no host', 'HY000');
            }
            // Positional arguments: PHP 8.0 cannot unpack string keys.
            $db = $d['dbname'] ?? '';
            $port = $int('port', 5480);
            $level = $int('security_level', 0);
            $fs = $int('require_forward_secrecy', 0) !== 0;
            $drain = $int('drain_timeout_ms', 60000);
            $this->nz = $int('kerberos', 0) !== 0
                ? SmartWire::connectKerberos($d['host'], $db, (string) $username, $port, $level, $lib,
                      $d['local_data_dir'] ?? null, $d['ssl_verify'] ?? null, $d['ssl_root_cert'] ?? null, $fs,
                      $drain, $d['char_varchar_encoding'] ?? null, $session)
                : SmartWire::connect($d['host'], $db, (string) $username, (string) $password, $port, $level,
                      $lib, $d['local_data_dir'] ?? null, $d['ssl_verify'] ?? null,
                      $d['ssl_root_cert'] ?? null, $fs, $drain, $d['char_varchar_encoding'] ?? null, $session);
        } catch (SmartWireException $e) {
            throw new SmartWirePDOException($e->getMessage(), '08001', $e);
        }
        // ATTR_SERVER_VERSION: read once here and keep it. A later query
        // for it would replace the update count and the notices of the
        // user's statement, and it fails while an unbuffered result is
        // open or a transaction has failed.
        try {
            $v = $this->nz->queryResult('SELECT VERSION()')->getValues();
            if (!isset($v[0][0]) || !is_string($v[0][0])) {
                throw new SmartWireException('SELECT VERSION() gave no value');
            }
            $this->serverVersion = $v[0][0];
        } catch (SmartWireException $e) {
            $this->nz->close();
            throw new SmartWirePDOException('the server version could not be read after the login: '
                . $e->getMessage(), '08001', $e);
        }
        foreach ($options as $attr => $value) {
            // Options go through setAttribute(); a refused one throws here
            // (PDO's constructor throws in every error mode).
            if (!$this->applyAttribute((int) $attr, $value)) {
                $this->nz->close();
                throw new SmartWirePDOException((string) $this->errorInfo[2], (string) $this->errorInfo[0]);
            }
        }
    }

    /** PHP 8.4 PDO::connect(): the same as new SmartWirePDO(...). */
    public static function connect(#[\SensitiveParameter] string $dsn, ?string $username = null,
                                   #[\SensitiveParameter] ?string $password = null,
                                   #[\SensitiveParameter] ?array $options = null): static
    {
        return new static($dsn, $username, $password, $options);
    }

    /** The native connection: cancel(), executeBatch(), stream(), notices() and more. */
    public function getSmartWire(): SmartWire
    {
        return $this->nz;
    }

    /** @return array<string, string> */
    private static function parseDsn(string $dsn): array
    {
        if (!str_starts_with($dsn, 'smartwire:')) {
            throw new SmartWirePDOException("the DSN must start with 'smartwire:' (got '"
                . substr($dsn, 0, (int) strpos($dsn . ':', ':') + 1) . "')", 'IM002');
        }
        $out = [];
        foreach (explode(';', substr($dsn, strlen('smartwire:'))) as $part) {
            if (trim($part) === '') {
                continue;
            }
            $eq = strpos($part, '=');
            if ($eq === false) {
                throw new SmartWirePDOException("DSN part '$part' is not key=value", 'HY000');
            }
            $k = strtolower(trim(substr($part, 0, $eq)));
            if ($k === 'database') {
                $k = 'dbname';
            }
            if ($k === 'lib') {
                throw new SmartWirePDOException("DSN key 'lib' is not allowed: a DSN must not load a native "
                    . 'library. Give the path in the option SmartWirePDO::ATTR_LIB_PATH or in SMARTWIRE_LIB',
                    'HY000');
            }
            if (array_key_exists($k, $out)) {
                // Two values for one key: neither may win in silence.
                throw new SmartWirePDOException("DSN key '$k' is given twice", 'HY000');
            }
            if (!in_array($k, self::DSN_KEYS, true)) {
                throw new SmartWirePDOException("unknown DSN key '$k' (known: " . implode(', ', self::DSN_KEYS) . ')',
                                                'HY000');
            }
            $out[$k] = trim(substr($part, $eq + 1));
        }
        return $out;
    }

    /**
     * @internal Record an error and act by ATTR_ERRMODE: throw (EXCEPTION),
     * warn and return false (WARNING), or return false (SILENT).
     */
    public function fail(\Throwable $e): bool
    {
        $info = self::infoOf($e);
        $this->errorInfo = $info;
        $mode = $this->attrs[\PDO::ATTR_ERRMODE];
        if ($mode === \PDO::ERRMODE_EXCEPTION) {
            throw $e instanceof SmartWirePDOException ? $e
                : new SmartWirePDOException($info[2], $info[0], $e);
        }
        if ($mode === \PDO::ERRMODE_WARNING) {
            // PDO raises E_WARNING. PHP lets userland code raise only the
            // E_USER_* levels, so this is E_USER_WARNING (see the README).
            trigger_error("SmartWirePDO: SQLSTATE[{$info[0]}]: {$info[2]}", E_USER_WARNING);
        }
        return false;
    }

    /** @internal [SQLSTATE, null, message] of an error. */
    public static function infoOf(\Throwable $e): array
    {
        if ($e instanceof SmartWirePDOException) {
            return $e->errorInfo;
        }
        $state = $e instanceof SmartWireException ? ($e->getSqlState() ?? 'HY000') : 'HY000';
        return [$state, null, $e->getMessage()];
    }

    /** @internal A successful call clears the error state. */
    public function clearError(): void
    {
        $this->errorInfo = ['00000', null, null];
    }

    /** @internal The connection attributes that statements read. */
    public function attr(int $a)
    {
        return $this->attrs[$a] ?? null;
    }

    public function errorCode(): ?string
    {
        return $this->errorInfo[0];
    }

    public function errorInfo(): array
    {
        return $this->errorInfo;
    }

    public function prepare(string $query, array $options = []): SmartWirePDOStatement|false
    {
        try {
            $cls = $this->attrs[\PDO::ATTR_STATEMENT_CLASS];
            $unbuffered = $this->attrs[self::ATTR_UNBUFFERED];
            // An option that the driver cannot honour must fail here: in
            // silence, ATTR_CURSOR => CURSOR_SCROLL would give a forward-only
            // cursor to code that scrolls back.
            foreach ($options as $k => $v) {
                switch ($k) {
                    case self::ATTR_UNBUFFERED:
                        $unbuffered = (bool) $v;
                        break;
                    case \PDO::ATTR_CURSOR:
                        if ($v !== \PDO::CURSOR_FWDONLY) {
                            throw new SmartWirePDOException('prepare(): only ATTR_CURSOR => CURSOR_FWDONLY is '
                                . 'supported: NPS gives forward-only cursors', 'IM001');
                        }
                        break;
                    case \PDO::ATTR_EMULATE_PREPARES:
                        break;      // values are always bound on the client
                    case \PDO::ATTR_STATEMENT_CLASS:
                        $why = self::statementClassError($v);
                        if ($why !== null) {
                            throw new SmartWirePDOException("prepare(): $why", 'HY000');
                        }
                        $cls = $v;
                        break;
                    default:
                        throw new SmartWirePDOException("prepare(): option $k is not supported", 'IM001');
                }
            }
            [$sql, $names, $count] = self::placeholders($query);
            $st = $this->nz->prepare($sql);
            // As PDO: make the object without its constructor, set up the
            // statement, then run the constructor of the class (it may be
            // protected) with the ATTR_STATEMENT_CLASS arguments.
            $ref = new \ReflectionClass($cls[0]);
            $stmt = $ref->newInstanceWithoutConstructor();
            \Closure::bind(function (array $a) { $this->init(...$a); }, $stmt, SmartWirePDOStatement::class)(
                [$this, $this->nz, $query, $st, $names, $count, (bool) $unbuffered]);
            $ctor = $ref->getConstructor();
            if ($ctor !== null) {
                if (PHP_VERSION_ID < 80100) {
                    $ctor->setAccessible(true);
                }
                $ctor->invokeArgs($stmt, $cls[1] ?? []);
            }
            $this->clearError();
            return $stmt;
        } catch (SmartWireException | SmartWirePDOException $e) {
            return $this->fail($e);
        }
    }

    /**
     * Why $v is not a valid ATTR_STATEMENT_CLASS value, or null. The class
     * must extend SmartWirePDOStatement: the methods of a class that
     * extends \PDOStatement directly belong to the native PDO drivers and
     * cannot read a SmartWire result. Its constructor may be protected, as
     * PDO requires; [class, [args]] passes the arguments to it.
     */
    private static function statementClassError($v): ?string
    {
        if (!is_array($v) || !isset($v[0]) || !is_string($v[0]) || !class_exists($v[0])) {
            return 'ATTR_STATEMENT_CLASS must be [class name] or [class name, [constructor arguments]]';
        }
        if (!is_a($v[0], SmartWirePDOStatement::class, true)) {
            return "ATTR_STATEMENT_CLASS: {$v[0]} must extend " . SmartWirePDOStatement::class
                . ' (a class that extends \PDOStatement directly needs a native PDO driver)';
        }
        if (isset($v[1]) && !is_array($v[1])) {
            return 'ATTR_STATEMENT_CLASS: the constructor arguments must be an array';
        }
        if (($v[1] ?? []) !== [] && (new \ReflectionClass($v[0]))->getConstructor() === null) {
            return "ATTR_STATEMENT_CLASS: {$v[0]} has no constructor, so it takes no constructor arguments";
        }
        return null;
    }

    public function query(string $query, ?int $fetchMode = null, mixed ...$fetchModeArgs): SmartWirePDOStatement|false
    {
        $st = $this->prepare($query);
        if ($st === false) {
            return false;
        }
        if ($fetchMode !== null && !$st->setFetchMode($fetchMode, ...$fetchModeArgs)) {
            return false;
        }
        return $st->execute() ? $st : false;
    }

    public function exec(string $statement): int|false
    {
        try {
            $n = $this->nz->execute($statement);
            $this->clearError();
            return $n;
        } catch (SmartWireException $e) {
            return $this->fail($e);
        }
    }

    /**
     * Quote a value as an NPS string literal: single quotes, every embedded
     * quote doubled. On NPS a backslash is a plain character, so this is the
     * complete defence. A NUL byte has no literal and is refused.
     */
    public function quote(string $string, int $type = \PDO::PARAM_STR): string|false
    {
        if (strpos($string, "\0") !== false) {
            return $this->fail(new SmartWirePDOException('quote(): the value contains a NUL byte, which has '
                . 'no NPS string literal', 'HY000'));
        }
        $this->clearError();
        return "'" . str_replace("'", "''", $string) . "'";
    }

    /*
     * As PDO: a nested beginTransaction(), and commit() or rollBack() with
     * no transaction, throw a PDOException in EVERY error mode, with the
     * texts of PDO, and send nothing. These are mistakes in the calling
     * code; a false return in ERRMODE_SILENT would hide a lost COMMIT.
     */
    public function beginTransaction(): bool
    {
        if ($this->nz->inTransaction()) {
            throw new \PDOException('There is already an active transaction');
        }
        return $this->tx(fn() => $this->nz->beginTransaction());
    }

    public function commit(): bool
    {
        if (!$this->nz->inTransaction()) {
            throw new \PDOException('There is no active transaction');
        }
        return $this->tx(fn() => $this->nz->commit());
    }

    public function rollBack(): bool
    {
        if (!$this->nz->inTransaction()) {
            throw new \PDOException('There is no active transaction');
        }
        return $this->tx(fn() => $this->nz->rollBack());
    }

    public function inTransaction(): bool
    {
        return $this->nz->inTransaction();
    }

    private function tx(callable $call): bool
    {
        try {
            $call();
            $this->clearError();
            return true;
        } catch (SmartWireException $e) {
            return $this->fail($e);
        }
    }

    /** NPS has no last-insert id. Use a sequence: SELECT NEXT VALUE FOR seq. */
    public function lastInsertId(?string $name = null): string|false
    {
        return $this->fail(new SmartWirePDOException('lastInsertId() is not supported: NPS has no '
            . 'last-insert id; read NEXT VALUE FOR a sequence before the INSERT', 'IM001'));
    }

    public function getAttribute(int $attribute): mixed
    {
        switch ($attribute) {
            case \PDO::ATTR_DRIVER_NAME:
                return 'smartwire';
            case \PDO::ATTR_CLIENT_VERSION:
                return SmartWire::libraryVersion();
            case \PDO::ATTR_SERVER_VERSION:
                return $this->serverVersion;     // read at connect
            case \PDO::ATTR_SERVER_INFO:
            case \PDO::ATTR_CONNECTION_STATUS:
                return 'SmartWire connection to ' . $this->where;
            case \PDO::ATTR_AUTOCOMMIT:
                return !$this->nz->inTransaction();
            case \PDO::ATTR_EMULATE_PREPARES:
                return true;
            case \PDO::ATTR_PERSISTENT:
                return false;
        }
        if (array_key_exists($attribute, $this->attrs)) {
            return $this->attrs[$attribute];
        }
        return $this->fail(new SmartWirePDOException("attribute $attribute is not supported", 'IM001'));
    }

    public function setAttribute(int $attribute, mixed $value): bool
    {
        if (!$this->applyAttribute($attribute, $value)) {
            return $this->fail(new SmartWirePDOException((string) $this->errorInfo[2], (string) $this->errorInfo[0]));
        }
        return true;
    }

    /** Set one attribute; false with errorInfo set when it is refused. */
    private function applyAttribute(int $a, $v): bool
    {
        $bad = function (string $why, string $state = 'HY000'): bool {
            $this->errorInfo = [$state, null, $why];
            return false;
        };
        switch ($a) {
            case \PDO::ATTR_ERRMODE:
                if (!in_array($v, [\PDO::ERRMODE_SILENT, \PDO::ERRMODE_WARNING, \PDO::ERRMODE_EXCEPTION], true)) {
                    return $bad('invalid ATTR_ERRMODE');
                }
                break;
            case \PDO::ATTR_CASE:
                if (!in_array($v, [\PDO::CASE_NATURAL, \PDO::CASE_LOWER, \PDO::CASE_UPPER], true)) {
                    return $bad('invalid ATTR_CASE');
                }
                break;
            case \PDO::ATTR_ORACLE_NULLS:
                if (!in_array($v, [\PDO::NULL_NATURAL, \PDO::NULL_EMPTY_STRING, \PDO::NULL_TO_STRING], true)) {
                    return $bad('invalid ATTR_ORACLE_NULLS');
                }
                break;
            case \PDO::ATTR_STRINGIFY_FETCHES:
                // Each statement reads it at execute(); the value mode of
                // the shared SmartWire connection does not change.
                $v = (bool) $v;
                break;
            case \PDO::ATTR_DEFAULT_FETCH_MODE:
                if (!is_int($v)) {
                    return $bad('invalid ATTR_DEFAULT_FETCH_MODE');
                }
                break;
            case \PDO::ATTR_STATEMENT_CLASS:
                $why = self::statementClassError($v);
                if ($why !== null) {
                    return $bad($why);
                }
                break;
            case \PDO::ATTR_EMULATE_PREPARES:
                // NPS has no server-side prepare on this protocol: the values
                // are always bound on the client (injection-safe). Accept the
                // attribute so that framework defaults work.
                return true;
            case \PDO::ATTR_AUTOCOMMIT:
                if ($v) {
                    return true;
                }
                return $bad('ATTR_AUTOCOMMIT false is not supported: open a transaction with beginTransaction()',
                            'IM001');
            case \PDO::ATTR_TIMEOUT:
                return $bad('ATTR_TIMEOUT is not supported; use SmartWirePDO::ATTR_QUERY_TIMEOUT_MS', 'IM001');
            case self::ATTR_UNBUFFERED:
                $v = (bool) $v;
                break;
            case self::ATTR_QUERY_TIMEOUT_MS:
                try {
                    $this->nz->setQueryTimeout((int) $v);
                } catch (SmartWireException $e) {
                    return $bad($e->getMessage());
                }
                $v = (int) $v;
                break;
            default:
                return $bad("attribute $a is not supported", 'IM001');
        }
        $this->attrs[$a] = $v;
        return true;
    }

    /**
     * Find the placeholders with the lexer rules of libsmartwire (smartwire.c
     * sw_scan_sql): skip 'literals' and "identifiers" (a doubled quote is an
     * escape), -- comments to the end of the line and block comments. A
     * '?' outside them is a positional placeholder; ':name' (letters,
     * digits, '_') is a named one, and '::' is a cast. Each :name becomes
     * '?' in the returned SQL, so libsmartwire binds it. Mixed forms throw
     * HY093. An unterminated literal or comment is left to libsmartwire,
     * which refuses it.
     * @return array{0: string, 1: ?list<string>, 2: int} [sql, names or null, count]
     */
    public static function placeholders(string $sql): array
    {
        $out = '';
        $names = [];
        $positional = 0;
        $len = strlen($sql);
        $i = 0;
        while ($i < $len) {
            $ch = $sql[$i];
            if ($ch === "'" || $ch === '"') {
                $j = $i + 1;
                while ($j < $len) {
                    if ($sql[$j] === $ch) {
                        if ($j + 1 < $len && $sql[$j + 1] === $ch) {
                            $j += 2;
                            continue;
                        }
                        break;
                    }
                    $j++;
                }
                if ($j >= $len) {                 // unterminated: libsmartwire refuses it
                    return [$out . substr($sql, $i), $names === [] ? null : $names, $names === [] ? $positional : count($names)];
                }
                $out .= substr($sql, $i, $j - $i + 1);
                $i = $j + 1;
            } elseif ($ch === '-' && ($sql[$i + 1] ?? '') === '-') {
                $j = strpos($sql, "\n", $i);
                $j = $j === false ? $len : $j;
                $out .= substr($sql, $i, $j - $i);
                $i = $j;
            } elseif ($ch === '/' && ($sql[$i + 1] ?? '') === '*') {
                $j = strpos($sql, '*/', $i + 2);
                if ($j === false) {
                    return [$out . substr($sql, $i), $names === [] ? null : $names, $names === [] ? $positional : count($names)];
                }
                $out .= substr($sql, $i, $j + 2 - $i);
                $i = $j + 2;
            } elseif ($ch === '?') {
                $positional++;
                $out .= '?';
                $i++;
            } elseif ($ch === ':' && ($sql[$i + 1] ?? '') === ':') {
                $out .= '::';                     // a cast
                $i += 2;
            } elseif ($ch === ':' && preg_match('/\G:([A-Za-z0-9_]+)/', $sql, $m, 0, $i)) {
                $names[] = $m[1];
                $out .= '?';
                $i += strlen($m[0]);
            } else {
                $out .= $ch;
                $i++;
            }
        }
        if ($names !== [] && $positional > 0) {
            throw new SmartWirePDOException('Invalid parameter number: mixed named and positional parameters', 'HY093');
        }
        return [$out, $names === [] ? null : $names, $names === [] ? $positional : count($names)];
    }
}

}
