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
    public const VERSION = '0.2.15';

    /** (#175) Transaction states, as smartwire_transaction_status() gives them. */
    public const TX_IDLE = 0;     // no transaction open
    public const TX_ACTIVE = 1;   // a BEGIN is open
    public const TX_FAILED = 2;   // a statement failed in it; only ROLLBACK is sent

    /** The FFI\CData smartwire_conn* handle. */
    private $conn;

    /** @var list<string> (#175) the notices of the last query call */
    private array $notices = [];

    /** The command tag of the last statement that gave a result; see statusMessage(). */
    private ?string $lastTag = null;

    /** True while transaction() runs its callable: only the end of the block commits or rolls back. */
    private bool $txBlock = false;

    /**
     * (B2) True after a load failed in the caller's open transaction once
     * its INSERT was sent. The server can have inserted the rows although a
     * check of the driver failed (a count above the rows sent, rows dropped
     * with no error). Those rows must never be committed: until the
     * transaction ends, only ROLLBACK runs, and commit() rolls back and
     * throws 40000. It is cleared when no transaction is open.
     */
    private bool $loadFailedTx = false;

    /** (B2) The local_data_dir of the connect: the load puts its private directory inside it. */
    private ?string $localDataDir = null;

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
            const char *json_encoding;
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
        int smartwire_load_guard_begin(smartwire_conn *c, const char *file, const char *workdir);
        int smartwire_load_guard_end(smartwire_conn *c);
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
     *        NCHAR and NVARCHAR are always UTF-8; JSON follows
     *        $jsonEncoding. An unknown value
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
     * @param string|null $jsonEncoding (#1063) the decode of JSON, JSONB
     *        and JSONPATH values. NPS 11.2 has no fixed encoding for these
     *        types: it sends LATIN9 bytes when every character of the value
     *        exists in LATIN9, else the UTF-8 bytes of the whole value.
     *        null or 'auto' = UTF-8 when the bytes are valid UTF-8, else
     *        LATIN9; never an error. 'utf8' (also 'utf-8') = UTF-8 only: a
     *        value that is not valid UTF-8 fails the statement with
     *        SQLSTATE 22021. 'latin9' (also 'latin-9', 'iso-8859-15') =
     *        LATIN9 only. Case is ignored. An unknown value throws before
     *        any network I/O. Limit of the server under 'auto': a LATIN9
     *        value whose bytes are also valid UTF-8 (for example the two
     *        characters of the bytes c3 a9) reads as the UTF-8 character.
     *        libsmartwire does the decode. A libsmartwire that does not
     *        read this option decodes these types as UTF-8 only: null then
     *        behaves as 'utf8', and 'auto' and 'latin9' throw before any
     *        network I/O.
     * @param callable(SmartWire): mixed|null $onConnect a callable that gets the new
     *        connection after the login and before connect() returns, for
     *        example to set the session up. A value that is not callable
     *        throws a TypeError before any network I/O. If the callable throws, the
     *        driver closes the connection and the exception goes to the
     *        caller. It must not leave a transaction open: it throws 25001
     *        after the close, so call commit() or rollBack() in it.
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
                                   array $session = [],
                                   ?string $jsonEncoding = null,
                                   ?callable $onConnect = null): self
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
            'json_encoding' => $jsonEncoding,
            'on_connect' => $onConnect,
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
        // The parameter type ?callable makes PHP refuse a wrong on_connect
        // with a TypeError before this method runs: before the library
        // loads and before any network I/O.
        $onConnect = $o['on_connect'] ?? null;
        $dt = $o['drain_timeout_ms'] ?? 60000;
        if ($dt < 0 || $dt > 2147483647) {
            throw new SmartWireException('the drain timeout must be 0 (none) to 2147483647 milliseconds; nothing was sent');
        }
        // (#1063) Check the json_encoding value here, before the library
        // loads: an older library does not read the field, so it would
        // take a wrong value in silence.
        $json = $o['json_encoding'] ?? null;
        if ($json !== null) {
            $json = self::JSON_ENCODINGS[strtolower($json)] ?? null;
            if ($json === null) {
                throw new SmartWireException(sprintf(
                    'json_encoding: unknown value %s (use auto, utf8 or latin9); nothing was sent',
                    var_export(substr($o['json_encoding'], 0, 64), true)));
            }
        }
        $o['json_encoding'] = $json;
        if (self::$ffi === null) {
            self::$libLoaded = $libPath ?? self::libraryPath();
            self::$ffi = self::load(self::$libLoaded);
        }
        $ffi = self::$ffi;
        // (#1063) A libsmartwire that does not read json_encoding decodes
        // JSON as UTF-8 only. 'utf8' is then what the library does. 'auto'
        // and 'latin9' are not: refuse them, before any I/O, so the caller
        // never gets another decode than the one that it asked for.
        if ($json !== null && $json !== 'utf8' && !self::libraryReadsJsonEncoding()) {
            throw new SmartWireException(sprintf(
                'libsmartwire at %s (version %s) does not read json_encoding, so it would decode JSON '
                . 'values as UTF-8 only; install a newer libnz package, or set SMARTWIRE_LIB or '
                . '$libPath to a newer library; no connection was opened',
                self::$libLoaded, self::libVersion($ffi)));
        }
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
                      'ssl_verify', 'ssl_root_cert', 'char_varchar_encoding', 'json_encoding'] as $f) {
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
            $nz->localDataDir = $o['local_data_dir'] ?? null;
            $nz->setDrainTimeout($o['drain_timeout_ms'] ?? 60000);
            if ($onConnect !== null) {
                try {
                    $onConnect($nz);
                    if ($nz->inTransaction()) {
                        // The first statement of the caller would join this
                        // transaction.
                        throw new SmartWireException(
                            'on_connect left a transaction open: call commit() or rollBack() in on_connect', '25001');
                    }
                } catch (\Throwable $e) {
                    // A half set-up session must not reach the caller.
                    try {
                        $nz->close();
                    } catch (\Throwable $c) {
                        error_log('SmartWire WARNING: on_connect failed, and the close of the connection failed too: '
                                  . $c->getMessage());
                    }
                    throw $e;
                }
            }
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
     * @param string|null $jsonEncoding (#1063) see connect().
     * @param callable(SmartWire): mixed|null $onConnect see connect().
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
                                   array $session = [],
                                   ?string $jsonEncoding = null,
                                   ?callable $onConnect = null): self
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
            'json_encoding' => $jsonEncoding,
            'on_connect' => $onConnect,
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

    /** (#1063) The spellings of json_encoding and the value that the library gets. */
    private const JSON_ENCODINGS = ['auto' => 'auto', 'utf8' => 'utf8', 'utf-8' => 'utf8',
                                    'latin9' => 'latin9', 'latin-9' => 'latin9', 'iso-8859-15' => 'latin9'];

    /** (#1063) Cached result of libraryReadsJsonEncoding() for the bound library. */
    private static ?bool $jsonRead = null;

    /**
     * (#1063) True when the bound libsmartwire reads
     * smartwire_opts.json_encoding, so JSON, JSONB and JSONPATH values
     * follow the option ('auto' by default). False for a library that
     * decodes these types as UTF-8 only. The check is the one of
     * libraryReadsEncoding(): a connect with an unknown json_encoding and
     * with forward secrecy at security_level 1. A library that reads the
     * field refuses the value first. Both checks run before any network
     * I/O. Any other answer counts as "does not read".
     * Throws before the first connect, when no library is bound yet.
     */
    public static function libraryReadsJsonEncoding(): bool
    {
        if (self::$ffi === null) {
            throw new SmartWireException('no libsmartwire is loaded yet: connect first');
        }
        return self::$jsonRead ??= self::probeOption('json_encoding', 'json_encoding: unknown value');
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
        return self::$encodingRead ??= self::probeOption('char_varchar_encoding', 'invalid char_varchar_encoding');
    }

    /**
     * The probe of libraryReadsEncoding() and libraryReadsJsonEncoding():
     * true when the library refuses an unknown value of the option $field
     * with an error text that starts with $answer. No network I/O.
     */
    private static function probeOption(string $field, string $answer): bool
    {
        $ffi = self::$ffi;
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
            $opts->$field = $cstr('?probe');
            $errbuf = $ffi->new('char[512]');
            $conn = $ffi->smartwire_connect_opts2(\FFI::addr($opts), \FFI::sizeof($opts),
                                                  self::FLAG_REQUIRE_FORWARD_SECRECY, $errbuf, 512);
            if (!self::isNullPtr($conn)) {
                $ffi->smartwire_close($conn);
                return false;
            }
            return str_starts_with(\FFI::string($errbuf), $answer);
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
            fn($arr, int $n, string $wire) => $n === 0 ? $ffi->smartwire_stream_open($this->conn, $wire)
                                         : $ffi->smartwire_stream_open_params($this->conn, $wire, $n, $arr));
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
        $this->lastTag = null;
        $this->requireOpen();
        $wire = $this->guardSql($sql, $params !== []);
        $ffi = self::$ffi;
        $owned = [];
        try {
            [$arr, $n] = $this->cParams($params, $owned);
            $s = $open($arr, $n, $wire);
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
        $this->lastTag = null;
        $this->requireOpen();
        $wire = $this->guardSql($sql);
        return $this->afterCall(function () use ($sql, $wire): array {
            $ffi = self::$ffi;
            $results = [];
            // Read to the NULL, then check the error: smartwire hands out
            // the results of statements 1..k-1 before the error of statement k.
            $r = $ffi->smartwire_query_multi($this->conn, $wire);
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
     * (#1065, docs/session-settings.md 9.10.1) A CancelRequest that reaches
     * NPS after the end of the statement aborts an open transaction. So
     * libsmartwire sends the request at once only when it waits for the
     * server. When bytes of the answer are already received, it holds the
     * cancel and reads on; it sends the held cancel when the server sends
     * no more for 5 ms, after 8 MiB or 1 s of reading, or after 30 s. When
     * the end of the answer comes first, nothing is sent, and the stream
     * gives its last rows and ends with no error.
     *
     * @return bool true when the request was sent or is held; false when
     *         no statement runs or the end of the answer is already read
     *         (nothing is sent)
     * @throws SmartWireException when the server sent no cancel key, when
     *         a request that goes out at once could not be sent, and after
     *         close(). A held request that cannot be sent later is a
     *         WARNING of libsmartwire on stderr, and the statement runs on.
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
        $this->refuseInBlock('beginTransaction()');
        $this->txCall('smartwire_begin', 'BEGIN');
    }

    /**
     * Inside transaction() only the end of the block commits or rolls back.
     * An early commit() would make the rest of the block a second
     * transaction, and an exception after it could no longer undo the
     * committed part. A nested transaction() would need a savepoint, and
     * NPS has none.
     */
    private function refuseInBlock(string $what): void
    {
        if ($this->txBlock) {
            throw new SmartWireException(
                "$what inside transaction(): the block commits or rolls back at its end; nothing was sent",
                '25001');
        }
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
        $this->refuseInBlock('commit()');
        $this->refuseCommitAfterFailedLoad();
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
        $this->refuseInBlock('rollBack()');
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
     * 08007, see commit()). If a statement of the block failed and $fn
     * caught the error, the commit at the end sends ROLLBACK and throws
     * 40000: a failed transaction never reads as a success.
     *
     * The block must start with no open transaction: NPS has no
     * savepoints, so a nested transaction() and a call while a transaction
     * is open (also a failed one) throw 25001 and do not run $fn. Inside
     * the block, commit(), rollBack(), beginTransaction() and a COMMIT or
     * ROLLBACK in the SQL text throw and send nothing.
     * @template T
     * @param callable(SmartWire): T $fn
     * @return T
     */
    public function transaction(callable $fn)
    {
        $this->refuseInBlock('transaction()');
        $this->txCall('smartwire_begin', 'BEGIN');
        $this->txBlock = true;
        try {
            $result = $fn($this);
        } catch (\Throwable $e) {
            $this->txBlock = false;
            // Nothing to undo when the connection is closed or no transaction is open.
            if ($this->conn !== null && $this->inTransaction()) {
                try {
                    $this->txCall('smartwire_rollback', 'ROLLBACK');
                } catch (\Throwable $r) {
                    error_log('SmartWire WARNING: the roll-back after a failed transaction() failed: '
                              . $r->getMessage());
                }
            }
            throw $e;
        }
        $this->txBlock = false;
        $this->refuseCommitAfterFailedLoad();
        $this->txCall('smartwire_commit', 'COMMIT');
        return $result;
    }

    /** (#985) One libsmartwire transaction call: 0, or -1 with the error. */
    private function txCall(string $fn, string $what): void
    {
        $this->notices = [];
        $this->lastTag = null;
        $this->requireOpen();
        // (B2) The mark of a failed load belongs to one transaction: read
        // the state before and after, so that it ends with that transaction.
        $this->transactionStatus();
        try {
            $this->afterCall(function () use ($fn, $what): void {
                if ((int) self::$ffi->$fn($this->conn) !== 0) {
                    throw self::failure((string) self::cstr(self::$ffi->smartwire_error($this->conn)), $what, [],
                                        $this->libSqlState());
                }
            });
        } finally {
            $this->transactionStatus();
        }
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
            $this->loadFailedTx = false;
            return self::TX_IDLE;
        }
        $status = (int) self::$ffi->smartwire_transaction_status($this->conn);
        if ($status === self::TX_IDLE) {
            $this->loadFailedTx = false;
        }
        // (B2) A load that failed in this transaction failed it, also when
        // the server finished the INSERT.
        return $this->loadFailedTx ? self::TX_FAILED : $status;
    }

    /** (B2) SmartWireLoad calls this after a failed load in the caller's transaction (see $loadFailedTx). */
    /**
     * (B2) Set the load guard of libsmartwire for one bulk-load INSERT: the
     * server may read only $file and write its logs only into $workdir.
     * Why: the server asks the client for files, and a wrong request must
     * never read another file of the caller.
     */
    private function loadGuardBegin(string $file, string $workdir): void
    {
        if ((int) self::$ffi->smartwire_load_guard_begin($this->conn, $file, $workdir) !== 0) {
            throw new SmartWireException('bulk load: cannot set the load guard: ' . self::cstr(self::$ffi->smartwire_error($this->conn)));
        }
    }

    /** (B2) End the guard: 1 = the server read the file to its end, 0 = never read it, -1 = no guard. */
    private function loadGuardEnd(): int
    {
        return (int) self::$ffi->smartwire_load_guard_end($this->conn);
    }

    private function failTransactionAfterLoad(): void
    {
        if ($this->inTransaction()) {
            $this->loadFailedTx = true;
        }
    }

    /**
     * (B2) With $loadFailedTx set, roll back and throw 40000 in place of a
     * COMMIT: the rows of the failed load must not be committed.
     */
    private function refuseCommitAfterFailedLoad(): void
    {
        if ($this->transactionStatus() === self::TX_IDLE || !$this->loadFailedTx) {
            return;
        }
        try {
            $this->txCall('smartwire_rollback', 'ROLLBACK');
        } finally {
            $this->loadFailedTx = false;
        }
        throw new SmartWireException('the transaction was rolled back, not committed: a load in it failed '
                                     . '(SQLSTATE 40000)', '40000');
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
        $this->lastTag = null;
        $this->requireOpen();
        $wire = $this->guardSql($sql, $params !== []);
        $owned = [];
        try {
            // (#235) The try covers the parameter loop: a refused parameter
            // must also free the unmanaged buffers of the parameters before it.
            [$arr, $n] = $this->cParams($params, $owned);
            // Zero parameters means there is nothing to bind (FFI cannot make
            // a zero-size array): same statement, same result, plain query.
            return $this->afterCall(fn() => $this->collect($n === 0
                ? $ffi->smartwire_query($this->conn, $wire)
                : $ffi->smartwire_query_params($this->conn, $wire, $n, $arr), $sql));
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
        $wire = $this->guardSql($sql, true);
        $ffi = self::$ffi;
        $st = $ffi->smartwire_prepare($this->conn, $wire);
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
        $this->lastTag = null;
        $this->requireOpen();
        $this->guardSql($sql);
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
            fn($arr, int $n, string $wire) => $ffi->smartwire_stmt_stream($this->conn, $st, $n, $arr), $byName, $valueMode, $onEnd);
    }

    /** @internal (#985) SmartWireStatement::executeBatch() */
    private function stmtBatch(\FFI\CData $st, string $sql, int $nparams, array $sets): array
    {
        $this->notices = [];
        $this->lastTag = null;
        $this->requireOpen();
        $this->guardSql($sql);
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
     *   - int for BYTEINT, SMALLINT, INTEGER, BIGINT and OID (the object
     *     ids of the catalog views),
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

    /* ---- (B2) bulk load (CATALOG-AND-LOAD.md section 7) ----------------- */

    /**
     * (B2) Load rows from memory into a table with ONE external-table
     * INSERT (CATALOG-AND-LOAD.md 7.1):
     *
     *   $r = $nz->loadRows('orders', [[1, 'a'], [2, 'b']], ['id', 'name']);
     *   $r->getInserted();  // from the INSERT command tag
     *
     * - $rows: lists (one value per column) or arrays keyed by column name
     *   (every row must have exactly the keys of the first row). A value is
     *   null, bool, int, float, string, a \DateTimeInterface in UTC
     *   (TIMESTAMP), or a SmartWireValue (bytes, decimal, date, time).
     * - $columns: names, or [name, type] pairs. For a new table a pair
     *   gives the type; a bare name takes the type from the type rules of
     *   bulk-load.json, read from EVERY value. For an existing table the
     *   types of the table decide.
     * - Names read as SQL reads them: a plain name folds to the case of the
     *   server ('orders' loads ORDERS); '"orders"' keeps its case. A plain
     *   name with a '.' is refused: give $schema, or quote the name.
     * - $schema null is the current schema. $create: 'if_missing' or 'never'.
     * - $maxErrors: the bad rows that the load may leave out (0: one bad row
     *   fails the load). A row is never dropped in silence.
     * - Transactions: with no transaction open the load runs CREATE TABLE
     *   and the INSERT in one transaction of its own. In your transaction it
     *   never commits. A failure after the INSERT was sent marks your
     *   transaction failed: only ROLLBACK runs, and commit() rolls back and
     *   throws 40000. Call rollBack().
     * - The rows go through a private temporary directory (mode 0700, inside
     *   local_data_dir when it is set) that is deleted in every case.
     * @param iterable<array<int|string, mixed>> $rows
     * @param list<string|array{0: string, 1: ?string}>|null $columns
     * @throws \InvalidArgumentException a wrong argument, before any statement
     * @throws SmartWireBadRowsException the server refused more rows than $maxErrors (SQLSTATE 22000)
     * @throws SmartWireLoadException another failure of the load, with the SQLSTATE of the server
     * @throws SmartWireException a failure before the INSERT (a missing table with create 'never': 42704)
     */
    public function loadRows(string $table, iterable $rows, ?array $columns = null, ?string $schema = null,
                             string $create = 'if_missing', int $maxErrors = 0): SmartWireLoadResult
    {
        $this->requireOpen();
        return SmartWireLoad::rows($this, $this->localDataDir, $table, $rows, $columns, $schema, $create, $maxErrors);
    }

    /**
     * (B2) Load a CSV file into a table (CATALOG-AND-LOAD.md 7.1), with the
     * rules of loadRows():
     *
     *   $nz->loadCsv('orders', '/data/orders.csv');
     *
     * The file is UTF-8 (a BOM is removed). $header true: the first record
     * names the columns; $columns replaces those names. An unquoted empty
     * field is NULL, a quoted empty field ("") is the empty string. Empty
     * lines are skipped. For a new table the type of each column comes from
     * the text rules and type rules of bulk-load.json, read from every row.
     * A bad row names its CSV line. $quote null reads no quotes.
     * @param list<string|array{0: string, 1: ?string}>|null $columns
     */
    public function loadCsv(string $table, string $path, bool $header = true, string $delimiter = ',',
                            ?string $quote = '"', ?array $columns = null, ?string $schema = null,
                            string $create = 'if_missing', int $maxErrors = 0): SmartWireLoadResult
    {
        $this->requireOpen();
        return SmartWireLoad::csv($this, $this->localDataDir, $table, $path, $header, $delimiter, $quote, $columns,
                                  $schema, $create, $maxErrors);
    }

    /* ---- (#952) catalog API and DDL reconstruction ---------------------- */

    /** (#952) The catalog document of this connection; null = the shipped copy. */
    private ?SmartWireCatalog $catalog = null;

    /** @var list<int>|null (#952) the NPS version, read once for each connection */
    private ?array $npsVersion = null;

    /** (names) the identifier_case of the server, read once for each connection */
    private ?string $identifierCase = null;

    /**
     * (names) The identifier_case of the server ('UPPERCASE' on both lab
     * appliances). The catalog query 'identifier_case' reads it once for
     * each connection. A value with no active identifier_folds row is an
     * error, never a guess.
     * @throws SmartWireException
     */
    public function identifierCase(): string
    {
        if ($this->identifierCase === null) {
            $doc = $this->catalogDoc();
            $row = $doc->query($doc->foldSpec()['query'], $this->npsVersion());
            $rows = SmartWireCatalog::checkRows($row, $this->catalogRun($row, []));
            if (count($rows) !== 1) {
                throw new SmartWireException(sprintf('the server gave %d identifier_case rows, not 1', count($rows)));
            }
            $value = $rows[0]['identifier_case'] ?? null;
            $doc->foldName($value, 'x');      // an unknown case is an error now
            $this->identifierCase = $value;
        }
        return $this->identifierCase;
    }

    /**
     * (names) Read a name the way an SQL statement reads it: a plain name
     * folds to the identifier_case of the server (admin is ADMIN on an
     * UPPERCASE system); a name in double quotes keeps its exact case
     * ('"MixedCase"', and "" is one quote). Every named catalog function
     * and the bulk load use this one function. It sends the
     * identifier_case query once for each connection, and none for a name
     * in quotes.
     * @throws SmartWireException for an unknown identifier_case, a quoted
     *         name that is not complete, or a name that is not text
     */
    public function foldName($name): string
    {
        $this->requireOpen();
        $doc = $this->catalogDoc();
        $quoted = is_string($name) && strncmp(SmartWireCatalog::trimName($name), '"', 1) === 0;
        return $doc->foldName($quoted ? null : $this->caseFor($name), $name);
    }

    /** The identifier_case for a plain name; null for a value that is not text (foldName() refuses it). */
    private function caseFor($name): ?string
    {
        return is_string($name) ? $this->identifierCase() : null;
    }

    /** (names) $params with each name and LIKE pattern folded by foldName(). */
    private function foldParams(array $params): array
    {
        return $this->catalogDoc()->foldParams($params, fn() => $this->identifierCase());
    }

    /** (names) catalogQuery() of a named function: a plain name folds first. */
    private function named(string $key, array $params = []): array
    {
        return $this->catalogQuery($key, $this->foldParams($params));
    }

    /**
     * (#952) Use another catalog document for the catalog methods of this
     * connection: the text of a catalog-queries.json file with a row that a
     * site added or changed. null goes back to the shipped copy. The
     * document is data that this application chose; no connection string
     * and no environment variable can set it.
     * @throws SmartWireException when the text is not a catalog document
     */
    public function setCatalog(?string $json): void
    {
        $this->catalog = $json === null ? null : new SmartWireCatalog($json);
        $this->identifierCase = null;     // another document can have other fold rows
    }

    private function catalogDoc(): SmartWireCatalog
    {
        return $this->catalog ?? SmartWireCatalog::shipped();
    }

    /**
     * (#952) The version numbers of the server, for example [11, 2, 1, 10].
     * The catalog query 'nps_version' reads them once for each connection.
     * @return list<int>
     */
    public function npsVersion(): array
    {
        if ($this->npsVersion === null) {
            $row = $this->catalogDoc()->versionQuery();
            $rows = $this->catalogRun($row, []);
            // A missing version must never select a query row by chance.
            if (count($rows) !== 1 || !is_string($rows[0]['version'] ?? null)) {
                throw new SmartWireException("the catalog query 'nps_version' gave no version text");
            }
            $this->npsVersion = SmartWireCatalog::parseVersion($rows[0]['version']);
        }
        return $this->npsVersion;
    }

    /**
     * Run one query row and give its rows, keyed by the column names of the
     * file. The values are PHP int, float and bool where the column has
     * such a type, else strings; null is SQL NULL.
     */
    private function catalogRun(array $row, array $params, bool $allDatabases = false): array
    {
        [$sql, $values] = SmartWireCatalog::build($row, $params, $allDatabases);
        $res = $this->withValueMode(self::VALUES_SCALAR, fn() => $this->queryResult($sql, $values));
        $want = $row['columns'] ?? [];
        $have = array_map('strtolower', $res->getColumns());
        // The rows are keyed by the names of the file. If the server gives
        // other columns, a value would get the name of another column.
        if ($have !== $want) {
            throw new SmartWireException(sprintf(
                "the catalog query '%s' gave the columns (%s), not (%s) as the catalog file says",
                $row['key'] ?? '?', implode(', ', $have), implode(', ', $want)));
        }
        $out = [];
        foreach ($res->getValues() as $vals) {
            $out[] = array_combine($want, $vals);
        }
        return $out;
    }

    /**
     * (#952) Run the catalog query $key of catalog-queries.json and return
     * its rows. Each row is an array keyed by the lower-case column names
     * that the file gives for the query ('database', 'schema',
     * 'tablename', ...). BOOLEAN and integer columns are PHP bool and int.
     *
     * The named methods below (tables(), columns(), ...) call this method.
     * Use it directly for a key that has no method, for example a row that
     * a site added (setCatalog()).
     *
     * Rules of the parameters (the file is the contract):
     * - This generic call takes a name as NPS stores it: an unquoted name
     *   is upper case, a quoted name keeps its case. It does not fold the
     *   case and adds the quotes itself. The named methods (tables(),
     *   columns(), ...) fold a plain name first; see foldName().
     * - A parameter that is absent or null takes its default; for a
     *   pattern that is '%', which matches every name.
     * - A pattern is an NPS LIKE pattern. '_' matches any one character and
     *   backslash is the escape character: 'I952\_T' matches only I952_T.
     * - 'database' reads the catalog of another database.
     *
     * A failed read throws. A query for one object (columns(), keys(), the DDL
     * sources) throws with SQLSTATE 42704 when the object does not exist;
     * it never gives an empty list for it.
     *
     * @param array<string, string|int|null> $params parameter name => value
     * @param bool $allDatabases read the view that holds every database
     *        (the _xdb view of the row); the user needs the right to read it
     * @return list<array<string, string|int|float|bool|null>>
     * @throws SmartWireException
     */
    public function catalogQuery(string $key, array $params = [], bool $allDatabases = false): array
    {
        $row = $this->catalogDoc()->query($key, $this->npsVersion());
        return SmartWireCatalog::checkRows($row, $this->catalogRun($row, $params, $allDatabases));
    }

    /** (#952) The databases: database, owner, objid, defschema, encoding. */
    public function databases(?string $pattern = null): array
    {
        return $this->named('databases', ['database_pattern' => $pattern]);
    }

    /**
     * (#952) The schemas: database, schema, owner, schemaid. The system
     * schemas (schemaid up to 200000) are left out; $minSchemaId 0 lists
     * them too.
     */
    public function schemas(?string $pattern = null, ?string $database = null, ?int $minSchemaId = null): array
    {
        return $this->named('schemas', ['database' => $database, 'schema_pattern' => $pattern,
                                               'min_schemaid' => $minSchemaId]);
    }

    /**
     * (#952) The tables: database, schema, tablename, objtype ('TABLE',
     * 'EXTERNAL TABLE', 'TEMP TABLE'), owner, description, objid.
     */
    public function tables(?string $schemaPattern = null, ?string $tablePattern = null,
                           ?string $database = null, ?string $objtypePattern = null): array
    {
        return $this->named('tables', ['database' => $database, 'schema_pattern' => $schemaPattern,
            'table_pattern' => $tablePattern, 'objtype_pattern' => $objtypePattern]);
    }

    /** (#952) The views: database, schema, viewname, owner, description, objid. */
    public function views(?string $schemaPattern = null, ?string $viewPattern = null,
                          ?string $database = null): array
    {
        return $this->named('views', ['database' => $database, 'schema_pattern' => $schemaPattern,
                                             'view_pattern' => $viewPattern]);
    }

    /**
     * (#952) The columns of one table, view or sequence, in order:
     * attnum, attname, format_type ('CHARACTER VARYING(20)'), attnotnull,
     * coldefault, description and more. Throws when the relation does not
     * exist.
     */
    public function columns(string $schema, string $relation, ?string $database = null): array
    {
        return $this->named('columns', ['database' => $database, 'schema' => $schema,
                                               'relation' => $relation]);
    }

    /**
     * (#952) The stored procedures: database, schema, procedure,
     * proceduresignature, arguments ('(INTEGER, CHARACTER VARYING(20))'),
     * returns and more. One row for each overload.
     */
    public function procedures(?string $schemaPattern = null, ?string $procedurePattern = null,
                               ?string $database = null): array
    {
        return $this->named('procedures', ['database' => $database, 'schema_pattern' => $schemaPattern,
                                                  'procedure_pattern' => $procedurePattern]);
    }

    /** (#952) The synonyms: database, schema, synonym_name, refdatabase, refschema, refobjname, ... */
    public function synonyms(?string $schemaPattern = null, ?string $synonymPattern = null,
                             ?string $database = null): array
    {
        return $this->named('synonyms', ['database' => $database, 'schema_pattern' => $schemaPattern,
                                                'synonym_pattern' => $synonymPattern]);
    }

    /** (#952) The sequences: database, schema, seqname, owner, objid. */
    public function sequences(?string $schemaPattern = null, ?string $sequencePattern = null,
                              ?string $database = null): array
    {
        return $this->named('sequences', ['database' => $database, 'schema_pattern' => $schemaPattern,
                                                 'sequence_pattern' => $sequencePattern]);
    }

    /**
     * (CATALOG-AND-LOAD.md section 3) The storage of each table and
     * external table: schema, tablename, objtype, owner, reldistmethod,
     * allocated_bytes, used_bytes, skew, objid. The byte and skew columns
     * are null for a table with no data on disk: null means "no storage",
     * never 0. $minObjId 0 lists the system tables too.
     */
    public function tableSizes(?string $schemaPattern = null, ?string $tablePattern = null,
                               ?string $database = null, ?int $minObjId = null): array
    {
        return $this->named('table_sizes', ['database' => $database, 'schema_pattern' => $schemaPattern,
                                                   'table_pattern' => $tablePattern, 'min_objid' => $minObjId]);
    }

    /**
     * The sessions: id, pid, username, dbname, type, conntime, status,
     * command, priority, ipaddr, client_os_username. A user without the
     * ADMIN privilege sees only some sessions: a short list is a valid
     * answer, not an error.
     */
    public function sessions(?string $userPattern = null, ?string $databasePattern = null): array
    {
        return $this->named('sessions', ['user_pattern' => $userPattern,
                                                'database_pattern' => $databasePattern]);
    }

    /** The queries that run now (qs_sessionid, qs_sql, qs_state, ...). An empty list is a valid answer. */
    public function runningQueries(): array
    {
        return $this->named('running_queries');
    }

    /**
     * The recent queries, newest first (qh_user, qh_database, qh_sql,
     * qh_tsubmit, ...). NPS keeps only the recent ones. Without the ADMIN
     * privilege NPS gives the rows of other users with qh_user,
     * qh_database and qh_sql null; a pattern skips them.
     */
    public function queryHistory(?string $userPattern = null, ?string $databasePattern = null): array
    {
        return $this->named('query_history', ['user_pattern' => $userPattern,
                                                     'database_pattern' => $databasePattern]);
    }

    /** The users (username, owner, createdate, ...). Without the ADMIN privilege: only the own user. */
    public function users(?string $userPattern = null): array
    {
        return $this->named('users', ['user_pattern' => $userPattern]);
    }

    /** The groups that the user may see (groupname, owner, ...). */
    public function groups(?string $groupPattern = null): array
    {
        return $this->named('groups', ['group_pattern' => $groupPattern]);
    }

    /** The (groupname, username) pairs of the groups. */
    public function groupMembers(?string $groupPattern = null, ?string $userPattern = null): array
    {
        return $this->named('group_members', ['group_pattern' => $groupPattern,
                                                     'user_pattern' => $userPattern]);
    }

    /**
     * The user-defined functions, one row for each signature (function,
     * arguments, returns, functionsignature, ...). $minObjId 0 also lists
     * the built-in functions.
     */
    public function functions(?string $schemaPattern = null, ?string $functionPattern = null,
                              ?string $database = null, ?int $minObjId = null): array
    {
        return $this->named('functions', ['database' => $database, 'schema_pattern' => $schemaPattern,
            'function_pattern' => $functionPattern, 'min_objid' => $minObjId]);
    }

    /** The user-defined aggregates, one row for each signature. $minObjId 0 also lists the built-in ones. */
    public function aggregates(?string $schemaPattern = null, ?string $aggregatePattern = null,
                               ?string $database = null, ?int $minObjId = null): array
    {
        return $this->named('aggregates', ['database' => $database, 'schema_pattern' => $schemaPattern,
            'aggregate_pattern' => $aggregatePattern, 'min_objid' => $minObjId]);
    }

    /**
     * A search across the object types of a database: tables, external
     * tables, views, sequences, synonyms, procedures and more (objtype).
     */
    public function objects(?string $schemaPattern = null, ?string $objectPattern = null,
                            ?string $objtypePattern = null, ?string $database = null, ?int $minObjId = null): array
    {
        return $this->named('objects', ['database' => $database, 'schema_pattern' => $schemaPattern,
            'object_pattern' => $objectPattern, 'objtype_pattern' => $objtypePattern, 'min_objid' => $minObjId]);
    }

    /**
     * The plain views only (objtype 'VIEW'): never a materialized, system
     * or management view. The DDL export lists views with it.
     */
    public function plainViews(?string $schemaPattern = null, ?string $viewPattern = null,
                               ?string $database = null): array
    {
        return $this->named('plain_views', ['database' => $database, 'schema_pattern' => $schemaPattern,
                                                   'view_pattern' => $viewPattern]);
    }

    /**
     * The options of one external table: a list with one row (dataobject
     * and each option of the USING clause). Throws with SQLSTATE 42704 when
     * the external table does not exist.
     */
    public function externalTable(string $schema, string $relation, ?string $database = null): array
    {
        return $this->named('external_table', ['database' => $database, 'schema' => $schema,
                                                      'relation' => $relation]);
    }

    /**
     * (#952) The keys of one table: ['primary_key' => rows, 'unique_keys'
     * => rows, 'foreign_keys' => rows, 'referencing_keys' => rows]. Each
     * list has one row for each key column, in key order. foreign_keys are
     * the keys of this table that refer to other tables; referencing_keys
     * are the foreign keys of other tables that refer to this table. NPS
     * records keys and does not enforce them. A table with no key gives
     * four empty lists; a failed read throws.
     * @return array<string, list<array<string, mixed>>>
     */
    public function keys(string $schema, string $relation, ?string $database = null): array
    {
        $p = $this->foldParams(['database' => $database, 'schema' => $schema, 'relation' => $relation]);
        // The key queries give no row for a table with no key and for a table
        // that does not exist. The query 'table' tells the two cases apart
        // and throws 42704 for a table that is not there.
        $this->catalogQuery('table', $p);
        $out = [];
        foreach (['primary_key', 'unique_keys', 'foreign_keys', 'referencing_keys'] as $key) {
            $out[$key] = $this->catalogQuery($key, $p);
        }
        return $out;
    }

    /**
     * (#952) The CREATE statements of one object, built from the catalog
     * with the DDL rules of catalog-queries.json. $kind is 'table', 'external_table',
     * 'view', 'procedure', 'synonym' or 'sequence'. The list holds the CREATE
     * statement first, then one COMMENT ON statement for each comment.
     * Each statement ends with ';'. Run them one by one with execute().
     *
     * $params takes the parameter names of the rule:
     *   table      schema, relation, [database]
     *   view       schema, view, [database]
     *   procedure  schema, procedure, arguments, [database]; arguments is
     *              the text of the ARGUMENTS column of procedures(), for
     *              example '(INTEGER, CHARACTER VARYING(20))'
     *   synonym    schema, synonym, [database]
     *   sequence   database, schema, sequence (all three are needed)
     *
     * A table gives its columns, types, NOT NULL, DEFAULT, primary, unique
     * and foreign keys, DISTRIBUTE ON and ORGANIZE ON. An object that does
     * not exist throws (SQLSTATE 42704). An EXTERNAL TABLE or a TEMP TABLE
     * throws (SQLSTATE 0A000). The result is never empty.
     * @param array<string, string|null> $params
     * @return list<string>
     * @throws SmartWireException
     */
    public function ddlStatements(string $kind, array $params): array
    {
        $params = $this->foldParams($params);
        return $this->catalogDoc()->renderDdl($kind, $this->npsVersion(), $params,
            fn(string $key, array $p) => $this->catalogRun($this->catalogDoc()->query($key, $this->npsVersion()), $p));
    }

    /**
     * (#952) The DDL of one object as one text: the statements of
     * ddlStatements(), each on a new line. $schema, $name and $database are
     * names as an SQL statement reads them (a plain name folds to the
     * identifier_case of the server, a name in double quotes keeps its case;
     * see foldName()). $arguments is needed for a procedure, and $database for a
     * sequence.
     *
     *     echo $nz->ddl('table', 'ADMIN', 'ORDERS');
     *     echo $nz->ddl('procedure', 'ADMIN', 'P', null, '(INTEGER)');
     *
     * @throws SmartWireException as ddlStatements()
     */
    public function ddl(string $kind, string $schema, string $name, ?string $database = null,
                        ?string $arguments = null): string
    {
        $doc = $this->catalogDoc();
        $version = $this->npsVersion();
        $params = ['schema' => $schema, $doc->ddlNameParam($kind, $version) => $name];
        // Pass 'database' and 'arguments' only when they have a value, or
        // when the rule knows them: the rule then reports a missing one.
        $known = $doc->ddlParamNames($kind, $version);
        foreach (['database' => $database, 'arguments' => $arguments] as $k => $v) {
            if ($v !== null || in_array($k, $known, true)) {
                $params[$k] = $v;
            }
        }
        return implode("\n", $this->ddlStatements($kind, $params));
    }

    /**
     * The DDL of the objects of one schema, as a list of statements in the
     * order in which they must run (the ddl.export order of the file).
     *
     *     foreach ($nz->exportDdl('ADMIN', null, ['table', 'view']) as $stmt) { $target->execute($stmt); }
     *
     * The export holds six kinds: sequence, table, external_table, view,
     * procedure and synonym. It does not export functions, aggregates,
     * libraries or materialized views, and a schema that holds them is not
     * an error. $schema and $database are names as an SQL statement reads them: a
     * plain name folds to the identifier_case of the server ('admin' finds
     * ADMIN), a name in double quotes keeps its case ('"admin"' finds no
     * schema on an UPPERCASE system). A schema that does not exist throws with SQLSTATE 42704. $database null is the current
     * database. $objects limits the kinds (case does not matter); an empty
     * list, a value that is not a list of text or an unknown kind throws.
     * A rule that refuses a listed object, or a listed object that is
     * gone, throws an error that names the object: the call never returns
     * a partial export. An existing schema with no object of the six kinds
     * gives an empty list.
     * @param list<string>|null $objects
     * @return list<string>
     * @throws SmartWireException
     */
    public function exportDdl(string $schema, ?string $database = null, ?array $objects = null): array
    {
        $doc = $this->catalogDoc();
        $version = $this->npsVersion();
        if ($schema === '') {
            throw new SmartWireException('the DDL export needs a schema name');
        }
        $folded = $this->foldParams(['schema' => $schema, 'database' => $database]);
        [$schema, $database] = [$folded['schema'], $folded['database']];
        return $doc->exportDdl($version, $schema, $database, $objects, function (string $key, array $p) use ($doc, $version): array {
            $row = $doc->query($key, $version);
            return SmartWireCatalog::checkRows($row, $this->catalogRun($row, $p));
        });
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
     * The command tag of the last statement, for example 'INSERT 0 5' or
     * 'SELECT'. For a text with several statements it is the tag of the last
     * one. It is null before the first statement, after a statement that
     * failed, after a stream (a stream gives its rows one at a time and has
     * no tag here) and after a transaction call. It is the same text as
     * getTag() of the result.
     */
    public function statusMessage(): ?string
    {
        $this->requireOpen();
        return $this->lastTag;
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

    /**
     * Check the SQL text before anything is sent: no NUL byte, and, inside
     * transaction(), no COMMIT or ROLLBACK statement. Such a statement
     * would end the transaction in the middle of the block, and the rest of
     * the block would run in a new transaction that the caller did not ask
     * for; an exception after it could no longer undo the part that was
     * committed.
     */
    private function guardSql(string $sql, bool $binds = false): string
    {
        self::refuseNulInSql($sql);
        if ($this->txBlock && self::endsTransaction($sql)) {
            throw new SmartWireException(
                'COMMIT or ROLLBACK in the SQL text inside transaction(): the block commits or rolls back '
                . 'at its end; nothing was sent', '25000');
        }
        // (B2) After a failed load in this transaction only ROLLBACK (or
        // ABORT) may run: a COMMIT in the SQL text would store the rows of
        // the failed load. The server does not know that the load failed.
        if ($this->loadFailedTx && $this->transactionStatus() !== self::TX_IDLE
            && !in_array(self::firstWord($sql), ['ROLLBACK', 'ABORT'], true)) {
            throw new SmartWireException(
                'the transaction failed: a load in it failed after its INSERT ran; call rollBack(); nothing was sent',
                '25P02');
        }
        // (B2) The SET DATESTYLE guard of libsmartwire ends a "--" comment
        // only at LF, does not count nested block comments and reads only a
        // plain word. NPS accepts SET "DATESTYLE" and SET "datestyle" too
        // (live 7.2 and 11.2), and the date reads then break. So this layer
        // makes the decision with the server's rules.
        if (SmartWireCatalog::setsDatestyle($sql)) {
            throw new SmartWireException(
                'SET DATESTYLE is refused: the library reads DATE and TIMESTAMP text in the ISO style only, '
                . 'and another DateStyle makes it decode dates wrongly (#488); format a date in SQL with '
                . 'TO_CHAR; nothing was sent');
        }
        if ($binds) {
            // (B2) libsmartwire puts each bound value into the text as a
            // literal. The server must read the text as this layer does, so
            // a literal, quoted name or comment that does not end is refused
            // here with the server's rules ("--" ends at CR or LF). Example:
            // in "SELECT 1 --'<CR>, '<LF> ?" the server sees a literal that
            // starts after the CR and does not end, so the "?" is no
            // placeholder, and a value put there would run as SQL.
            try {
                SmartWireCatalog::codePositions($sql);
            } catch (SmartWireException $e) {
                throw new SmartWireException('the SQL text with placeholders has an ' . $e->getMessage()
                    . ' (a "--" comment ends at CR or LF); no value was bound and nothing was sent', '42601');
            }
        }
        return SmartWireCatalog::lineEndsForC($sql);
    }

    /**
     * True when a statement of the SQL text is COMMIT, COMMIT WORK, END,
     * ROLLBACK or ABORT. A statement starts at the first code character and
     * after each ';' outside literals, quoted names and comments (block
     * comments nest). When the text cannot be split (an unterminated
     * literal or comment), the first keyword and every ROLLBACK or ABORT
     * word count, so that the check may refuse more, never less.
     */
    /** (B2) The first word of the SQL text in upper case, after blanks and comments; '' when there is none. */
    private static function firstWord(string $sql): string
    {
        try {
            $code = SmartWireCatalog::codePositions($sql);
        } catch (SmartWireException $e) {
            return '';
        }
        foreach ($code as $i) {
            return preg_match('/\G[A-Za-z_]+/', $sql, $m, 0, $i) ? strtoupper($m[0]) : '';
        }
        return '';
    }

    private static function endsTransaction(string $sql): bool
    {
        // Most SQL has no such word: skip the scan of a long statement.
        if (!preg_match('/\b(?:commit|end|rollback|abort)\b/i', $sql)) {
            return false;
        }
        $words = ['COMMIT', 'END', 'ROLLBACK', 'ABORT'];
        try {
            $code = SmartWireCatalog::codePositions($sql);
        } catch (SmartWireException $e) {
            if (preg_match('/\G\s*([A-Za-z_]+)/', $sql, $m)
                && in_array(strtoupper($m[1]), ['COMMIT', 'END'], true)) {
                return true;
            }
            return (bool) preg_match('/\b(?:rollback|abort)\b/i', $sql);
        }
        $start = true;
        foreach ($code as $i) {
            if ($sql[$i] === ';') {
                $start = true;
            } elseif ($start) {
                $start = false;
                if (preg_match('/\G[A-Za-z_]+/', $sql, $m, 0, $i) && in_array(strtoupper($m[0]), $words, true)) {
                    return true;
                }
            }
        }
        return false;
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
            // (#952) OID is the type of the object ids in the catalog views
            // (OBJID): an unsigned 32-bit number, so it fits a PHP int.
            case 20: case 21: case 23: case 2500: case 26:   // BIGINT, SMALLINT, INTEGER, BYTEINT, OID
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
            $tag = self::cstr($ffi->smartwire_result_tag($res));
            $this->lastTag = $tag;
            return new SmartWireResult($rows, $names, $tag,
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
 * ssl_verify, ssl_root_cert, local_data_dir, char_varchar_encoding, json_encoding,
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
                              'ssl_root_cert', 'local_data_dir', 'char_varchar_encoding', 'json_encoding',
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
                      $drain, $d['char_varchar_encoding'] ?? null, $session, $d['json_encoding'] ?? null)
                : SmartWire::connect($d['host'], $db, (string) $username, (string) $password, $port, $level,
                      $lib, $d['local_data_dir'] ?? null, $d['ssl_verify'] ?? null,
                      $d['ssl_root_cert'] ?? null, $fs, $drain, $d['char_varchar_encoding'] ?? null, $session,
                      $d['json_encoding'] ?? null);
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
     * escape), -- comments to the end of the line and block comments (they nest). A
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
                $j = SmartWireCatalog::lineCommentEnd($sql, $i);
                $out .= substr($sql, $i, $j - $i);
                $i = $j;
            } elseif ($ch === '/' && ($sql[$i + 1] ?? '') === '*') {
                // NPS block comments nest: count the depth, so that a '?' after
                // the first closing pair of a nested comment is still inside it.
                $j = SmartWireCatalog::skipBlockComment($sql, $i);
                if ($j === null) {
                    return [$out . substr($sql, $i), $names === [] ? null : $names, $names === [] ? $positional : count($names)];
                }
                $out .= substr($sql, $i, $j - $i);
                $i = $j;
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

/**
 * (#952) The reader of catalog-queries.json and the renderer of DDL.
 *
 * catalog-queries.json holds every catalog query and every DDL rule of the
 * SmartWire drivers as data. This class picks the row for a key and the
 * server version, builds the SQL text, and renders the DDL statements of an
 * object. It holds no catalog SQL and no DDL rule: a change of a query or of
 * a rule is a change of the file. The SmartWire catalog methods
 * (tables(), columns(), ddl() and so on) use the copy that this file ships
 * in SHIPPED_JSON. The copy is byte-equal to
 * smartwire-drivers/catalog-queries.json (test/catalog_952_test.php proves
 * it), and it is in this file because the SmartWire packages install one
 * PHP file. SmartWire::setCatalog() takes another document, for a site that
 * adds or changes a row.
 */
final class SmartWireCatalog
{
    /** @var array<string, mixed> the decoded document */
    private array $doc;

    private static ?self $shipped = null;

    /**
     * @param string|null $json the text of a catalog-queries.json document;
     *        null = the copy that this file ships
     * @throws SmartWireException when the text is not a catalog document
     */
    public function __construct(?string $json = null)
    {
        $doc = json_decode($json ?? self::SHIPPED_JSON, true);
        // A document without these parts would give "no row" for every key.
        // That must be an error here, with its cause, not at the first query.
        if (!is_array($doc) || !is_array($doc['queries'] ?? null)
            || !is_array($doc['ddl']['objects'] ?? null)
            || !is_string($doc['ddl']['statement_terminator'] ?? null)
            || $doc['ddl']['statement_terminator'] === '') {
            throw new SmartWireException(
                'the catalog document is not valid: it needs "queries", "ddl.objects" and '
                . '"ddl.statement_terminator"' . (is_array($doc) ? '' : ' (' . json_last_error_msg() . ')'));
        }
        $this->doc = $doc;
    }

    /** The reader of the shipped copy (made once for each process). */
    public static function shipped(): self
    {
        return self::$shipped ??= new self();
    }

    /**
     * The numbers of an NPS version: 'Release 7.2.1.11-P2 [Build 7]' or
     * '11.2.1.10' gives [11, 2, 1, 10].
     * @return list<int>
     */
    public static function parseVersion(string $text): array
    {
        $at = strpos($text, 'Release');
        $tail = $at === false ? $text : substr($text, $at + 7);
        if (!preg_match('/\d+(?:\.\d+)*/', $tail, $m)) {
            throw new SmartWireException("no NPS version in '$text'");
        }
        return array_map('intval', explode('.', $m[0]));
    }

    /** A bound compares on as many numbers as it has: max_nps "7.2" holds 7.2.1.11. */
    private static function inRange(array $row, array $version): bool
    {
        foreach (['min_nps' => -1, 'max_nps' => 1] as $field => $bad) {
            if (($row[$field] ?? null) === null) {
                continue;
            }
            $bound = self::parseVersion((string) $row[$field]);
            $have = array_slice($version, 0, count($bound));
            if (($have <=> $bound) === $bad) {
                return false;
            }
        }
        return true;
    }

    /** The first active row, in rule_order, whose version range holds $version. */
    private static function pick(array $rows, array $version, string $what): array
    {
        usort($rows, fn($a, $b) => ($a['rule_order'] ?? 0) <=> ($b['rule_order'] ?? 0));
        foreach ($rows as $row) {
            if (($row['is_active'] ?? false) === true && self::inRange($row, $version)) {
                return $row;
            }
        }
        throw new SmartWireException(sprintf(
            'the catalog has no active row for %s on NPS %s', $what, implode('.', $version)));
    }

    /**
     * The query row for $key on the server version $version.
     * @param list<int> $version as parseVersion() gives it
     */
    public function query(string $key, array $version): array
    {
        return self::pick(array_values(array_filter($this->doc['queries'],
            fn($r) => ($r['key'] ?? null) === $key)), $version, "the query '$key'");
    }

    /**
     * The query row that reads the server version. No version is known
     * before it runs, so this is the first active row of the key
     * 'nps_version', whatever its version range is.
     */
    public function versionQuery(): array
    {
        $rows = array_values(array_filter($this->doc['queries'],
            fn($r) => ($r['key'] ?? null) === 'nps_version' && ($r['is_active'] ?? false) === true));
        usort($rows, fn($a, $b) => ($a['rule_order'] ?? 0) <=> ($b['rule_order'] ?? 0));
        if ($rows === []) {
            throw new SmartWireException("the catalog has no active row for the query 'nps_version'");
        }
        return $rows[0];
    }

    /** The DDL rule row of the object kind $name ('table', 'view', ...) on $version. */
    public function ddlObject(string $name, array $version): array
    {
        return self::pick(array_values(array_filter($this->doc['ddl']['objects'],
            fn($o) => ($o['object'] ?? null) === $name)), $version, "the DDL object '$name'");
    }

    /**
     * The end of a "--" comment that starts at $i: the position of the first
     * "\r" or "\n" after it, or the length of the text. A bare "\r" ends the
     * comment too. A scanner that ended it only at "\n" would read the text
     * after a "\r" as comment, while a server that takes "\r" as a line end
     * reads it as SQL: a ';' there would pass a check and still run.
     */
    public static function lineCommentEnd(string $text, int $i): int
    {
        return $i + strcspn($text, "\r\n", $i);
    }

    /**
     * The end of a block comment that starts at $i (the position of its
     * "/*"): the position after its closing "*" and "/". NPS block comments
     * NEST (live on NPS 7.2 and 11.2): "/* a /* b *\/ c *\/" is ONE comment.
     * So this counts the depth; a scanner that stops at the first closing
     * pair would read the text after it as code.
     * @return int|null null when the comment does not end
     */
    public static function skipBlockComment(string $text, int $i): ?int
    {
        $n = strlen($text);
        $depth = 1;
        $j = $i + 2;
        while ($j < $n) {
            if ($text[$j] === '/' && ($text[$j + 1] ?? '') === '*') {
                $depth++;
                $j += 2;
            } elseif ($text[$j] === '*' && ($text[$j + 1] ?? '') === '/') {
                $depth--;
                $j += 2;
                if ($depth === 0) {
                    return $j;
                }
            } else {
                $j++;
            }
        }
        return null;
    }

    /**
     * The positions of the code characters of an SQL text: every non-blank
     * character outside comments. A literal or a quoted name counts once,
     * at its opening quote. A "--" comment runs to the end of its line and
     * a block comment nests (skipBlockComment()).
     * @return list<int>
     * @throws SmartWireException for a literal, quoted name or block
     *         comment that does not end
     */
    public static function codePositions(string $text): array
    {
        $out = [];
        $n = strlen($text);
        for ($i = 0; $i < $n;) {
            $ch = $text[$i];
            if ($ch === "'" || $ch === '"') {
                $j = $i + 1;
                while (true) {
                    $k = strpos($text, $ch, $j);
                    if ($k === false) {
                        throw new SmartWireException(sprintf('unterminated %s at offset %d',
                            $ch === "'" ? 'string literal' : 'quoted identifier', $i));
                    }
                    if ($k + 1 < $n && $text[$k + 1] === $ch) {      // '' or "" inside the text
                        $j = $k + 2;
                        continue;
                    }
                    break;
                }
                $out[] = $i;
                $i = $k + 1;
            } elseif ($ch === '-' && ($text[$i + 1] ?? '') === '-') {
                $i = self::lineCommentEnd($text, $i);
            } elseif ($ch === '/' && ($text[$i + 1] ?? '') === '*') {
                $end = self::skipBlockComment($text, $i);
                if ($end === null) {
                    throw new SmartWireException("unterminated /* comment at offset $i");
                }
                $i = $end;
            } else {
                if (!ctype_space($ch)) {
                    $out[] = $i;
                }
                $i++;
            }
        }
        return $out;
    }

    /**
     * (B2) The SQL text for libsmartwire. The C scanners of libsmartwire
     * (the placeholder scan that puts a bound value into the text, the
     * one-statement check of a batch and the first-keyword check) end a "--"
     * comment only at LF. NPS ends it at the first CR or LF (live on NPS
     * 7.2 and 11.2). So the text after a bare CR is SQL for the server and
     * comment for C: a "?" there would not be bound, and a quote there
     * would move every later literal. This function puts an LF after each
     * bare CR that ends a "--" comment. The server reads CR LF as one line
     * end, so the statement does not change, and C now ends the comment at
     * the same place as the server. A text with a literal, a quoted name or
     * a block comment that does not end is given back as it is from that
     * point: C and the server refuse it.
     */
    public static function lineEndsForC(string $text): string
    {
        if (strpos($text, "\r") === false) {
            return $text;
        }
        $n = strlen($text);
        $out = '';
        $from = 0;
        for ($i = 0; $i < $n;) {
            $ch = $text[$i];
            if ($ch === "'" || $ch === '"') {
                $j = $i + 1;
                while (true) {
                    $k = strpos($text, $ch, $j);
                    if ($k === false) {
                        return $out . substr($text, $from);
                    }
                    if ($k + 1 < $n && $text[$k + 1] === $ch) {
                        $j = $k + 2;
                        continue;
                    }
                    break;
                }
                $i = $k + 1;
            } elseif ($ch === '-' && ($text[$i + 1] ?? '') === '-') {
                $j = self::lineCommentEnd($text, $i);
                if ($j < $n && $text[$j] === "\r" && ($text[$j + 1] ?? '') !== "\n") {
                    $out .= substr($text, $from, $j + 1 - $from) . "\n";
                    $from = $j + 1;
                }
                $i = $j;
            } elseif ($ch === '/' && ($text[$i + 1] ?? '') === '*') {
                $end = self::skipBlockComment($text, $i);
                if ($end === null) {
                    return $out . substr($text, $from);
                }
                $i = $end;
            } else {
                $i++;
            }
        }
        return $out . substr($text, $from);
    }

    /**
     * (B2) True when a statement of the SQL text is SET [SESSION | LOCAL]
     * DATESTYLE. The parameter name may be a plain word or a quoted name:
     * NPS accepts SET "DATESTYLE" and SET "datestyle" (live on 7.2 and
     * 11.2), so a quoted name counts by its content ("" is one quote),
     * without regard to case. Statements split at a ';' outside literals,
     * quoted names and comments; a "--" comment ends at CR or LF and block
     * comments nest, as the server reads them. The check stops at a
     * literal, quoted name or block comment that does not end: the server
     * refuses such a text, so nothing after that point runs.
     */
    public static function setsDatestyle(string $text): bool
    {
        if (stripos($text, 'datestyle') === false) {
            return false;
        }
        $n = strlen($text);
        $i = 0;
        $start = true;
        $words = [];
        while (true) {
            $tok = self::sqlToken($text, $i, $n);
            if ($tok === null) {
                return false;
            }
            [$type, $value] = $tok;
            if ($type === ';') {
                $start = true;
                $words = [];
                continue;
            }
            if (!$start) {
                continue;
            }
            $words[] = ($type === 'word' || $type === 'name') ? strtoupper($value) : "\0";
            if ($words[0] !== 'SET') {
                $start = false;
                continue;
            }
            $k = count($words);
            if ($k === 2 && ($words[1] === 'SESSION' || $words[1] === 'LOCAL')) {
                continue;
            }
            if ($k >= 2) {
                if ($words[$k - 1] === 'DATESTYLE') {
                    return true;
                }
                $start = false;
            }
        }
    }

    /**
     * (B2) The next token of an SQL text from $i, after blanks and comments:
     * ['word', text], ['name', content of a quoted name], ["'", ''] for a
     * literal, [';', ';'], or ['char', c]. Null at the end of the text, and
     * for a literal, quoted name or block comment that does not end.
     * @return array{0: string, 1: string}|null
     */
    private static function sqlToken(string $text, int &$i, int $n): ?array
    {
        while ($i < $n) {
            $ch = $text[$i];
            if (ctype_space($ch)) {
                $i++;
            } elseif ($ch === '-' && ($text[$i + 1] ?? '') === '-') {
                $i = self::lineCommentEnd($text, $i);
            } elseif ($ch === '/' && ($text[$i + 1] ?? '') === '*') {
                $end = self::skipBlockComment($text, $i);
                if ($end === null) {
                    return null;
                }
                $i = $end;
            } else {
                break;
            }
        }
        if ($i >= $n) {
            return null;
        }
        $ch = $text[$i];
        if ($ch === "'" || $ch === '"') {
            $j = $i + 1;
            while (true) {
                $k = strpos($text, $ch, $j);
                if ($k === false) {
                    return null;
                }
                if ($k + 1 < $n && $text[$k + 1] === $ch) {
                    $j = $k + 2;
                    continue;
                }
                break;
            }
            $inner = substr($text, $i + 1, $k - $i - 1);
            $i = $k + 1;
            return $ch === '"' ? ['name', str_replace('""', '"', $inner)] : ["'", ''];
        }
        if (preg_match('/\G[A-Za-z_\x80-\xff][A-Za-z0-9_$\x80-\xff]*/', $text, $m, 0, $i)) {
            $i += strlen($m[0]);
            return ['word', $m[0]];
        }
        $i++;
        return $ch === ';' ? [';', ';'] : ['char', $ch];
    }

    /** (B2) A name without the blanks around it (space, TAB, CR, LF, FF, VT). */
    public static function trimName(string $text): string
    {
        return trim($text, " \t\r\n\f\v");
    }

    /**
     * (names) The section identifier_folds of the document.
     * @return array<string, mixed>
     */
    public function foldSpec(): array
    {
        $spec = $this->doc['identifier_folds'] ?? null;
        if (!is_array($spec) || !is_array($spec['rows'] ?? null) || !is_string($spec['query'] ?? null)) {
            throw new SmartWireException('the catalog file has no identifier_folds section');
        }
        return $spec;
    }

    /**
     * The first active row of identifier_folds.rows in rule_order for the
     * identifier_case of the server. An unknown case is an error, never a
     * guess.
     */
    private function foldRow($case): array
    {
        $rows = [];
        foreach ($this->foldSpec()['rows'] as $r) {
            if (($r['is_active'] ?? false) === true && is_string($case) && ($r['identifier_case'] ?? null) === $case) {
                $rows[] = $r;
            }
        }
        if ($rows === []) {
            throw new SmartWireException(sprintf(
                'no active identifier_folds row for identifier_case %s', var_export($case, true)));
        }
        usort($rows, fn($a, $b) => ($a['rule_order'] ?? 0) <=> ($b['rule_order'] ?? 0));
        $fold = $rows[0]['fold'] ?? null;
        if ($fold !== 'upper' && $fold !== 'lower') {
            throw new SmartWireException(sprintf('identifier_folds row %s has the unknown fold %s',
                var_export($case, true), var_export($fold, true)));
        }
        return $rows[0];
    }

    /**
     * Fold a text one character at a time. NPS folds each character on its
     * own and keeps a character that has no single-character form: it
     * stores icx_straße as ICX_STRAßE, while a fold of the whole text gives
     * ICX_STRASSE (the same holds for the lower case of a dotted capital I).
     * ASCII folds with a fixed table: strtoupper() of PHP 8.0 and 8.1 reads
     * the locale. A name with another character needs ext-mbstring; without
     * it the call throws, because an ASCII-only fold would give a wrong name
     * in silence.
     */
    private static function foldEach(string $text, string $how): string
    {
        $ascii = $how === 'upper'
            ? strtr($text, 'abcdefghijklmnopqrstuvwxyz', 'ABCDEFGHIJKLMNOPQRSTUVWXYZ')
            : strtr($text, 'ABCDEFGHIJKLMNOPQRSTUVWXYZ', 'abcdefghijklmnopqrstuvwxyz');
        if (!preg_match('/[\x80-\xff]/', $text)) {
            return $ascii;
        }
        if (!function_exists('mb_strtoupper')) {
            throw new SmartWireException(
                'a name with a character that is not ASCII needs the PHP extension mbstring to fold its case; '
                . 'install ext-mbstring, or write the name in double quotes');
        }
        $chars = preg_split('//u', $text, -1, PREG_SPLIT_NO_EMPTY);
        if ($chars === false) {
            throw new SmartWireException('the name is not valid UTF-8');
        }
        $out = '';
        foreach ($chars as $c) {
            $f = $how === 'upper' ? mb_strtoupper($c, 'UTF-8') : mb_strtolower($c, 'UTF-8');
            $out .= mb_strlen($f, 'UTF-8') === 1 ? $f : $c;
        }
        return $out;
    }

    /**
     * (names) Read a name the way an SQL statement reads it. A plain name
     * folds the way the server folds an unquoted name ($case is the
     * identifier_case of the server, for example 'UPPERCASE'). A name in
     * double quotes keeps its case: the quotes go away and a doubled quote
     * is one quote; it needs no $case. A name that starts with a double
     * quote must end with one, with every quote inside doubled. An unknown
     * $case is an error.
     * @throws SmartWireException
     */
    public function foldName(?string $case, $text): string
    {
        if (!is_string($text)) {
            throw new SmartWireException('a name must be text, not ' . get_debug_type($text));
        }
        // NAME TRIM (review of jdbc #1117): blanks around a name are not part
        // of it, as in SQL ('id, name' gives NAME). A quoted name keeps the
        // blanks inside its quotes.
        $text = self::trimName($text);
        if ($text !== '' && $text[0] === '"') {
            $body = strlen($text) >= 2 && substr($text, -1) === '"' ? substr($text, 1, -1) : null;
            if ($body === null || strpos(str_replace('""', '', $body), '"') !== false) {
                throw new SmartWireException(sprintf(
                    'the quoted name %s is not complete: a quote inside must be doubled', var_export($text, true)));
            }
            return str_replace('""', '"', $body);
        }
        return self::foldEach($text, $this->foldRow($case)['fold']);
    }

    /**
     * (names) The parameters of a named function with each name and LIKE
     * pattern read by foldName(). A number, an object type, the arguments of
     * a procedure and null stay as they are. $caseOf gives the
     * identifier_case of the server; it runs only when a plain name needs
     * it, so a call with quoted names sends no identifier_case query.
     * @param callable(): string $caseOf
     */
    public function foldParams(array $params, callable $caseOf): array
    {
        $spec = $this->foldSpec();
        $names = array_merge($spec['name_params'] ?? [], $spec['pattern_params'] ?? []);
        $out = $params;
        $case = null;
        foreach ($params as $k => $v) {
            if ($v === null || !in_array($k, $names, true)) {
                continue;
            }
            if ($case === null && !(is_string($v) && strncmp(self::trimName($v), '"', 1) === 0)) {
                $case = $caseOf();
            }
            $out[$k] = $this->foldName($case, $v);
        }
        return $out;
    }

    /**
     * A name as a quoted identifier: "My Table". A double quote in the name
     * is doubled. The name is used as NPS stores it: no case folding.
     * @throws SmartWireException for an empty name or a NUL byte
     */
    public static function quoteIdent(string $name): string
    {
        // An empty name must not mean "the current database" in silence,
        // and a NUL byte would cut the SQL text short in the C library.
        if ($name === '') {
            throw new SmartWireException('an identifier is empty; nothing was sent');
        }
        if (strpos($name, "\0") !== false) {
            throw new SmartWireException('an identifier contains a NUL byte; nothing was sent');
        }
        return '"' . str_replace('"', '""', $name) . '"';
    }

    /**
     * A text as a string literal: 'customer''s name'. A single quote is
     * doubled; NPS gives a backslash no meaning in a literal.
     * @throws SmartWireException for a NUL byte
     */
    public static function quoteLiteral(string $text): string
    {
        if (strpos($text, "\0") !== false) {
            throw new SmartWireException('a text for a literal contains a NUL byte; nothing was sent');
        }
        return "'" . str_replace("'", "''", $text) . "'";
    }

    /**
     * The positions of each :name outside literals, quoted names and ::
     * casts.
     * @return list<array{0:int,1:int,2:string}> [start, end, name]
     */
    private static function namedParams(string $sql): array
    {
        $out = [];
        $n = strlen($sql);
        for ($i = 0; $i < $n;) {
            $ch = $sql[$i];
            if ($ch === "'" || $ch === '"') {
                for ($j = $i + 1; $j < $n; $j++) {
                    if ($sql[$j] === $ch) {
                        if ($j + 1 < $n && $sql[$j + 1] === $ch) {     // '' or "" inside the text
                            $j++;
                            continue;
                        }
                        break;
                    }
                }
                $i = $j + 1;
                continue;
            }
            if ($ch === '-' && ($sql[$i + 1] ?? '') === '-') {         // a comment holds no placeholder
                $i = self::lineCommentEnd($sql, $i);
                continue;
            }
            if ($ch === '/' && ($sql[$i + 1] ?? '') === '*') {         // block comments nest
                $i = self::skipBlockComment($sql, $i) ?? $n;
                continue;
            }
            if ($ch === ':') {
                if ($i + 1 < $n && $sql[$i + 1] === ':') {             // a cast such as '0'::NUMERIC
                    $i += 2;
                    continue;
                }
                if (preg_match('/\G[A-Za-z_][A-Za-z0-9_]*/', $sql, $m, 0, $i + 1)) {
                    $out[] = [$i, $i + 1 + strlen($m[0]), $m[0]];
                    $i += 1 + strlen($m[0]);
                    continue;
                }
            }
            $i++;
        }
        return $out;
    }

    /**
     * Build the SQL text of a query row.
     *
     * {FROM} becomes the view of the row, with "<database>".. before it when
     * the parameter 'database' has a value; {IDENT:x} becomes the quoted
     * identifier x. Each :name of the kind 'value' or 'like' becomes a '?',
     * and its value goes into the returned list, for
     * SmartWire::queryParams(). Each :name of the kind 'int' becomes its
     * digits. A parameter that is absent or null takes its default. A
     * required parameter with no value is an error, never a NULL bind:
     * "schema LIKE NULL" gives no rows, which reads as "no tables".
     *
     * @param array<string, mixed> $row a query row of the document
     * @param array<string, string|int|null> $params parameter name => value
     * @param bool $allDatabases read the _xdb view of the row, which holds
     *        the rows of every database
     * @return array{0:string,1:list<string>} the SQL text and the values of its '?'
     * @throws SmartWireException for an unknown, missing or wrong parameter
     */
    public static function build(array $row, array $params = [], bool $allDatabases = false): array
    {
        $key = (string) ($row['key'] ?? '?');
        $defs = [];
        foreach ($row['params'] ?? [] as $p) {
            $defs[$p['name']] = $p;
        }
        $unknown = array_diff(array_keys($params), array_keys($defs));
        if ($unknown !== []) {
            sort($unknown);
            throw new SmartWireException(
                "the catalog query '$key' has no parameter " . implode(', ', $unknown) . '; nothing was sent');
        }
        $values = [];
        foreach ($defs as $name => $p) {
            $v = $params[$name] ?? $p['default'] ?? null;
            if ($v === null && !empty($p['required'])) {
                throw new SmartWireException("the catalog query '$key' needs the parameter '$name'; nothing was sent");
            }
            if ($v !== null) {
                $kind = $p['kind'] ?? '';
                if ($kind === 'int') {
                    // The digits go into the SQL text as they are, so only
                    // an integer can pass.
                    if (!is_int($v) && !(is_string($v) && preg_match('/^-?\d{1,18}$/', $v))) {
                        throw new SmartWireException(
                            "the catalog query '$key': the parameter '$name' must be an integer; nothing was sent");
                    }
                    $v = (int) $v;
                } elseif (is_string($v) || is_int($v)) {
                    $v = (string) $v;
                    if ($kind === 'identifier') {
                        self::quoteIdent($v);            // refuses '' and NUL now, before any other work
                    } elseif (strpos($v, "\0") !== false) {
                        throw new SmartWireException(
                            "the catalog query '$key': the parameter '$name' contains a NUL byte; nothing was sent");
                    }
                } else {
                    throw new SmartWireException(sprintf(
                        "the catalog query '%s': the parameter '%s' is %s; it must be a string or an integer; nothing was sent",
                        $key, $name, get_debug_type($v)));
                }
            }
            $values[$name] = $v;
        }
        $database = $values['database'] ?? null;
        if ($allDatabases) {
            if (($row['xdb_view'] ?? null) === null) {
                throw new SmartWireException(
                    "the catalog query '$key' has no view of every database; nothing was sent");
            }
            if ($database !== null) {
                throw new SmartWireException(
                    "the catalog query '$key': give a database or ask for every database, not both; nothing was sent");
            }
        }
        // {FROM}, {FROM:_v_view} and {IDENT:name} are filled in ONE pass: a
        // value put in by one placeholder is never scanned again, so a
        // database named "{IDENT:schema}" stays inside its quotes.
        $sql = preg_replace_callback('/\{FROM(?::(_v_[a-z0-9_]+))?\}|\{IDENT:([a-z_][a-z0-9_]*)\}/',
            function (array $m) use ($row, $values, $database, $allDatabases, $key) {
                if (($m[2] ?? '') === '') {
                    $other = $m[1] ?? '';
                    if ($allDatabases) {
                        if ($other !== '') {
                            throw new SmartWireException(
                                "the catalog query '$key' joins a second view, which has no form for every database; nothing was sent");
                        }
                        return $row['xdb_view'];
                    }
                    return ($database !== null ? self::quoteIdent($database) . '..' : '')
                        . ($other !== '' ? $other : $row['view']);
                }
                $v = $values[$m[2]] ?? null;
                if ($v === null) {
                    throw new SmartWireException(
                        "the catalog query '$key' needs the identifier '{$m[2]}'; nothing was sent");
                }
                return self::quoteIdent((string) $v);
            }, (string) $row['sql']);
        $out = '';
        $ordered = [];
        $last = 0;
        foreach (self::namedParams($sql) as [$start, $end, $name]) {
            if (!isset($defs[$name])) {
                throw new SmartWireException(
                    "the catalog query '$key' uses :$name, which is not in its params; nothing was sent");
            }
            $out .= substr($sql, $last, $start - $last);
            if (($defs[$name]['kind'] ?? '') === 'int') {
                $out .= (string) $values[$name];
            } else {
                $out .= '?';
                $ordered[] = $values[$name];
            }
            $last = $end;
        }
        return [$out . substr($sql, $last), $ordered];
    }

    /**
     * True for boolean true, a number other than 0, and a text other than
     * '', 'f', 'false', '0' and 'no' (any case). null is false.
     */
    public static function isTrue($v): bool
    {
        if ($v === null) {
            return false;
        }
        if (is_bool($v)) {
            return $v;
        }
        if (is_int($v) || is_float($v)) {
            return $v != 0;
        }
        return !in_array(strtolower(trim((string) $v)), ['', 'f', 'false', '0', 'no'], true);
    }

    /** True when a value is there: DEFAULT 0 is set, although '0' is not true. */
    public static function isSet($v): bool
    {
        return $v !== null && $v !== '';
    }

    /** The test of a clause or of a part: 'if' is a BOOLEAN test, 'if_set' a presence test. */
    private static function passes(array $spec, callable $get): bool
    {
        if (!empty($spec['if']) && !self::isTrue($get($spec['if']))) {
            return false;
        }
        if (!empty($spec['if_set']) && !self::isSet($get($spec['if_set']))) {
            return false;
        }
        return true;
    }

    /** The text of a value in a template: null is '', a boolean is true or false. */
    private static function text($v): string
    {
        return $v === null ? '' : (is_bool($v) ? ($v ? 'true' : 'false') : (string) $v);
    }

    /** The words that open and close a procedure body in NPS DDL; the server reads the body as raw text up to the closing word. */
    private const BODY_OPEN = 'BEGIN_PROC';
    private const BODY_CLOSE = 'END_PROC';

    /**
     * (#944) A procedure body ({field} right after BEGIN_PROC in a template).
     * The body is raw catalog text that the owner of the procedure wrote.
     * The closing word inside it would end the body early, and the rest
     * would run as SQL of the person who runs the DDL. So the word is
     * refused in any letter case and any place, also inside a literal or a
     * comment: the server does not lex the body.
     */
    private static function checkBody(string $name, string $text): string
    {
        if (strpos($text, "\0") !== false) {
            throw new SmartWireException("the DDL field '$name' holds a NUL character");
        }
        if (stripos($text, self::BODY_CLOSE) !== false) {
            throw new SmartWireException(sprintf(
                "the DDL field '%s' holds the word %s, which would close the procedure body early: "
                . 'the driver does not render this DDL', $name, self::BODY_CLOSE));
        }
        return $text;
    }

    /**
     * (#944) A raw SQL fragment of the catalog ({field} with no ':ident'
     * and no ':literal'): a column default, a view definition, a type text.
     * Another user can own the object, so the text is not trusted. It must
     * stay ONE piece of ONE statement: the lexer must find no ';' outside a
     * literal, a quoted name or a comment, no literal, name or block
     * comment that does not end, and no '--' comment that runs to the end
     * of the text (it would take the rest of the DDL line with it).
     * $final is true for a fragment that ends its statement (a view
     * definition): the catalog text may end with one ';'.
     */
    private static function checkFragment(string $name, string $text, bool $final): string
    {
        if (strpos($text, "\0") !== false) {
            throw new SmartWireException("the DDL field '$name' holds a NUL character");
        }
        // The mark is a code character after the text. When it is not the
        // last code position, a comment or a literal swallowed it.
        $probe = $text . " \x01";
        try {
            $code = self::codePositions($probe);
        } catch (SmartWireException $e) {
            throw new SmartWireException(sprintf(
                "the DDL field '%s' is not complete SQL text (%s): the driver does not render this DDL",
                $name, $e->getMessage()));
        }
        if ($code === [] || end($code) !== strlen($probe) - 1) {
            throw new SmartWireException(
                "the DDL field '$name' ends inside a '--' comment: the driver does not render this DDL");
        }
        array_pop($code);
        if ($final && $code !== [] && $probe[end($code)] === ';') {
            array_pop($code);
        }
        foreach ($code as $i) {
            if ($probe[$i] === ';') {
                throw new SmartWireException(
                    "the DDL field '$name' holds a ';' outside a literal: it would start a second "
                    . 'statement, so the driver does not render this DDL');
            }
        }
        return $text;
    }

    /**
     * Fill the placeholders of a DDL template. A name in $composed is text
     * that this class built from checked pieces (a part, a list). $ends is
     * true only for the template of a clause whose text is the end of its
     * statement: a raw fragment at the end of such a template may end with
     * one ';' (a view definition does).
     */
    private static function fmt(string $template, callable $get, array $composed = [], bool $ends = false): string
    {
        return preg_replace_callback('/\{([a-z_][a-z0-9_]*)(?::(ident|literal))?\}/',
            function (array $m) use ($get, $composed, $ends, $template) {
                $name = $m[1][0];
                $how = $m[2][0] ?? '';
                $v = $get($name);
                if ($v === null && $how !== '') {
                    // A NULL must never become a quoted name or an empty
                    // literal in DDL. A rule that can meet a NULL uses
                    // if_set and leaves the clause out.
                    throw new SmartWireException(sprintf("DDL field '%s' is NULL and cannot be %s", $name,
                        $how === 'ident' ? 'an identifier' : 'a literal'));
                }
                if ($how === 'ident') {
                    return self::quoteIdent(self::text($v));
                }
                if ($how === 'literal') {
                    return self::quoteLiteral(self::text($v));
                }
                $text = self::text($v);
                if (in_array($name, $composed, true)) {
                    return $text;
                }
                $before = substr($template, 0, $m[0][1]);
                if (str_ends_with(strtoupper(rtrim($before)), self::BODY_OPEN)) {
                    return self::checkBody($name, $text);
                }
                $after = substr($template, $m[0][1] + strlen($m[0][0]));
                return self::checkFragment($name, $text, $ends && trim($after) === '');
            }, $template, -1, $count, PREG_OFFSET_CAPTURE | PREG_UNMATCHED_AS_NULL);
    }

    /** (#944) The names of text that this class built from checked pieces: the lists of a group and the parts of a clause. */
    private static function composedNames(array $clause, array $extra): array
    {
        return array_merge(array_keys($extra), array_keys($clause['parts'] ?? []));
    }

    /** A field comes from the lists of the group, the parts, the row, the object row, then the parameters. */
    private static function lookup(array $clause, ?array $row, array $objRow, array $params, array $extra): callable
    {
        $parts = $clause['parts'] ?? [];
        $composed = self::composedNames($clause, $extra);
        $get = function (string $name) use (&$get, $parts, $row, $objRow, $params, $extra, $composed) {
            if (array_key_exists($name, $extra)) {
                return $extra[$name];
            }
            if (isset($parts[$name])) {
                $p = $parts[$name];
                return self::fmt(self::passes($p, $get) ? $p['then'] : ($p['else'] ?? ''), $get, $composed);
            }
            foreach ([$row, $objRow, $params] as $src) {
                if ($src !== null && array_key_exists($name, $src)) {
                    return $src[$name];
                }
            }
            throw new SmartWireException(
                "the DDL field '$name' is not in the row, the object row or the parameters");
        };
        return $get;
    }

    /**
     * Apply the empty_means of a query row: no row where it is 'not_found'
     * is an error (no such object), never an empty answer.
     */
    public static function checkRows(array $row, array $rows): array
    {
        if ($rows === [] && ($row['empty_means'] ?? null) === 'not_found') {
            throw new SmartWireException(
                "the catalog query '" . ($row['key'] ?? '?') . "' found no row: no such object", '42704');
        }
        return $rows;
    }

    /**
     * Render the DDL statements of one object.
     *
     * @param string $name the object kind: 'table', 'view', 'procedure', 'synonym', 'sequence'
     * @param list<int> $version the server version, as parseVersion() gives it
     * @param array<string, string|int|null> $params the parameters of the DDL rule
     * @param callable(string, array): list<array<string, mixed>> $fetch runs
     *        the query of a key with its parameters and gives the rows,
     *        keyed by the lower-case column names of the file
     * @return list<string> the statements in order, each with its terminator
     * @throws SmartWireException when the object does not exist, a guard
     *         refuses it, or a read fails. It never gives empty DDL.
     */
    public function renderDdl(string $name, array $version, array $params, callable $fetch): array
    {
        $obj = $this->ddlObject($name, $version);
        $term = $this->doc['ddl']['statement_terminator'];
        $shown = json_encode($params, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES);
        $known = array_column($obj['params'] ?? [], 'name');
        $unknown = array_diff(array_keys($params), $known);
        if ($unknown !== []) {
            throw new SmartWireException(
                "the DDL of a $name has no parameter " . implode(', ', $unknown) . '; nothing was sent');
        }
        $rows = [];
        foreach ($obj['sources'] as $src => $key) {
            $qrow = $this->query($key, $version);
            $names = array_column($qrow['params'] ?? [], 'name');
            $rows[$src] = self::checkRows($qrow, $fetch($key, array_intersect_key($params, array_flip($names))));
        }
        $found = $rows[$obj['object_source']];
        if (count($found) !== 1) {
            // Two object rows must not give the DDL of one of them.
            throw new SmartWireException(sprintf('%s %s: %d object rows, not 1', $name, $shown, count($found)));
        }
        $objRow = $found[0];
        foreach ($obj['guards'] ?? [] as $g) {
            $v = $objRow[$g['field']] ?? null;
            if ((array_key_exists('in', $g) && !in_array($v, $g['in'], true))
                || (!empty($g['set']) && !self::isSet($v))) {
                throw new SmartWireException(sprintf('%s %s: %s is %s: %s', $name, $shown, $g['field'],
                    var_export($v, true), $g['reason'] ?? 'refused'), '0A000');
            }
        }
        $statements = [];
        $current = null;
        foreach ($obj['clause_order'] as $cname) {
            $clause = $obj['clauses'][$cname];
            $hasSource = !empty($clause['source']);
            $srcRows = array_values(array_filter($hasSource ? $rows[$clause['source']] : [$objRow],
                fn($r) => self::passes($clause, fn($f) => $r[$f] ?? null)));
            $items = [];
            // Only the text of a clause that starts a statement, with nothing
            // put after it, can be the end of that statement (#944).
            $ends = !empty($clause['new_statement']) && empty($clause['suffix']) && empty($clause['separator']);
            $groupBy = $clause['group_by'] ?? null;
            if ($groupBy !== null && $groupBy !== '') {
                $groups = [];
                foreach ($srcRows as $r) {
                    $v = $groupBy === '*' ? '*' : ($r[$groupBy] ?? null);
                    $groups[$v === null ? "\0null" : 'v' . self::text($v)][] = $r;
                }
                foreach ($groups as $grp) {
                    $extra = [];
                    foreach ($clause['lists'] ?? [] as $listName => $field) {
                        // A name that is missing or NULL is '' here, and
                        // quoteIdent() refuses it.
                        $extra[$listName] = implode(', ', array_map(
                            fn($r) => self::quoteIdent(self::text($r[$field] ?? null)), $grp));
                    }
                    $items[] = self::fmt($clause['template'], self::lookup($clause, $grp[0], $objRow, $params, $extra),
                                         self::composedNames($clause, $extra), $ends);
                }
            } else {
                foreach ($srcRows as $r) {
                    $items[] = self::fmt($clause['template'], self::lookup($clause, $r, $objRow, $params, []),
                                         self::composedNames($clause, []), $ends);
                }
            }
            if ($items !== []) {
                if ($hasSource && !empty($clause['new_statement'])) {
                    foreach ($items as $t) {
                        $statements[] = ($clause['prefix'] ?? '') . $t . ($clause['suffix'] ?? '');
                    }
                    $current = null;
                    continue;
                }
                $text = ($clause['prefix'] ?? '') . implode($clause['separator'] ?? '', $items) . ($clause['suffix'] ?? '');
            } elseif ($hasSource && array_key_exists('if_empty', $clause)) {
                $text = $clause['if_empty'];
            } else {
                continue;
            }
            if (!empty($clause['new_statement']) || $current === null) {
                $statements[] = $text;
                $current = count($statements) - 1;
            } else {
                if (str_ends_with(rtrim($statements[$current]), $term)) {
                    // A fragment with a final ';' ended the statement (a view
                    // definition). Text after it would be a second statement.
                    throw new SmartWireException(sprintf(
                        '%s %s: the clause %s adds text after the end of a statement', $name, $shown,
                        var_export($cname, true)));
                }
                $statements[$current] .= $text;
            }
        }
        if ($statements === []) {
            throw new SmartWireException("$name $shown: the DDL rule gave no statement");
        }
        return array_map(fn($s) => str_ends_with(rtrim($s), $term) ? $s : rtrim($s, "\n") . $term, $statements);
    }

    /**
     * A LIKE pattern that matches $name and nothing else: the escape
     * character of the file before each '_', '%' and escape character.
     */
    public function escapeLike(string $name): string
    {
        $esc = $this->doc['parameter_contract']['like_escape'] ?? null;
        if (!is_string($esc) || $esc === '') {
            throw new SmartWireException('the catalog file has no parameter_contract.like_escape');
        }
        return preg_replace_callback('/[_%' . preg_quote($esc, '/') . ']/', fn($m) => $esc . $m[0], $name);
    }

    /**
     * The rows of ddl.export.order that hold for $version, in rule_order.
     * A kind of $kinds with no row is an error: the export must not leave
     * a kind out in silence. The kinds fold to lower case. A filter that is
     * not a list of text, or is empty, is an error (a caller error, not an
     * empty schema).
     * @param list<string>|null $kinds
     */
    private function exportRows(array $version, ?array $kinds): array
    {
        $export = $this->doc['ddl']['export'] ?? null;
        if (!is_array($export) || !is_array($export['order'] ?? null)) {
            throw new SmartWireException('the catalog file has no ddl.export order');
        }
        $rows = $export['order'];
        usort($rows, fn($a, $b) => ($a['rule_order'] ?? 0) <=> ($b['rule_order'] ?? 0));
        $rows = array_values(array_filter($rows,
            fn($r) => ($r['is_active'] ?? false) === true && self::inRange($r, $version)));
        if ($kinds === null) {
            return $rows;
        }
        if ($kinds !== array_values($kinds)) {
            throw new SmartWireException("objects must be a list of DDL kinds, for example ['table', 'view']");
        }
        foreach ($kinds as $k) {
            if (!is_string($k)) {
                throw new SmartWireException("objects must be a list of DDL kinds, for example ['table', 'view']");
            }
        }
        if ($kinds === []) {
            // An empty filter exports nothing: that is a caller error, not an empty schema.
            throw new SmartWireException('objects is empty: give at least one DDL kind, or null for every kind');
        }
        $kinds = array_map('strtolower', $kinds);
        $missing = array_diff($kinds, array_column($rows, 'object'));
        if ($missing !== []) {
            sort($missing);
            throw new SmartWireException(sprintf('the DDL export has no active row for %s on NPS %s',
                implode(', ', $missing), implode('.', $version)));
        }
        return array_values(array_filter($rows, fn($r) => in_array($r['object'], $kinds, true)));
    }

    /** The parameters of the list query of an export row or of the schema_check. */
    private function exportListParams(array $version, array $row, array $args): array
    {
        $kinds = [];
        foreach ($this->query($row['list_query'], $version)['params'] ?? [] as $p) {
            $kinds[$p['name']] = $p['kind'] ?? '';
        }
        $params = $row['list_values'] ?? [];
        foreach ($row['list_args'] ?? [] as $pname => $arg) {
            $value = $args[$arg] ?? null;
            if ($value === null) {
                continue;
            }
            // The schema goes to a LIKE parameter: escape it, so that the
            // schema MY_S does not also list the objects of MYXS.
            $params[$pname] = ($kinds[$pname] ?? '') === 'like' ? $this->escapeLike($value) : $value;
        }
        return $params;
    }

    /**
     * The DDL export of one schema: the algorithm of ddl.export of the file
     * (CATALOG-AND-LOAD.md section 5), on the rows that $fetch gives.
     *
     * @param callable(string, array): list<array<string, mixed>> $fetch as for renderDdl()
     * @param list<string>|null $kinds
     * @return list<string> the statements, in the order of the file
     * @throws SmartWireException (SQLSTATE 42704 for a schema that is not there)
     */
    public function exportDdl(array $version, string $schema, ?string $database, ?array $kinds, callable $fetch): array
    {
        if ($schema === '') {
            throw new SmartWireException('the DDL export needs a schema name');
        }
        $args = ['schema' => $schema, 'database' => $database];
        $rows = $this->exportRows($version, $kinds);
        $check = $this->doc['ddl']['export']['schema_check'] ?? null;
        if (!is_array($check)) {
            throw new SmartWireException('the catalog file has no ddl.export schema_check');
        }
        $found = $fetch($check['list_query'], $this->exportListParams($version, $check, $args));
        // The list query matches with LIKE; the check needs the exact name,
        // so an empty export never stands for a schema that is not there.
        $has = false;
        foreach ($found as $r) {
            if (($r[$check['match_field']] ?? null) === $schema) {
                $has = true;
            }
        }
        if (!$has) {
            throw new SmartWireException(sprintf(
                'the DDL export found no schema %s%s: no such schema (NPS keeps names in upper case unless they were quoted)',
                var_export($schema, true), $database === null ? '' : ' in database ' . var_export($database, true)),
                '42704');
        }
        $statements = [];
        foreach ($rows as $row) {
            $listed = $fetch($row['list_query'], $this->exportListParams($version, $row, $args));
            if (!empty($row['sort_field'])) {
                // usort is stable since PHP 8.0: equal values keep the list order.
                $f = $row['sort_field'];
                usort($listed, fn($a, $b) => ($a[$f] ?? null) <=> ($b[$f] ?? null));
            }
            foreach ($listed as $item) {
                $ddlParams = [];
                foreach ($row['ddl_params'] as $p => $col) {
                    $ddlParams[$p] = $item[$col] ?? null;
                }
                try {
                    array_push($statements, ...$this->renderDdl($row['object'], $version, $ddlParams, $fetch));
                } catch (SmartWireException $e) {
                    // A refused or vanished object stops the export and names
                    // the object: a skip would give a schema with a hole.
                    throw new SmartWireException(sprintf('DDL export of %s %s: %s', $row['object'],
                        json_encode($ddlParams, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES), $e->getMessage()),
                        $e->getSqlState(), [], $e);
                }
            }
        }
        return $statements;
    }

    /**
     * The name of the parameter that holds the object name of a DDL rule:
     * the one parameter that is not 'database', 'schema' or 'arguments'.
     */
    public function ddlNameParam(string $name, array $version): string
    {
        $obj = $this->ddlObject($name, $version);
        $own = array_values(array_diff(array_column($obj['params'] ?? [], 'name'),
                                       ['database', 'schema', 'arguments']));
        if (count($own) !== 1) {
            throw new SmartWireException(
                "the DDL rule of a $name has no single name parameter; use ddlStatements() with named parameters");
        }
        return $own[0];
    }

    /** The parameter names of the DDL rule of an object kind. @return list<string> */
    public function ddlParamNames(string $name, array $version): array
    {
        return array_column($this->ddlObject($name, $version)['params'] ?? [], 'name');
    }

    /**
     * The shipped copy of smartwire-drivers/catalog-queries.json, byte for
     * byte (without the last newline). Do not edit it here: change the
     * master file and run `php test/catalog_952_test.php --update`.
     */
    public const SHIPPED_JSON = <<<'SMARTWIRE_CATALOG_JSON'
{
  "_about": "Catalog queries and DDL rules that the SmartWire drivers share (#943). Rows are data: add or change a row, not code. A reader picks, for a key, the first row in rule_order with is_active=true whose version range holds the server version; min_nps and max_nps compare on as many numbers as they have, so max_nps '7.2' holds 7.2.1.11 and null means no limit. SQL placeholders: :name is a bound value of the 'params' list (a driver binds it in its own style); {FROM} is the 'view' of the row and {FROM:_v_x} names another view, each as \"<database>\"..view when the database parameter is set; {IDENT:name} is the parameter as a quoted identifier. Param kinds: 'value' (exact, as NPS stores the name: unquoted names are upper case), 'like' (a LIKE pattern, default '%'), 'int', 'identifier'. 'columns' lists the result columns in order. 'xdb_view' is the cross-database form of 'view' (one query for all databases) when it exists; NPS refuses it to a user without the right ('Permission denied'), so a reader falls back to the view of each database. Each driver ships a byte-equal copy of this file; the gate packaging/tests/test_catalog_queries_943.py fails when a copy differs. packaging/catalog_queries.py is the reference reader and validator.",
  "version": 1,
  "parameter_contract": {
    "_about": "How a driver passes parameters. Read it as data; a driver must not guess.",
    "identifier_case": "stored",
    "identifier_case_about": "This is the rule of a query row (a generic query call): a 'value' or 'identifier' parameter is the name exactly as NPS stores it. The named functions of a driver (a list, columns, keys, ddl, export_ddl) fold a plain name first: see identifier_folds. An unquoted name is stored in upper case on an UPPERCASE system, a quoted name keeps its case, spaces and hyphens. A generic query call must not fold the case and must not add quotes: the reader quotes an 'identifier' itself and binds a 'value' as text. An empty identifier is an error. NPS refuses a double quote inside a name (\"invalid character\", live 7.2 and 11.2); the reader still doubles one.",
    "null_means_default": true,
    "null_means_default_about": "A parameter that is absent or NULL takes its 'default' (for a 'like' pattern '%', which matches every name). A required parameter with no value is an error, never a NULL bind.",
    "like_escape": "\\",
    "like_escape_about": "NPS LIKE takes backslash as the escape character with no ESCAPE clause (live 7.2 and 11.2). To match a name that holds '_' or '%' as such, put a backslash before each '_', '%' and backslash: I943\\_T matches I943_T and not I943XT.",
    "empty_means": [
      "not_found",
      "empty"
    ],
    "empty_means_about": "Per query: 'not_found' means no row is an error (no such object); 'empty' means no row is a valid answer (no keys, RANDOM distribution).",
    "xdb_view_about": "Only a query with no 'value' parameter may have an xdb_view. An exact lookup reads the view of one database: the _xdb view would give the rows of every database with the same schema and name."
  },
  "identifier_folds": {
    "_about": "How a driver reads a name that its caller gives to a named catalog function (a list function, columns, keys, external_table, ddl, ddl_statements and export_ddl). Run the query 'query' once for each connection and read its column 'identifier_case'. Take the first active row of 'rows' in rule_order with that identifier_case; none is an error, never a guess. A plain name folds with the 'fold' of the row: 'upper' on an UPPERCASE system, 'lower' on a LOWERCASE system. The fold works on each character on its own and keeps a character that has no single-character form (NPS stores icx_straße as ICX_STRAßE, and a language fold of the whole text would give ICX_STRASSE). A name in double quotes keeps its exact case: the quotes go away and a doubled quote inside is one quote. A name that starts with a double quote must end with one and hold no lone double quote inside (a doubled quote is one quote, and a single quote is a normal character); else it is an error. This holds for each parameter in 'name_params' and, for a LIKE pattern, in 'pattern_params'; a plain pattern folds and a quoted pattern keeps its case. Any other parameter (a number, an object type, the arguments of a procedure) is not changed. A generic query call (query) does not fold: it takes the name as NPS stores it. The bulk load uses this section too.",
    "query": "identifier_case",
    "name_params": [
      "database",
      "schema",
      "relation",
      "view",
      "procedure",
      "synonym",
      "sequence"
    ],
    "pattern_params": [
      "aggregate_pattern",
      "database_pattern",
      "function_pattern",
      "group_pattern",
      "object_pattern",
      "procedure_pattern",
      "schema_pattern",
      "sequence_pattern",
      "synonym_pattern",
      "table_pattern",
      "user_pattern",
      "view_pattern"
    ],
    "rows": [
      {
        "rule_order": 10,
        "is_active": true,
        "status": "enabled",
        "identifier_case": "UPPERCASE",
        "fold": "upper",
        "source": "live run 2026-12-13 on NPS 7.2.1.11-P2 and 11.2.1.10: identifier_case is UPPERCASE",
        "first_seen": "2026-12-13",
        "last_confirmed": "2026-12-13",
        "reason_excluded": null,
        "notes": "An unquoted name is stored in upper case."
      },
      {
        "rule_order": 20,
        "is_active": true,
        "status": "enabled",
        "identifier_case": "LOWERCASE",
        "fold": "lower",
        "source": "the SQL rule for a system with lower case identifiers; no lab appliance has it",
        "first_seen": "2026-12-13",
        "last_confirmed": null,
        "reason_excluded": null,
        "notes": "Not seen live: only a scripted server tests this row."
      }
    ]
  },
  "queries": [
    {
      "key": "nps_version",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": null,
      "xdb_view": null,
      "empty_means": "not_found",
      "sql": "SELECT version() AS version",
      "params": [],
      "columns": [
        "version"
      ],
      "used_by": [
        "sqlalchemy _get_server_version_info"
      ],
      "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
      "first_seen": "2026-12-11",
      "last_confirmed": "2026-12-11",
      "reason_excluded": null,
      "notes": "Gives 'Release 7.2.1.11-P2 [Build 7]' or 'Release 11.2.1.10 [Build 300]'. A reader takes the numbers after 'Release' and compares them with min_nps and max_nps."
    },
    {
      "key": "databases",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": null,
      "xdb_view": null,
      "empty_means": "empty",
      "sql": "SELECT database, owner, objid, defschema, encoding FROM _v_database WHERE database LIKE :database_pattern ORDER BY database",
      "params": [
        {
          "name": "database_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        }
      ],
      "columns": [
        "database",
        "owner",
        "objid",
        "defschema",
        "encoding"
      ],
      "used_by": [
        "jdbc getCatalogs"
      ],
      "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
      "first_seen": "2026-12-11",
      "last_confirmed": "2026-12-11",
      "reason_excluded": null,
      "notes": "_v_database is global: it has no per-database or _xdb form."
    },
    {
      "key": "schemas",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_schema",
      "xdb_view": "_v_schema_xdb",
      "empty_means": "empty",
      "sql": "SELECT database, schema, owner, schemaid FROM {FROM} WHERE schema LIKE :schema_pattern AND schemaid > :min_schemaid ORDER BY database, schema",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "min_schemaid",
          "kind": "int",
          "required": false,
          "default": 200000
        }
      ],
      "columns": [
        "database",
        "schema",
        "owner",
        "schemaid"
      ],
      "used_by": [
        "jdbc getSchemas",
        "sqlalchemy get_schema_names"
      ],
      "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
      "first_seen": "2026-12-11",
      "last_confirmed": "2026-12-11",
      "reason_excluded": null,
      "notes": "min_schemaid (default 200000, as SQLAlchemy uses) hides the system schemas such as DEFINITION_SCHEMA and INFORMATION_SCHEMA; min_schemaid=0 lists them. The lab test database had no schema below 200000. The lab users get 'Permission denied' on the _xdb view."
    },
    {
      "key": "tables",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_table",
      "xdb_view": "_v_table_xdb",
      "empty_means": "empty",
      "sql": "SELECT database, schema, tablename, objtype, owner, description, objid FROM {FROM} WHERE schema LIKE :schema_pattern AND tablename LIKE :table_pattern AND objtype LIKE :objtype_pattern AND objid > :min_objid ORDER BY database, schema, tablename",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "table_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "objtype_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "min_objid",
          "kind": "int",
          "required": false,
          "default": 200000
        }
      ],
      "columns": [
        "database",
        "schema",
        "tablename",
        "objtype",
        "owner",
        "description",
        "objid"
      ],
      "used_by": [
        "jdbc getTables",
        "sqlalchemy get_table_names",
        "pyida ida_tables (reads _v_objects)"
      ],
      "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
      "first_seen": "2026-12-11",
      "last_confirmed": "2026-12-11",
      "reason_excluded": null,
      "notes": "OBJTYPE is 'TABLE', 'EXTERNAL TABLE' or 'TEMP TABLE'. In a LIKE pattern '_' matches any one character: use the exact key 'table' for one table."
    },
    {
      "key": "table",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_table",
      "xdb_view": null,
      "empty_means": "not_found",
      "sql": "SELECT database, schema, tablename, objtype, owner, description, objid FROM {FROM} WHERE schema = :schema AND tablename = :relation AND objid > :min_objid",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema",
          "kind": "value",
          "required": true,
          "default": null
        },
        {
          "name": "relation",
          "kind": "value",
          "required": true,
          "default": null
        },
        {
          "name": "min_objid",
          "kind": "int",
          "required": false,
          "default": 200000
        }
      ],
      "columns": [
        "database",
        "schema",
        "tablename",
        "objtype",
        "owner",
        "description",
        "objid"
      ],
      "used_by": [
        "sqlalchemy get_table_oid",
        "sqlalchemy has_table"
      ],
      "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
      "first_seen": "2026-12-11",
      "last_confirmed": "2026-12-11",
      "reason_excluded": null,
      "notes": "One table, by the names as NPS stores them (unquoted names are upper case). No row means no such table. OBJTYPE can be 'EXTERNAL TABLE' or 'TEMP TABLE': the table DDL rule refuses both."
    },
    {
      "key": "views",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_view",
      "xdb_view": "_v_view_xdb",
      "empty_means": "empty",
      "sql": "SELECT database, schema, viewname, owner, description, objid FROM {FROM} WHERE schema LIKE :schema_pattern AND viewname LIKE :view_pattern AND objid > :min_objid ORDER BY database, schema, viewname",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "view_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "min_objid",
          "kind": "int",
          "required": false,
          "default": 200000
        }
      ],
      "columns": [
        "database",
        "schema",
        "viewname",
        "owner",
        "description",
        "objid"
      ],
      "used_by": [
        "jdbc getTables",
        "sqlalchemy get_view_names"
      ],
      "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
      "first_seen": "2026-12-11",
      "last_confirmed": "2026-12-11",
      "reason_excluded": null,
      "notes": "Every database also shows about 310 built-in system views (objid < 200000; 309 on 7.2, 311 on 11.2). min_objid=0 lists them too."
    },
    {
      "key": "view",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_view",
      "xdb_view": null,
      "empty_means": "not_found",
      "sql": "SELECT database, schema, viewname, owner, description, definition, objtype FROM {FROM} WHERE schema = :schema AND viewname = :view",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema",
          "kind": "value",
          "required": true,
          "default": null
        },
        {
          "name": "view",
          "kind": "value",
          "required": true,
          "default": null
        }
      ],
      "columns": [
        "database",
        "schema",
        "viewname",
        "owner",
        "description",
        "definition",
        "objtype"
      ],
      "used_by": [
        "sqlalchemy get_view_definition"
      ],
      "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
      "first_seen": "2026-12-11",
      "last_confirmed": "2026-12-13",
      "reason_excluded": null,
      "notes": "DEFINITION is the text that NPS keeps after it rewrites the view, with a ';' at the end, for example: SELECT T.\"ID\", T.CUST FROM ADMIN.T WHERE (T.AMT > '0'::NUMERIC); The same on 7.2 and 11.2. OBJTYPE is VIEW for a plain view; _v_view also lists MATERIALIZED VIEW, SYSTEM VIEW and MANAGEMENT VIEW rows for an ADMIN user (live 2026-12-13, NPS 11), so the DDL rule guards on it."
    },
    {
      "key": "columns",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_relation_column",
      "xdb_view": null,
      "empty_means": "not_found",
      "sql": "SELECT database, schema, name AS relation, type AS relation_type, attnum, attname, format_type, attnotnull, coldefault, description, atttypid, attcolleng FROM {FROM} WHERE schema = :schema AND name = :relation ORDER BY attnum",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema",
          "kind": "value",
          "required": true,
          "default": null
        },
        {
          "name": "relation",
          "kind": "value",
          "required": true,
          "default": null
        }
      ],
      "columns": [
        "database",
        "schema",
        "relation",
        "relation_type",
        "attnum",
        "attname",
        "format_type",
        "attnotnull",
        "coldefault",
        "description",
        "atttypid",
        "attcolleng"
      ],
      "used_by": [
        "jdbc getColumns",
        "sqlalchemy get_columns"
      ],
      "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
      "first_seen": "2026-12-11",
      "last_confirmed": "2026-12-11",
      "reason_excluded": null,
      "notes": "Works for a table, a view and a sequence (RELATION_TYPE TABLE, VIEW, SEQUENCE). FORMAT_TYPE carries the size: CHARACTER VARYING(20), NUMERIC(12,3), NATIONAL CHARACTER VARYING(30). COLDEFAULT is the catalog text: 'x'::\"NVARCHAR\" for a VARCHAR column with DEFAULT 'x', 0, NOW(). ATTNOTNULL is BOOLEAN."
    },
    {
      "key": "distribution_columns",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_table_dist_map",
      "xdb_view": null,
      "empty_means": "empty",
      "sql": "SELECT database, schema, tablename, distseqno, attname FROM {FROM} WHERE schema = :schema AND tablename = :relation ORDER BY distseqno",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema",
          "kind": "value",
          "required": true,
          "default": null
        },
        {
          "name": "relation",
          "kind": "value",
          "required": true,
          "default": null
        }
      ],
      "columns": [
        "database",
        "schema",
        "tablename",
        "distseqno",
        "attname"
      ],
      "used_by": [
        "sqlalchemy get_table_options"
      ],
      "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
      "first_seen": "2026-12-11",
      "last_confirmed": "2026-12-11",
      "reason_excluded": null,
      "notes": "No row means DISTRIBUTE ON RANDOM. DISTSEQNO keeps the order of DISTRIBUTE ON (CUST, ID)."
    },
    {
      "key": "organize_columns",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_table_organize_column",
      "xdb_view": null,
      "empty_means": "empty",
      "sql": "SELECT t.database, o.schema, o.tablename, o.orgseqno, o.attname FROM {FROM} o JOIN {FROM:_v_table} t ON t.objid = o.objid WHERE o.schema = :schema AND o.tablename = :relation ORDER BY o.orgseqno",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema",
          "kind": "value",
          "required": true,
          "default": null
        },
        {
          "name": "relation",
          "kind": "value",
          "required": true,
          "default": null
        }
      ],
      "columns": [
        "database",
        "schema",
        "tablename",
        "orgseqno",
        "attname"
      ],
      "used_by": [
        "sqlalchemy get_table_options"
      ],
      "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
      "first_seen": "2026-12-11",
      "last_confirmed": "2026-12-11",
      "reason_excluded": null,
      "notes": "This view has no DATABASE and no OWNER column (7.2 and 11.2), so the query takes DATABASE from _v_table of the same database. No row means no ORGANIZE ON."
    },
    {
      "key": "primary_key",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_relation_keydata",
      "xdb_view": null,
      "empty_means": "empty",
      "sql": "SELECT database, schema, relation, constraintname, conseq, attname, deferrable, deferred FROM {FROM} WHERE contype = 'p' AND schema = :schema AND relation = :relation ORDER BY conseq",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema",
          "kind": "value",
          "required": true,
          "default": null
        },
        {
          "name": "relation",
          "kind": "value",
          "required": true,
          "default": null
        }
      ],
      "columns": [
        "database",
        "schema",
        "relation",
        "constraintname",
        "conseq",
        "attname",
        "deferrable",
        "deferred"
      ],
      "used_by": [
        "jdbc getPrimaryKeys",
        "sqlalchemy get_pk_constraint"
      ],
      "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
      "first_seen": "2026-12-11",
      "last_confirmed": "2026-12-11",
      "reason_excluded": null,
      "notes": "One row per key column. NPS records the key but does not enforce it. DEFERRABLE is 'NOT DEFERRABLE' and DEFERRED is 'INITIALLY IMMEDIATE' by default."
    },
    {
      "key": "unique_keys",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_relation_keydata",
      "xdb_view": null,
      "empty_means": "empty",
      "sql": "SELECT database, schema, relation, constraintname, conseq, attname, deferrable, deferred FROM {FROM} WHERE contype = 'u' AND schema = :schema AND relation = :relation ORDER BY constraintname, conseq",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema",
          "kind": "value",
          "required": true,
          "default": null
        },
        {
          "name": "relation",
          "kind": "value",
          "required": true,
          "default": null
        }
      ],
      "columns": [
        "database",
        "schema",
        "relation",
        "constraintname",
        "conseq",
        "attname",
        "deferrable",
        "deferred"
      ],
      "used_by": [
        "jdbc getIndexInfo",
        "sqlalchemy get_unique_constraints"
      ],
      "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
      "first_seen": "2026-12-11",
      "last_confirmed": "2026-12-11",
      "reason_excluded": null,
      "notes": "One row per key column, grouped by CONSTRAINTNAME."
    },
    {
      "key": "foreign_keys",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_relation_keydata",
      "xdb_view": null,
      "empty_means": "empty",
      "sql": "SELECT database, schema, relation, constraintname, conseq, attname, pkdatabase, pkschema, pkrelation, pkattname, pkconseq, updt_type, del_type, match_type, deferrable, deferred, refconstrname FROM {FROM} WHERE contype = 'f' AND schema = :schema AND relation = :relation ORDER BY constraintname, conseq",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema",
          "kind": "value",
          "required": true,
          "default": null
        },
        {
          "name": "relation",
          "kind": "value",
          "required": true,
          "default": null
        }
      ],
      "columns": [
        "database",
        "schema",
        "relation",
        "constraintname",
        "conseq",
        "attname",
        "pkdatabase",
        "pkschema",
        "pkrelation",
        "pkattname",
        "pkconseq",
        "updt_type",
        "del_type",
        "match_type",
        "deferrable",
        "deferred",
        "refconstrname"
      ],
      "used_by": [
        "jdbc getImportedKeys",
        "sqlalchemy get_foreign_keys"
      ],
      "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
      "first_seen": "2026-12-11",
      "last_confirmed": "2026-12-11",
      "reason_excluded": null,
      "notes": "The keys of this table that refer to other tables. UPDT_TYPE and DEL_TYPE are 'NO ACTION', 'CASCADE' and so on. MATCH_TYPE is 'UNSPECIFIED'. REFCONSTRNAME is the referred key; it is '' (not NULL) on a primary or unique key row."
    },
    {
      "key": "referencing_keys",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_relation_keydata",
      "xdb_view": null,
      "empty_means": "empty",
      "sql": "SELECT database, schema, relation, constraintname, conseq, attname, pkdatabase, pkschema, pkrelation, pkattname, pkconseq, updt_type, del_type, match_type, deferrable, deferred, refconstrname FROM {FROM} WHERE contype = 'f' AND pkschema = :schema AND pkrelation = :relation ORDER BY database, schema, relation, constraintname, conseq",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema",
          "kind": "value",
          "required": true,
          "default": null
        },
        {
          "name": "relation",
          "kind": "value",
          "required": true,
          "default": null
        }
      ],
      "columns": [
        "database",
        "schema",
        "relation",
        "constraintname",
        "conseq",
        "attname",
        "pkdatabase",
        "pkschema",
        "pkrelation",
        "pkattname",
        "pkconseq",
        "updt_type",
        "del_type",
        "match_type",
        "deferrable",
        "deferred",
        "refconstrname"
      ],
      "used_by": [
        "jdbc getExportedKeys"
      ],
      "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
      "first_seen": "2026-12-11",
      "last_confirmed": "2026-12-11",
      "reason_excluded": null,
      "notes": "The foreign keys of other tables that refer to this table. NPS keeps a foreign key in the catalog of the database of the referring table."
    },
    {
      "key": "procedures",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_procedure",
      "xdb_view": null,
      "empty_means": "empty",
      "sql": "SELECT database, schema, procedure, proceduresignature, arguments, numargs, returns, varargs, executedasowner, owner, description, objid FROM {FROM} WHERE schema LIKE :schema_pattern AND procedure LIKE :procedure_pattern ORDER BY database, schema, procedure, proceduresignature",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "procedure_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        }
      ],
      "columns": [
        "database",
        "schema",
        "procedure",
        "proceduresignature",
        "arguments",
        "numargs",
        "returns",
        "varargs",
        "executedasowner",
        "owner",
        "description",
        "objid"
      ],
      "used_by": [
        "jdbc getProcedures",
        "jdbc getProcedureColumns"
      ],
      "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
      "first_seen": "2026-12-11",
      "last_confirmed": "2026-12-11",
      "reason_excluded": null,
      "notes": "_v_procedure has no _xdb form: read it in each database. ARGUMENTS is '(INTEGER, CHARACTER VARYING(20))'; a VARARGS procedure has '()' and VARARGS true. EXECUTEDASOWNER is BOOLEAN: false means EXECUTE AS CALLER."
    },
    {
      "key": "procedure_definition",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_procedure",
      "xdb_view": null,
      "empty_means": "not_found",
      "sql": "SELECT database, schema, procedure, proceduresignature, arguments, returns, varargs, executedasowner, owner, description, proceduresource FROM {FROM} WHERE schema = :schema AND procedure = :procedure AND arguments = :arguments",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema",
          "kind": "value",
          "required": true,
          "default": null
        },
        {
          "name": "procedure",
          "kind": "value",
          "required": true,
          "default": null
        },
        {
          "name": "arguments",
          "kind": "value",
          "required": true,
          "default": null
        }
      ],
      "columns": [
        "database",
        "schema",
        "procedure",
        "proceduresignature",
        "arguments",
        "returns",
        "varargs",
        "executedasowner",
        "owner",
        "description",
        "proceduresource"
      ],
      "used_by": [],
      "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
      "first_seen": "2026-12-11",
      "last_confirmed": "2026-12-11",
      "reason_excluded": null,
      "notes": "One overload, by the name and ARGUMENTS as NPS stores them: P and (INTEGER, CHARACTER VARYING(20)). Do not look it up by PROCEDURESIGNATURE: NPS keeps the name there as the CREATE wrote it, so a quoted CREATE gives \"P\"(INTEGER) and an unquoted one P(INTEGER) (live 7.2). PROCEDURESOURCE is the text between BEGIN_PROC and END_PROC, with its newlines."
    },
    {
      "key": "synonyms",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_synonym",
      "xdb_view": "_v_synonym_xdb",
      "empty_means": "empty",
      "sql": "SELECT database, schema, synonym_name, refdatabase, refschema, refobjname, owner, description, objid FROM {FROM} WHERE schema LIKE :schema_pattern AND synonym_name LIKE :synonym_pattern ORDER BY database, schema, synonym_name",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "synonym_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        }
      ],
      "columns": [
        "database",
        "schema",
        "synonym_name",
        "refdatabase",
        "refschema",
        "refobjname",
        "owner",
        "description",
        "objid"
      ],
      "used_by": [],
      "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
      "first_seen": "2026-12-11",
      "last_confirmed": "2026-12-11",
      "reason_excluded": null,
      "notes": "REFDATABASE, REFSCHEMA and REFOBJNAME name the object as the CREATE SYNONYM gave it."
    },
    {
      "key": "synonym",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_synonym",
      "xdb_view": null,
      "empty_means": "not_found",
      "sql": "SELECT database, schema, synonym_name, refdatabase, refschema, refobjname, owner, description FROM {FROM} WHERE schema = :schema AND synonym_name = :synonym",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema",
          "kind": "value",
          "required": true,
          "default": null
        },
        {
          "name": "synonym",
          "kind": "value",
          "required": true,
          "default": null
        }
      ],
      "columns": [
        "database",
        "schema",
        "synonym_name",
        "refdatabase",
        "refschema",
        "refobjname",
        "owner",
        "description"
      ],
      "used_by": [],
      "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
      "first_seen": "2026-12-11",
      "last_confirmed": "2026-12-11",
      "reason_excluded": null,
      "notes": ""
    },
    {
      "key": "sequences",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_sequence",
      "xdb_view": "_v_sequence_xdb",
      "empty_means": "empty",
      "sql": "SELECT database, schema, seqname, owner, objid FROM {FROM} WHERE schema LIKE :schema_pattern AND seqname LIKE :sequence_pattern AND objid > :min_objid ORDER BY database, schema, seqname",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "sequence_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "min_objid",
          "kind": "int",
          "required": false,
          "default": 200000
        }
      ],
      "columns": [
        "database",
        "schema",
        "seqname",
        "owner",
        "objid"
      ],
      "used_by": [
        "sqlalchemy has_sequence"
      ],
      "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
      "first_seen": "2026-12-11",
      "last_confirmed": "2026-12-11",
      "reason_excluded": null,
      "notes": "_v_sequence has no START, INCREMENT or limits: see 'sequence_attributes'."
    },
    {
      "key": "sequence_attributes",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": null,
      "xdb_view": null,
      "empty_means": "not_found",
      "sql": "SELECT sequence_name, CASE datatype WHEN 20 THEN 'BIGINT' WHEN 23 THEN 'INTEGER' WHEN 21 THEN 'SMALLINT' WHEN 2500 THEN 'BYTEINT' END AS data_type, datatype, last_value, increment_by, min_value, max_value, is_cycled, is_called, cache_value, CASE WHEN NOT is_called THEN last_value WHEN is_cycled AND increment_by > 0 AND last_value > max_value - increment_by THEN min_value WHEN is_cycled AND increment_by < 0 AND last_value < min_value - increment_by THEN max_value ELSE last_value + increment_by END AS start_with FROM {IDENT:database}.{IDENT:schema}.{IDENT:sequence}",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": true,
          "default": null
        },
        {
          "name": "schema",
          "kind": "identifier",
          "required": true,
          "default": null
        },
        {
          "name": "sequence",
          "kind": "identifier",
          "required": true,
          "default": null
        }
      ],
      "columns": [
        "sequence_name",
        "data_type",
        "datatype",
        "last_value",
        "increment_by",
        "min_value",
        "max_value",
        "is_cycled",
        "is_called",
        "cache_value",
        "start_with"
      ],
      "used_by": [],
      "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
      "first_seen": "2026-12-11",
      "last_confirmed": "2026-12-11",
      "reason_excluded": null,
      "notes": "A sequence reads as a one-row relation. The lab users get 'Permission denied' on _vt_sequence. DATATYPE is the type OID: 20 BIGINT, 23 INTEGER, 21 SMALLINT, 2500 BYTEINT (live, 7.2 and 11.2); another OID gives a NULL DATA_TYPE, and the sequence DDL rule refuses it. START_WITH is LAST_VALUE before the first NEXT VALUE, else the next value; NPS hands out values from a cache, so a new sequence that starts there gives no value twice. Version difference: CACHE_VALUE of a default INTEGER sequence is 10000 on 7.2 and 100000 on 11.2. CREATE SEQUENCE has no CACHE clause, so the DDL omits it."
    },
    {
      "key": "table_sizes",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_table_storage_stat",
      "xdb_view": null,
      "empty_means": "empty",
      "sql": "SELECT schema, tablename, objtype, owner, reldistmethod, allocated_bytes, used_bytes, skew, objid FROM {FROM} WHERE schema LIKE :schema_pattern AND tablename LIKE :table_pattern AND objid > :min_objid ORDER BY schema, tablename",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "table_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "min_objid",
          "kind": "int",
          "required": false,
          "default": 200000
        }
      ],
      "columns": [
        "schema",
        "tablename",
        "objtype",
        "owner",
        "reldistmethod",
        "allocated_bytes",
        "used_bytes",
        "skew",
        "objid"
      ],
      "used_by": [
        "catalog API"
      ],
      "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)",
      "first_seen": "2026-12-12",
      "last_confirmed": "2026-12-12",
      "reason_excluded": null,
      "notes": "The storage of each table of the database: tables and external tables (OBJTYPE 'TABLE' or 'EXTERNAL TABLE'). ALLOCATED_BYTES, USED_BYTES and SKEW are NUMERIC, and NULL for a table with no data on disk and for an external table: NULL is 'no storage', never 0. RELDISTMETHOD is a number (6004 for a table, 6005 for an external table, live). The view has no DATABASE column; \"DB\".._v_table_storage_stat gives the rows of that database (live). There is no _xdb view (live 7.2 and 11.2)."
    },
    {
      "key": "sessions",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_session",
      "xdb_view": null,
      "empty_means": "empty",
      "sql": "SELECT id, pid, username, dbname, type, conntime, status, command, priority, ipaddr, client_os_username FROM {FROM} WHERE COALESCE(username, '') LIKE :user_pattern AND COALESCE(dbname, '') LIKE :database_pattern ORDER BY id",
      "params": [
        {
          "name": "user_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "database_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        }
      ],
      "columns": [
        "id",
        "pid",
        "username",
        "dbname",
        "type",
        "conntime",
        "status",
        "command",
        "priority",
        "ipaddr",
        "client_os_username"
      ],
      "used_by": [
        "catalog API"
      ],
      "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)",
      "first_seen": "2026-12-12",
      "last_confirmed": "2026-12-12",
      "reason_excluded": null,
      "notes": "A user without the ADMIN privilege sees only some rows; that is a valid answer, not an error. The lab user without ADMIN sees only its own sessions (live: 1 row on 7.2, 2 on 11.2, all of that user). COALESCE in the WHERE clause keeps a row with a NULL name when the pattern is '%'. IPADDR is the client address; CONNTIME is the connect time."
    },
    {
      "key": "running_queries",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_qrystat",
      "xdb_view": null,
      "empty_means": "empty",
      "sql": "SELECT qs_sessionid, qs_planid, qs_clientid, qs_cliipaddr, qs_sql, qs_state, qs_tsubmit, qs_tstart, qs_priority, qs_estcost, qs_snippets, qs_cursnipt, qs_resrows, qs_resbytes FROM {FROM} ORDER BY qs_tsubmit, qs_sessionid, qs_planid",
      "params": [],
      "columns": [
        "qs_sessionid",
        "qs_planid",
        "qs_clientid",
        "qs_cliipaddr",
        "qs_sql",
        "qs_state",
        "qs_tsubmit",
        "qs_tstart",
        "qs_priority",
        "qs_estcost",
        "qs_snippets",
        "qs_cursnipt",
        "qs_resrows",
        "qs_resbytes"
      ],
      "used_by": [
        "catalog API"
      ],
      "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)",
      "first_seen": "2026-12-12",
      "last_confirmed": "2026-12-12",
      "reason_excluded": null,
      "notes": "A user without the ADMIN privilege sees only some rows; that is a valid answer, not an error. The view holds only the queries that run now; the system bounds its size. The lab user without ADMIN saw 0 rows with no other query running (live 7.2 and 11.2): an empty list is a valid answer."
    },
    {
      "key": "query_history",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_qryhist",
      "xdb_view": null,
      "empty_means": "empty",
      "sql": "SELECT qh_sessionid, qh_planid, qh_database, qh_user, qh_sql, qh_tsubmit, qh_tstart, qh_tend, qh_priority, qh_estcost, qh_snippets, qh_resrows, qh_resbytes, qh_client_application_name FROM {FROM} WHERE COALESCE(qh_user, '') LIKE :user_pattern AND COALESCE(qh_database, '') LIKE :database_pattern ORDER BY qh_tsubmit DESC, qh_sessionid, qh_planid",
      "params": [
        {
          "name": "user_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "database_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        }
      ],
      "columns": [
        "qh_sessionid",
        "qh_planid",
        "qh_database",
        "qh_user",
        "qh_sql",
        "qh_tsubmit",
        "qh_tstart",
        "qh_tend",
        "qh_priority",
        "qh_estcost",
        "qh_snippets",
        "qh_resrows",
        "qh_resbytes",
        "qh_client_application_name"
      ],
      "used_by": [
        "catalog API"
      ],
      "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)",
      "first_seen": "2026-12-12",
      "last_confirmed": "2026-12-12",
      "reason_excluded": null,
      "notes": "A user without the ADMIN privilege sees only some rows; that is a valid answer, not an error. The view holds only the recent queries (2000 rows on both lab systems); the system bounds its size. For a user without ADMIN, NPS gives the rows of other users with QH_USER, QH_DATABASE and QH_SQL NULL (live, the lab user without ADMIN: 2000 rows, about 1900 of them with these columns NULL). COALESCE in the WHERE clause keeps these rows when the pattern is '%'; a user or database pattern skips them. Newest first."
    },
    {
      "key": "users",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_user",
      "xdb_view": null,
      "empty_means": "empty",
      "sql": "SELECT username, owner, createdate, validuntil, rowlimit, acct_locked, sessiontimeout, querytimeout, def_priority, max_priority, useresourcegrpname, useauth, objid FROM {FROM} WHERE username LIKE :user_pattern ORDER BY username",
      "params": [
        {
          "name": "user_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        }
      ],
      "columns": [
        "username",
        "owner",
        "createdate",
        "validuntil",
        "rowlimit",
        "acct_locked",
        "sessiontimeout",
        "querytimeout",
        "def_priority",
        "max_priority",
        "useresourcegrpname",
        "useauth",
        "objid"
      ],
      "used_by": [
        "catalog API"
      ],
      "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)",
      "first_seen": "2026-12-12",
      "last_confirmed": "2026-12-12",
      "reason_excluded": null,
      "notes": "A user without the ADMIN privilege sees only some rows; that is a valid answer, not an error. The lab user without ADMIN sees only its own user row (live 7.2 and 11.2). ACCT_LOCKED is BOOLEAN; USEAUTH is 'LOCAL' or the external authentication; VALIDUNTIL is NULL for no limit."
    },
    {
      "key": "groups",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_group",
      "xdb_view": null,
      "empty_means": "empty",
      "sql": "SELECT groupname, owner, createdate, rowlimit, sessiontimeout, querytimeout, def_priority, max_priority, grorsgpercent, rsgmaxpercent, collecthistory, concurrentsess, objid FROM {FROM} WHERE groupname LIKE :group_pattern ORDER BY groupname",
      "params": [
        {
          "name": "group_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        }
      ],
      "columns": [
        "groupname",
        "owner",
        "createdate",
        "rowlimit",
        "sessiontimeout",
        "querytimeout",
        "def_priority",
        "max_priority",
        "grorsgpercent",
        "rsgmaxpercent",
        "collecthistory",
        "concurrentsess",
        "objid"
      ],
      "used_by": [
        "catalog API"
      ],
      "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)",
      "first_seen": "2026-12-12",
      "last_confirmed": "2026-12-12",
      "reason_excluded": null,
      "notes": "A user without the ADMIN privilege sees only some rows; that is a valid answer, not an error. The lab user without ADMIN sees no group row, not even PUBLIC (live 7.2 and 11.2), although group_members lists PUBLIC for it."
    },
    {
      "key": "group_members",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_groupusers",
      "xdb_view": null,
      "empty_means": "empty",
      "sql": "SELECT groupname, username FROM {FROM} WHERE groupname LIKE :group_pattern AND username LIKE :user_pattern ORDER BY groupname, username",
      "params": [
        {
          "name": "group_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "user_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        }
      ],
      "columns": [
        "groupname",
        "username"
      ],
      "used_by": [
        "catalog API"
      ],
      "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)",
      "first_seen": "2026-12-12",
      "last_confirmed": "2026-12-12",
      "reason_excluded": null,
      "notes": "A user without the ADMIN privilege sees only some rows; that is a valid answer, not an error. The lab user without ADMIN sees one row: PUBLIC and its own name (live 7.2 and 11.2)."
    },
    {
      "key": "functions",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_function",
      "xdb_view": null,
      "empty_means": "empty",
      "sql": "SELECT database, schema, function, owner, createdate, description, returns, arguments, functionsignature, deterministic, fenced, externalname, objid FROM {FROM} WHERE schema LIKE :schema_pattern AND function LIKE :function_pattern AND objid > :min_objid ORDER BY database, schema, function, functionsignature",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "function_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "min_objid",
          "kind": "int",
          "required": false,
          "default": 200000
        }
      ],
      "columns": [
        "database",
        "schema",
        "function",
        "owner",
        "createdate",
        "description",
        "returns",
        "arguments",
        "functionsignature",
        "deterministic",
        "fenced",
        "externalname",
        "objid"
      ],
      "used_by": [
        "catalog API"
      ],
      "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)",
      "first_seen": "2026-12-12",
      "last_confirmed": "2026-12-12",
      "reason_excluded": null,
      "notes": "The user-defined functions (UDX) of the database, one row for each signature. min_objid 0 lists the built-in functions too. DETERMINISTIC and FENCED are BOOLEAN; EXTERNALNAME is the entry point of the object file. There is no _xdb view (live 7.2 and 11.2)."
    },
    {
      "key": "aggregates",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_aggregate",
      "xdb_view": null,
      "empty_means": "empty",
      "sql": "SELECT database, schema, aggregate, owner, createdate, description, returns, arguments, aggregatesignature, objid FROM {FROM} WHERE schema LIKE :schema_pattern AND aggregate LIKE :aggregate_pattern AND objid > :min_objid ORDER BY database, schema, aggregate, aggregatesignature",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "aggregate_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "min_objid",
          "kind": "int",
          "required": false,
          "default": 200000
        }
      ],
      "columns": [
        "database",
        "schema",
        "aggregate",
        "owner",
        "createdate",
        "description",
        "returns",
        "arguments",
        "aggregatesignature",
        "objid"
      ],
      "used_by": [
        "catalog API"
      ],
      "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)",
      "first_seen": "2026-12-12",
      "last_confirmed": "2026-12-12",
      "reason_excluded": null,
      "notes": "The user-defined aggregates (UDA) of the database, one row for each signature. min_objid 0 lists the built-in aggregates too. There is no _xdb view (live 7.2 and 11.2)."
    },
    {
      "key": "objects",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_objects",
      "xdb_view": null,
      "empty_means": "empty",
      "sql": "SELECT schema, objname, objtype, objclass, owner, createdate, description, objid FROM {FROM} WHERE schema LIKE :schema_pattern AND objname LIKE :object_pattern AND objtype LIKE :objtype_pattern AND objid > :min_objid ORDER BY schema, objname, objtype",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "object_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "objtype_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "min_objid",
          "kind": "int",
          "required": false,
          "default": 200000
        }
      ],
      "columns": [
        "schema",
        "objname",
        "objtype",
        "objclass",
        "owner",
        "createdate",
        "description",
        "objid"
      ],
      "used_by": [
        "catalog API"
      ],
      "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)",
      "first_seen": "2026-12-12",
      "last_confirmed": "2026-12-12",
      "reason_excluded": null,
      "notes": "A search across the object types of the database: OBJTYPE is for example 'TABLE', 'EXTERNAL TABLE', 'VIEW', 'SEQUENCE'. _v_objects lists no synonym and no procedure (live 7.2 and 11.2): use the 'synonyms' and 'procedures' queries for them. The view has no DATABASE column; \"DB\".._v_objects gives the objects of that database (live). There is no _xdb view (live 7.2 and 11.2)."
    },
    {
      "key": "plain_views",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": "_v_view",
      "xdb_view": null,
      "empty_means": "empty",
      "sql": "SELECT database, schema, viewname, objtype, owner, description, objid FROM {FROM} WHERE schema LIKE :schema_pattern AND viewname LIKE :view_pattern AND objtype = 'VIEW' AND objid > :min_objid ORDER BY database, schema, viewname",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "view_pattern",
          "kind": "like",
          "required": false,
          "default": "%"
        },
        {
          "name": "min_objid",
          "kind": "int",
          "required": false,
          "default": 200000
        }
      ],
      "columns": [
        "database",
        "schema",
        "viewname",
        "objtype",
        "owner",
        "description",
        "objid"
      ],
      "used_by": [
        "catalog API",
        "DDL export"
      ],
      "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md sections 3 and 5)",
      "first_seen": "2026-12-12",
      "last_confirmed": "2026-12-12",
      "reason_excluded": null,
      "notes": "The plain views of the database: OBJTYPE 'VIEW' only. _v_view also holds 'SYSTEM VIEW' and 'MANAGEMENT VIEW' rows (live 7.2 and 11.2: about 310, with objid < 200000), and this query keeps out any other OBJTYPE, so a materialized view never reaches the view DDL rule, which renders CREATE VIEW. The DDL export lists views with it. The 'views' query lists every OBJTYPE."
    },
    {
      "key": "external_table",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "11",
      "max_nps": null,
      "view": "_v_external",
      "xdb_view": null,
      "empty_means": "not_found",
      "sql": "SELECT e.database, e.schema, e.tablename, t.description, o.extobjname AS dataobject, e.delim, e.escape, e.nullvalue, e.nullvalue IS NOT NULL AS nullvalue_given, e.quotedvalue, e.requirequotes, e.maxerrors, e.maxrows, e.skiprows, e.fillrecord, e.truncstring, e.crinstring, e.ctrlchars, e.lfinstring, e.ignorezero, e.datestyle, COALESCE(e.datedelim, '') AS datedelim, e.timestyle, COALESCE(e.timedelim, '') AS timedelim, COALESCE(e.datetimedelim, '') AS datetimedelim, COALESCE(e.meridiandelim, '') AS meridiandelim, e.decimaldelim, e.boolstyle, e.encoding, e.y2base, e.logdir, e.remotesource, e.socketbufsize, e.includezeroseconds, e.timeextrazeros, e.disablenfc, e.includeheader, e.adjustdistzeroint, CASE WHEN e.recorddelim = chr(10) THEN NULL ELSE e.recorddelim END AS recorddelim, e.recorddelim IS NOT NULL AND e.recorddelim <> chr(10) AS recorddelim_given, e.format, e.compress, CASE WHEN e.rejectfile IS NULL AND e.codeset IS NULL AND e.diststats IS NULL AND e.nullindicator IS NULL AND e.layout IS NULL AND e.logfile IS NULL AND e.badfile IS NULL AND e.recordlength IS NULL AND e.cloud_connstring IS NULL THEN 'NONE' ELSE 'SET' END AS other_options, CASE WHEN o.extobjname LIKE '%''%' THEN 'YES' ELSE 'NO' END AS dataobject_quote FROM {FROM} e JOIN {FROM:_v_extobject} o ON o.objid = e.relid JOIN {FROM:_v_table} t ON t.objid = e.relid WHERE e.schema = :schema AND e.tablename = :relation",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema",
          "kind": "value",
          "required": true,
          "default": null
        },
        {
          "name": "relation",
          "kind": "value",
          "required": true,
          "default": null
        }
      ],
      "columns": [
        "database",
        "schema",
        "tablename",
        "description",
        "dataobject",
        "delim",
        "escape",
        "nullvalue",
        "nullvalue_given",
        "quotedvalue",
        "requirequotes",
        "maxerrors",
        "maxrows",
        "skiprows",
        "fillrecord",
        "truncstring",
        "crinstring",
        "ctrlchars",
        "lfinstring",
        "ignorezero",
        "datestyle",
        "datedelim",
        "timestyle",
        "timedelim",
        "datetimedelim",
        "meridiandelim",
        "decimaldelim",
        "boolstyle",
        "encoding",
        "y2base",
        "logdir",
        "remotesource",
        "socketbufsize",
        "includezeroseconds",
        "timeextrazeros",
        "disablenfc",
        "includeheader",
        "adjustdistzeroint",
        "recorddelim",
        "recorddelim_given",
        "format",
        "compress",
        "other_options",
        "dataobject_quote"
      ],
      "used_by": [
        "DDL external_table"
      ],
      "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)",
      "first_seen": "2026-12-12",
      "last_confirmed": "2026-12-12",
      "reason_excluded": null,
      "notes": "One external table: _v_external joined with _v_extobject (RELID = OBJID; EXTOBJNAME is the DATAOBJECT path) and _v_table (the comment). No row means no such external table. Live facts (7.2 and 11.2): NPS fills a default for an option that the CREATE does not give (DELIM '|', DATESTYLE 'YMD', NULLVALUE 'NULL', QUOTEDVALUE 'NO', BOOLSTYLE '1_0', TIMESTYLE '24HOUR', DATEDELIM '-', TIMEDELIM ':', DATETIMEDELIM ' ', MERIDIANDELIM ' ', LOGDIR '/tmp', MAXERRORS 1, SOCKETBUFSIZE 8388608, RECORDDELIM newline, FORMAT 'TEXT', COMPRESS 'FALSE', ENCODING 'INTERNAL'). A BOOLEAN option reads back true, or NULL for FALSE and for not given. REMOTESOURCE reads back upper case ('ODBC') or NULL. DELIMITER '\\t' and DELIMITER 9 both store a TAB character; RECORDDELIM '\\r\\n' stores the 4 characters as typed. Normalisations: DATEDELIM '', TIMEDELIM '', DATETIMEDELIM '' and MERIDIANDELIM '' read back as NULL, so COALESCE gives '' (NULL here means 'empty', not 'default'); NULLVALUE '' and RECORDDELIM '' read back as '', so the rule tests NULLVALUE_GIVEN and RECORDDELIM_GIVEN and not the text; the default RECORDDELIM (a newline) reads as NULL so that the DDL does not repeat a newline as text. TIMEROUNDNANOS TRUE reads back as TIMEEXTRAZEROS true: the catalog cannot tell the two options apart. OTHER_OPTIONS is 'SET' when an option that the DDL rule does not render has a value (REJECTFILE, CODESET, DISTSTATS, NULLINDICATOR, LAYOUT, LOGFILE, BADFILE, RECORDLENGTH and, on NPS 11, CLOUD_CONNSTRING); NPS refuses LOGFILE and BADFILE ('not yet supported') and RECORDLENGTH for the TEXT format (live). DATAOBJECT_QUOTE is 'YES' when the path holds a single quote: NPS stores such a path one character short ('/tmp/a''b''c.dat' reads back as /tmp/a'b'c.da, live 7.2 and 11.2), so the catalog does not hold the path and the DDL rule refuses the table. This row holds every NPS 11 release (11.0 to 11.3 are one version for this file). NPS 11 adds CLOUD_CONNSTRING (a cloud data source); the lab cannot create one (11.2 needs a cloud pod: 'Mandatory arg uniqueId or env variable POD_NAMESPACE not set'), so a cloud external table makes OTHER_OPTIONS 'SET' and the DDL rule refuses it."
    },
    {
      "key": "external_table",
      "rule_order": 20,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": "7.2",
      "view": "_v_external",
      "xdb_view": null,
      "empty_means": "not_found",
      "sql": "SELECT e.database, e.schema, e.tablename, t.description, o.extobjname AS dataobject, e.delim, e.escape, e.nullvalue, e.nullvalue IS NOT NULL AS nullvalue_given, e.quotedvalue, e.requirequotes, COALESCE(e.maxerrors, 0) AS maxerrors, e.maxrows, e.skiprows, e.fillrecord, e.truncstring, e.crinstring, e.ctrlchars, e.lfinstring, e.ignorezero, e.datestyle, COALESCE(e.datedelim, '') AS datedelim, e.timestyle, COALESCE(e.timedelim, '') AS timedelim, COALESCE(e.datetimedelim, '') AS datetimedelim, COALESCE(e.meridiandelim, '') AS meridiandelim, e.decimaldelim, e.boolstyle, e.encoding, e.y2base, e.logdir, e.remotesource, e.socketbufsize, e.includezeroseconds, e.timeextrazeros, e.disablenfc, e.includeheader, e.adjustdistzeroint, CASE WHEN e.recorddelim = chr(10) THEN NULL ELSE e.recorddelim END AS recorddelim, e.recorddelim IS NOT NULL AND e.recorddelim <> chr(10) AS recorddelim_given, e.format, e.compress, CASE WHEN e.rejectfile IS NULL AND e.codeset IS NULL AND e.diststats IS NULL AND e.nullindicator IS NULL AND e.layout IS NULL AND e.logfile IS NULL AND e.badfile IS NULL AND e.recordlength IS NULL THEN 'NONE' ELSE 'SET' END AS other_options, CASE WHEN o.extobjname LIKE '%''%' THEN 'YES' ELSE 'NO' END AS dataobject_quote FROM {FROM} e JOIN {FROM:_v_extobject} o ON o.objid = e.relid JOIN {FROM:_v_table} t ON t.objid = e.relid WHERE e.schema = :schema AND e.tablename = :relation",
      "params": [
        {
          "name": "database",
          "kind": "identifier",
          "required": false,
          "default": null
        },
        {
          "name": "schema",
          "kind": "value",
          "required": true,
          "default": null
        },
        {
          "name": "relation",
          "kind": "value",
          "required": true,
          "default": null
        }
      ],
      "columns": [
        "database",
        "schema",
        "tablename",
        "description",
        "dataobject",
        "delim",
        "escape",
        "nullvalue",
        "nullvalue_given",
        "quotedvalue",
        "requirequotes",
        "maxerrors",
        "maxrows",
        "skiprows",
        "fillrecord",
        "truncstring",
        "crinstring",
        "ctrlchars",
        "lfinstring",
        "ignorezero",
        "datestyle",
        "datedelim",
        "timestyle",
        "timedelim",
        "datetimedelim",
        "meridiandelim",
        "decimaldelim",
        "boolstyle",
        "encoding",
        "y2base",
        "logdir",
        "remotesource",
        "socketbufsize",
        "includezeroseconds",
        "timeextrazeros",
        "disablenfc",
        "includeheader",
        "adjustdistzeroint",
        "recorddelim",
        "recorddelim_given",
        "format",
        "compress",
        "other_options",
        "dataobject_quote"
      ],
      "used_by": [
        "DDL external_table"
      ],
      "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)",
      "first_seen": "2026-12-12",
      "last_confirmed": "2026-12-12",
      "reason_excluded": null,
      "notes": "One external table: _v_external joined with _v_extobject (RELID = OBJID; EXTOBJNAME is the DATAOBJECT path) and _v_table (the comment). No row means no such external table. Live facts (7.2 and 11.2): NPS fills a default for an option that the CREATE does not give (DELIM '|', DATESTYLE 'YMD', NULLVALUE 'NULL', QUOTEDVALUE 'NO', BOOLSTYLE '1_0', TIMESTYLE '24HOUR', DATEDELIM '-', TIMEDELIM ':', DATETIMEDELIM ' ', MERIDIANDELIM ' ', LOGDIR '/tmp', MAXERRORS 1, SOCKETBUFSIZE 8388608, RECORDDELIM newline, FORMAT 'TEXT', COMPRESS 'FALSE', ENCODING 'INTERNAL'). A BOOLEAN option reads back true, or NULL for FALSE and for not given. REMOTESOURCE reads back upper case ('ODBC') or NULL. DELIMITER '\\t' and DELIMITER 9 both store a TAB character; RECORDDELIM '\\r\\n' stores the 4 characters as typed. Normalisations: DATEDELIM '', TIMEDELIM '', DATETIMEDELIM '' and MERIDIANDELIM '' read back as NULL, so COALESCE gives '' (NULL here means 'empty', not 'default'); NULLVALUE '' and RECORDDELIM '' read back as '', so the rule tests NULLVALUE_GIVEN and RECORDDELIM_GIVEN and not the text; the default RECORDDELIM (a newline) reads as NULL so that the DDL does not repeat a newline as text. TIMEROUNDNANOS TRUE reads back as TIMEEXTRAZEROS true: the catalog cannot tell the two options apart. OTHER_OPTIONS is 'SET' when an option that the DDL rule does not render has a value (REJECTFILE, CODESET, DISTSTATS, NULLINDICATOR, LAYOUT, LOGFILE, BADFILE, RECORDLENGTH and, on NPS 11, CLOUD_CONNSTRING); NPS refuses LOGFILE and BADFILE ('not yet supported') and RECORDLENGTH for the TEXT format (live). DATAOBJECT_QUOTE is 'YES' when the path holds a single quote: NPS stores such a path one character short ('/tmp/a''b''c.dat' reads back as /tmp/a'b'c.da, live 7.2 and 11.2), so the catalog does not hold the path and the DDL rule refuses the table. NPS 7.2 has no CLOUD_CONNSTRING column, and it reads MAXERRORS 0 back as NULL (NPS 11 reads 0, live 11.2; both fill 1 when the option is not given, live), so COALESCE gives 0."
    },
    {
      "key": "identifier_case",
      "rule_order": 10,
      "is_active": true,
      "status": "enabled",
      "min_nps": "7.2",
      "max_nps": null,
      "view": null,
      "xdb_view": null,
      "empty_means": "not_found",
      "sql": "SELECT identifier_case",
      "params": [],
      "columns": [
        "identifier_case"
      ],
      "used_by": [
        "identifier_folds"
      ],
      "source": "live run 2026-12-13 on NPS 7.2.1.11-P2 and 11.2.1.10",
      "first_seen": "2026-12-13",
      "last_confirmed": "2026-12-13",
      "reason_excluded": null,
      "notes": "Gives 'UPPERCASE' on both lab appliances. The column is IDENTIFIER_CASE; an alias 'AS identifier_case' is a syntax error on NPS (a keyword). The section identifier_folds says what a driver does with the value."
    }
  ],
  "ddl": {
    "_about": "DDL reconstruction rules as data (#943). A renderer picks the first active object row for the server version, in rule_order, as for the queries. It runs each query of 'sources' with the object parameters; the first row of 'object_source' is the object row. Each source keeps the 'empty_means' of its query: no row where it is 'not_found' is an error, never empty DDL, and more than one object row is an error too. Each guard of 'guards' must hold on the object row ({field, in: [values]} or {field, set: true}), else the renderer refuses with the guard reason. It then renders the clauses in 'clause_order'. A clause with 'new_statement' starts a new statement; with a 'source', each rendered row or group is a statement of its own. A clause without 'new_statement' adds its text to the current statement. The renderer gives the statements in order and adds 'statement_terminator' to each one that does not already end with it. Clause fields: 'source' (a source name; none means the object row only); 'if' (a field: render only a row where it is true); 'if_set' (a field: render only a row where it is not NULL and not ''); 'group_by' (a field: render once for each group of rows with the same value, in the order of the first row; '*' makes one group of all rows); 'lists' ({name: field}: in a group, the field of each row as a quoted identifier, joined with ', '); 'template'; 'separator' (between rendered rows or groups); 'prefix' and 'suffix' (around the joined text when it is not empty); 'if_empty' (the text when the source has no row); 'parts' ({name: {if or if_set, then, else}}: a template chosen by a field). Placeholders: {field} the raw text, {field:ident} a quoted identifier (\" doubled), {field:literal} a string literal (' doubled). A field comes from the current row, then the object row, then the parameters. A field is true when it is boolean true, a number other than 0, or a text other than '', 'f', 'false', '0', 'no' (any case); NULL is false. Use 'if' only for a BOOLEAN column and 'if_set' for a value: with 'if', a DEFAULT 0 reads as false (the live round trip lost one). The live run renders each active object, drops the object, runs the DDL and compares the catalog rows before and after.",
    "statement_terminator": ";",
    "objects": [
      {
        "object": "table",
        "rule_order": 10,
        "is_active": true,
        "status": "enabled",
        "min_nps": "7.2",
        "max_nps": null,
        "params": [
          {
            "name": "database",
            "kind": "identifier",
            "required": false,
            "default": null
          },
          {
            "name": "schema",
            "kind": "value",
            "required": true,
            "default": null
          },
          {
            "name": "relation",
            "kind": "value",
            "required": true,
            "default": null
          }
        ],
        "sources": {
          "table": "table",
          "columns": "columns",
          "primary_key": "primary_key",
          "unique_keys": "unique_keys",
          "foreign_keys": "foreign_keys",
          "distribution_columns": "distribution_columns",
          "organize_columns": "organize_columns"
        },
        "object_source": "table",
        "guards": [
          {
            "field": "objtype",
            "in": [
              "TABLE"
            ],
            "reason": "only a permanent table: an EXTERNAL TABLE or a TEMP TABLE needs other DDL"
          }
        ],
        "clause_order": [
          "create",
          "columns",
          "primary_key",
          "unique_keys",
          "foreign_keys",
          "close",
          "distribute",
          "organize",
          "table_comment",
          "column_comments"
        ],
        "clauses": {
          "create": {
            "new_statement": true,
            "template": "CREATE TABLE {schema:ident}.{tablename:ident}\n(\n"
          },
          "columns": {
            "source": "columns",
            "template": "    {attname:ident} {format_type}{default}{not_null}",
            "separator": ",\n",
            "parts": {
              "default": {
                "if_set": "coldefault",
                "then": " DEFAULT {coldefault}",
                "else": ""
              },
              "not_null": {
                "if": "attnotnull",
                "then": " NOT NULL",
                "else": ""
              }
            }
          },
          "primary_key": {
            "source": "primary_key",
            "group_by": "constraintname",
            "lists": {
              "columns": "attname"
            },
            "template": ",\n    CONSTRAINT {constraintname:ident} PRIMARY KEY ({columns})"
          },
          "unique_keys": {
            "source": "unique_keys",
            "group_by": "constraintname",
            "lists": {
              "columns": "attname"
            },
            "template": ",\n    CONSTRAINT {constraintname:ident} UNIQUE ({columns})"
          },
          "foreign_keys": {
            "source": "foreign_keys",
            "group_by": "constraintname",
            "lists": {
              "columns": "attname",
              "pk_columns": "pkattname"
            },
            "template": ",\n    CONSTRAINT {constraintname:ident} FOREIGN KEY ({columns}) REFERENCES {pkschema:ident}.{pkrelation:ident} ({pk_columns}) ON UPDATE {updt_type} ON DELETE {del_type}"
          },
          "close": {
            "template": "\n)\n"
          },
          "distribute": {
            "source": "distribution_columns",
            "group_by": "*",
            "lists": {
              "columns": "attname"
            },
            "template": "DISTRIBUTE ON ({columns})",
            "if_empty": "DISTRIBUTE ON RANDOM"
          },
          "organize": {
            "source": "organize_columns",
            "group_by": "*",
            "lists": {
              "columns": "attname"
            },
            "template": "\nORGANIZE ON ({columns})"
          },
          "table_comment": {
            "if_set": "description",
            "new_statement": true,
            "template": "COMMENT ON TABLE {schema:ident}.{tablename:ident} IS {description:literal}"
          },
          "column_comments": {
            "source": "columns",
            "if_set": "description",
            "new_statement": true,
            "template": "COMMENT ON COLUMN {schema:ident}.{tablename:ident}.{attname:ident} IS {description:literal}"
          }
        },
        "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
        "first_seen": "2026-12-11",
        "last_confirmed": "2026-12-11",
        "reason_excluded": null,
        "notes": "Clause order of NPS CREATE TABLE: columns, table constraints, DISTRIBUTE ON, ORGANIZE ON. A table with a foreign key needs the referred table first."
      },
      {
        "object": "view",
        "rule_order": 10,
        "is_active": true,
        "status": "enabled",
        "min_nps": "7.2",
        "max_nps": null,
        "params": [
          {
            "name": "database",
            "kind": "identifier",
            "required": false,
            "default": null
          },
          {
            "name": "schema",
            "kind": "value",
            "required": true,
            "default": null
          },
          {
            "name": "view",
            "kind": "value",
            "required": true,
            "default": null
          }
        ],
        "sources": {
          "view": "view"
        },
        "object_source": "view",
        "guards": [
          {
            "field": "objtype",
            "in": [
              "VIEW"
            ],
            "reason": "a materialized view, system view or management view is not rendered as CREATE VIEW"
          }
        ],
        "clause_order": [
          "create",
          "comment"
        ],
        "clauses": {
          "create": {
            "new_statement": true,
            "template": "CREATE OR REPLACE VIEW {schema:ident}.{viewname:ident} AS\n{definition}"
          },
          "comment": {
            "if_set": "description",
            "new_statement": true,
            "template": "COMMENT ON VIEW {schema:ident}.{viewname:ident} IS {description:literal}"
          }
        },
        "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
        "first_seen": "2026-12-11",
        "last_confirmed": "2026-12-13",
        "reason_excluded": null,
        "notes": "DEFINITION already ends with ';', so the renderer adds no second terminator. The guard on OBJTYPE refuses a materialized, system or management view (live 2026-12-13)."
      },
      {
        "object": "procedure",
        "rule_order": 10,
        "is_active": true,
        "status": "enabled",
        "min_nps": "7.2",
        "max_nps": null,
        "params": [
          {
            "name": "database",
            "kind": "identifier",
            "required": false,
            "default": null
          },
          {
            "name": "schema",
            "kind": "value",
            "required": true,
            "default": null
          },
          {
            "name": "procedure",
            "kind": "value",
            "required": true,
            "default": null
          },
          {
            "name": "arguments",
            "kind": "value",
            "required": true,
            "default": null
          }
        ],
        "sources": {
          "procedure": "procedure_definition"
        },
        "object_source": "procedure",
        "guards": [],
        "clause_order": [
          "create",
          "comment"
        ],
        "clauses": {
          "create": {
            "new_statement": true,
            "template": "CREATE OR REPLACE PROCEDURE {schema:ident}.{procedure:ident}{argument_list}\nRETURNS {returns}\n{execute_as}\nLANGUAGE NZPLSQL AS\nBEGIN_PROC{proceduresource}END_PROC",
            "parts": {
              "argument_list": {
                "if": "varargs",
                "then": "(VARARGS)",
                "else": "{arguments}"
              },
              "execute_as": {
                "if": "executedasowner",
                "then": "EXECUTE AS OWNER",
                "else": "EXECUTE AS CALLER"
              }
            }
          },
          "comment": {
            "if_set": "description",
            "new_statement": true,
            "template": "COMMENT ON PROCEDURE {schema:ident}.{procedure:ident}{arguments} IS {description:literal}"
          }
        },
        "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
        "first_seen": "2026-12-11",
        "last_confirmed": "2026-12-11",
        "reason_excluded": null,
        "notes": ""
      },
      {
        "object": "synonym",
        "rule_order": 10,
        "is_active": true,
        "status": "enabled",
        "min_nps": "7.2",
        "max_nps": null,
        "params": [
          {
            "name": "database",
            "kind": "identifier",
            "required": false,
            "default": null
          },
          {
            "name": "schema",
            "kind": "value",
            "required": true,
            "default": null
          },
          {
            "name": "synonym",
            "kind": "value",
            "required": true,
            "default": null
          }
        ],
        "sources": {
          "synonym": "synonym"
        },
        "object_source": "synonym",
        "guards": [],
        "clause_order": [
          "create"
        ],
        "clauses": {
          "create": {
            "new_statement": true,
            "template": "CREATE SYNONYM {schema:ident}.{synonym_name:ident} FOR {refdatabase:ident}.{refschema:ident}.{refobjname:ident}"
          }
        },
        "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
        "first_seen": "2026-12-11",
        "last_confirmed": "2026-12-11",
        "reason_excluded": null,
        "notes": "A schema-qualified synonym name works on 7.2 and 11.2."
      },
      {
        "object": "sequence",
        "rule_order": 10,
        "is_active": true,
        "status": "enabled",
        "min_nps": "7.2",
        "max_nps": null,
        "params": [
          {
            "name": "database",
            "kind": "identifier",
            "required": true,
            "default": null
          },
          {
            "name": "schema",
            "kind": "identifier",
            "required": true,
            "default": null
          },
          {
            "name": "sequence",
            "kind": "identifier",
            "required": true,
            "default": null
          }
        ],
        "sources": {
          "sequence": "sequence_attributes"
        },
        "object_source": "sequence",
        "guards": [
          {
            "field": "data_type",
            "set": true,
            "reason": "the sequence has a DATATYPE OID that sequence_attributes does not know"
          }
        ],
        "clause_order": [
          "create"
        ],
        "clauses": {
          "create": {
            "new_statement": true,
            "template": "CREATE SEQUENCE {schema:ident}.{sequence:ident} AS {data_type} START WITH {start_with} INCREMENT BY {increment_by} MINVALUE {min_value} MAXVALUE {max_value} {cycle}",
            "parts": {
              "cycle": {
                "if": "is_cycled",
                "then": "CYCLE",
                "else": "NO CYCLE"
              }
            }
          }
        },
        "source": "live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)",
        "first_seen": "2026-12-11",
        "last_confirmed": "2026-12-11",
        "reason_excluded": null,
        "notes": "CREATE SEQUENCE on NPS has no CACHE clause; NPS sets the cache itself, and the default differs by version (see 'sequence_attributes')."
      },
      {
        "object": "external_table",
        "rule_order": 10,
        "is_active": true,
        "status": "enabled",
        "min_nps": "7.2",
        "max_nps": null,
        "params": [
          {
            "name": "database",
            "kind": "identifier",
            "required": false,
            "default": null
          },
          {
            "name": "schema",
            "kind": "value",
            "required": true,
            "default": null
          },
          {
            "name": "relation",
            "kind": "value",
            "required": true,
            "default": null
          }
        ],
        "sources": {
          "external_table": "external_table",
          "columns": "columns"
        },
        "object_source": "external_table",
        "guards": [
          {
            "field": "format",
            "in": [
              "TEXT"
            ],
            "reason": "a fixed-length or compressed external table needs LAYOUT or the internal format; the file does not reconstruct it"
          },
          {
            "field": "compress",
            "in": [
              "FALSE"
            ],
            "reason": "a fixed-length or compressed external table needs LAYOUT or the internal format; the file does not reconstruct it"
          },
          {
            "field": "other_options",
            "in": [
              "NONE"
            ],
            "reason": "the external table has an option that this rule does not render (a cloud connection string, LAYOUT, RECORDLENGTH, NULLINDICATOR, LOGFILE, BADFILE, REJECTFILE, CODESET or DISTSTATS): the DDL would lose it"
          },
          {
            "field": "dataobject_quote",
            "in": [
              "NO"
            ],
            "reason": "the DATAOBJECT path holds a single quote: NPS stores such a path one character short, so the catalog does not hold the real path"
          }
        ],
        "clause_order": [
          "create",
          "columns",
          "using",
          "table_comment",
          "column_comments"
        ],
        "clauses": {
          "create": {
            "new_statement": true,
            "template": "CREATE EXTERNAL TABLE {schema:ident}.{tablename:ident}\n(\n"
          },
          "columns": {
            "source": "columns",
            "template": "    {attname:ident} {format_type}{default}{not_null}",
            "separator": ",\n",
            "parts": {
              "default": {
                "if_set": "coldefault",
                "then": " DEFAULT {coldefault}",
                "else": ""
              },
              "not_null": {
                "if": "attnotnull",
                "then": " NOT NULL",
                "else": ""
              }
            }
          },
          "using": {
            "template": "\n)\nUSING\n(\n    DATAOBJECT ({dataobject:literal}){o_delimiter}{o_escapechar}{o_nullvalue}{o_quotedvalue}{o_requirequotes}{o_maxerrors}{o_maxrows}{o_skiprows}{o_fillrecord}{o_truncstring}{o_crinstring}{o_ctrlchars}{o_lfinstring}{o_ignorezero}{o_datestyle}\n    DATEDELIM {datedelim:literal}{o_timestyle}\n    TIMEDELIM {timedelim:literal}\n    DATETIMEDELIM {datetimedelim:literal}\n    MERIDIANDELIM {meridiandelim:literal}{o_decimaldelim}{o_boolstyle}{o_encoding}{o_y2base}{o_logdir}{o_remotesource}{o_socketbufsize}{o_includezeroseconds}{o_timeextrazeros}{o_disablenfc}{o_includeheader}{o_adjustdistzeroint}{o_recorddelim}{o_format}{o_compress}\n)",
            "parts": {
              "o_delimiter": {
                "if_set": "delim",
                "then": "\n    DELIMITER {delim:literal}",
                "else": ""
              },
              "o_escapechar": {
                "if_set": "escape",
                "then": "\n    ESCAPECHAR {escape:literal}",
                "else": ""
              },
              "o_nullvalue": {
                "if": "nullvalue_given",
                "then": "\n    NULLVALUE {nullvalue:literal}",
                "else": ""
              },
              "o_quotedvalue": {
                "if_set": "quotedvalue",
                "then": "\n    QUOTEDVALUE {quotedvalue:literal}",
                "else": ""
              },
              "o_requirequotes": {
                "if": "requirequotes",
                "then": "\n    REQUIREQUOTES TRUE",
                "else": ""
              },
              "o_maxerrors": {
                "if_set": "maxerrors",
                "then": "\n    MAXERRORS {maxerrors}",
                "else": ""
              },
              "o_maxrows": {
                "if_set": "maxrows",
                "then": "\n    MAXROWS {maxrows}",
                "else": ""
              },
              "o_skiprows": {
                "if_set": "skiprows",
                "then": "\n    SKIPROWS {skiprows}",
                "else": ""
              },
              "o_fillrecord": {
                "if": "fillrecord",
                "then": "\n    FILLRECORD TRUE",
                "else": ""
              },
              "o_truncstring": {
                "if": "truncstring",
                "then": "\n    TRUNCSTRING TRUE",
                "else": ""
              },
              "o_crinstring": {
                "if": "crinstring",
                "then": "\n    CRINSTRING TRUE",
                "else": ""
              },
              "o_ctrlchars": {
                "if": "ctrlchars",
                "then": "\n    CTRLCHARS TRUE",
                "else": ""
              },
              "o_lfinstring": {
                "if": "lfinstring",
                "then": "\n    LFINSTRING TRUE",
                "else": ""
              },
              "o_ignorezero": {
                "if": "ignorezero",
                "then": "\n    IGNOREZERO TRUE",
                "else": ""
              },
              "o_datestyle": {
                "if_set": "datestyle",
                "then": "\n    DATESTYLE {datestyle:literal}",
                "else": ""
              },
              "o_timestyle": {
                "if_set": "timestyle",
                "then": "\n    TIMESTYLE {timestyle:literal}",
                "else": ""
              },
              "o_decimaldelim": {
                "if_set": "decimaldelim",
                "then": "\n    DECIMALDELIM {decimaldelim:literal}",
                "else": ""
              },
              "o_boolstyle": {
                "if_set": "boolstyle",
                "then": "\n    BOOLSTYLE {boolstyle:literal}",
                "else": ""
              },
              "o_encoding": {
                "if_set": "encoding",
                "then": "\n    ENCODING {encoding:literal}",
                "else": ""
              },
              "o_y2base": {
                "if_set": "y2base",
                "then": "\n    Y2BASE {y2base}",
                "else": ""
              },
              "o_logdir": {
                "if_set": "logdir",
                "then": "\n    LOGDIR {logdir:literal}",
                "else": ""
              },
              "o_remotesource": {
                "if_set": "remotesource",
                "then": "\n    REMOTESOURCE {remotesource:literal}",
                "else": ""
              },
              "o_socketbufsize": {
                "if_set": "socketbufsize",
                "then": "\n    SOCKETBUFSIZE {socketbufsize}",
                "else": ""
              },
              "o_includezeroseconds": {
                "if": "includezeroseconds",
                "then": "\n    INCLUDEZEROSECONDS TRUE",
                "else": ""
              },
              "o_timeextrazeros": {
                "if": "timeextrazeros",
                "then": "\n    TIMEEXTRAZEROS TRUE",
                "else": ""
              },
              "o_disablenfc": {
                "if": "disablenfc",
                "then": "\n    DISABLENFC TRUE",
                "else": ""
              },
              "o_includeheader": {
                "if": "includeheader",
                "then": "\n    INCLUDEHEADER TRUE",
                "else": ""
              },
              "o_adjustdistzeroint": {
                "if": "adjustdistzeroint",
                "then": "\n    ADJUSTDISTZEROINT TRUE",
                "else": ""
              },
              "o_recorddelim": {
                "if": "recorddelim_given",
                "then": "\n    RECORDDELIM {recorddelim:literal}",
                "else": ""
              },
              "o_format": {
                "if_set": "format",
                "then": "\n    FORMAT {format:literal}",
                "else": ""
              },
              "o_compress": {
                "if_set": "compress",
                "then": "\n    COMPRESS {compress:literal}",
                "else": ""
              }
            }
          },
          "table_comment": {
            "if_set": "description",
            "new_statement": true,
            "template": "COMMENT ON TABLE {schema:ident}.{tablename:ident} IS {description:literal}"
          },
          "column_comments": {
            "source": "columns",
            "if_set": "description",
            "new_statement": true,
            "template": "COMMENT ON COLUMN {schema:ident}.{tablename:ident}.{attname:ident} IS {description:literal}"
          }
        },
        "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 4)",
        "first_seen": "2026-12-12",
        "last_confirmed": "2026-12-12",
        "reason_excluded": null,
        "notes": "CREATE EXTERNAL TABLE with the columns and USING (DATAOBJECT ... options). Every option that the catalog holds is rendered, the defaults too, so the round trip gives the same _v_external row. Text values are literals (NPS accepts a quoted value for every text option, live, and a TAB or a newline inside the literal). A BOOLEAN option renders as '<OPTION> TRUE' only when it is true: FALSE reads back NULL, the same as not given. Numbers (MAXERRORS, MAXROWS, SKIPROWS, Y2BASE, SOCKETBUFSIZE) are raw. TIMEROUNDNANOS renders as TIMEEXTRAZEROS (the catalog holds the two in one column). The live round trip renders two ICX_CAT_* external tables with many options, drops them, runs the DDL and compares the external_table and columns rows."
      }
    ],
    "export": {
      "_about": "The order of a DDL export of one schema (CATALOG-AND-LOAD.md section 5). The export holds six kinds: sequence, table, external_table, view, procedure and synonym. It does not export functions, aggregates, libraries, materialized views or other kinds, and it does not refuse a schema that holds them. First the reader runs 'schema_check': it runs that 'list_query' with its 'list_args' and 'list_values' (as below) and needs a row whose 'match_field' equals the schema exactly; no such row is a not-found error (a schema that does not exist; the reader has folded a plain name first, see identifier_folds, so 'admin' finds ADMIN and the quoted name '\"admin\"' finds no schema on an UPPERCASE system). An empty or missing schema name is an error. Then the reader takes the rows of 'order' in rule_order that are active and whose version range holds the server version. An 'objects' filter is a list of kinds; the reader folds each kind to lower case. A filter that is a plain string, holds a value that is not text, or is empty is an error, and a kind in the filter with no such row is an error. For each row it runs 'list_query' with these parameters: each 'list_args' entry {param: argument} gives the export argument 'schema' or 'database' (an argument that goes to a 'like' parameter is escaped with parameter_contract.like_escape, so it matches the name exactly; an argument that is None is not given); each 'list_values' entry {param: value} gives the value as it is. With 'sort_field', the rows are sorted by that column, ascending, and rows with the same value keep the list order; without it they keep the order of the list query. For each listed row it renders the DDL object 'object' with the parameters 'ddl_params' {DDL param: list column}. The statements of the objects follow one another in that order. A DDL rule that refuses a listed object (a guard) or does not find it is an error that names the object; the export never skips a listed object and never returns a partial list. An existing schema with no object of the six kinds gives an empty list. Each object is at most once in the list.",
      "schema_check": {
        "list_query": "schemas",
        "list_args": {
          "database": "database",
          "schema_pattern": "schema"
        },
        "list_values": {
          "min_schemaid": 0
        },
        "match_field": "schema",
        "notes": "NPS compares schema names with LIKE case by case: a name that reaches this query as 'admin' does not find ADMIN (live 7.2 and 11.2). The named export_ddl function folds a plain name first (identifier_folds), so 'admin' finds ADMIN and '\"admin\"' does not. min_schemaid 0 lets the check find every schema that exists."
      },
      "order": [
        {
          "rule_order": 10,
          "is_active": true,
          "status": "enabled",
          "min_nps": "7.2",
          "max_nps": null,
          "object": "sequence",
          "list_query": "sequences",
          "list_args": {
            "database": "database",
            "schema_pattern": "schema"
          },
          "list_values": {},
          "ddl_params": {
            "database": "database",
            "schema": "schema",
            "sequence": "seqname"
          },
          "sort_field": null,
          "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 5)",
          "first_seen": "2026-12-12",
          "last_confirmed": "2026-12-12",
          "reason_excluded": null,
          "notes": "First: a table column DEFAULT can read a sequence. The sequence DDL needs the database: it comes from the DATABASE column of the list row."
        },
        {
          "rule_order": 20,
          "is_active": true,
          "status": "enabled",
          "min_nps": "7.2",
          "max_nps": null,
          "object": "table",
          "list_query": "tables",
          "list_args": {
            "database": "database",
            "schema_pattern": "schema"
          },
          "list_values": {
            "objtype_pattern": "TABLE"
          },
          "ddl_params": {
            "database": "database",
            "schema": "schema",
            "relation": "tablename"
          },
          "sort_field": "objid",
          "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 5)",
          "first_seen": "2026-12-12",
          "last_confirmed": "2026-12-12",
          "reason_excluded": null,
          "notes": "Only OBJTYPE 'TABLE' (a TEMP TABLE is not exported). In creation order (OBJID), so that the table that a foreign key refers to comes first. A foreign key that ALTER TABLE added later can refer to a table with a higher OBJID: then the export fails when it runs."
        },
        {
          "rule_order": 30,
          "is_active": true,
          "status": "enabled",
          "min_nps": "7.2",
          "max_nps": null,
          "object": "external_table",
          "list_query": "tables",
          "list_args": {
            "database": "database",
            "schema_pattern": "schema"
          },
          "list_values": {
            "objtype_pattern": "EXTERNAL TABLE"
          },
          "ddl_params": {
            "database": "database",
            "schema": "schema",
            "relation": "tablename"
          },
          "sort_field": null,
          "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 5)",
          "first_seen": "2026-12-12",
          "last_confirmed": "2026-12-12",
          "reason_excluded": null,
          "notes": "The external table rule refuses a fixed-length, compressed or cloud external table: the export then fails and names the table."
        },
        {
          "rule_order": 40,
          "is_active": true,
          "status": "enabled",
          "min_nps": "7.2",
          "max_nps": null,
          "object": "view",
          "list_query": "plain_views",
          "list_args": {
            "database": "database",
            "schema_pattern": "schema"
          },
          "list_values": {},
          "ddl_params": {
            "database": "database",
            "schema": "schema",
            "view": "viewname"
          },
          "sort_field": "objid",
          "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 5)",
          "first_seen": "2026-12-12",
          "last_confirmed": "2026-12-12",
          "reason_excluded": null,
          "notes": "plain_views lists only OBJTYPE 'VIEW': a materialized view is not exported. In creation order (OBJID): a view that reads another view comes after it."
        },
        {
          "rule_order": 50,
          "is_active": true,
          "status": "enabled",
          "min_nps": "7.2",
          "max_nps": null,
          "object": "procedure",
          "list_query": "procedures",
          "list_args": {
            "database": "database",
            "schema_pattern": "schema"
          },
          "list_values": {},
          "ddl_params": {
            "database": "database",
            "schema": "schema",
            "procedure": "procedure",
            "arguments": "arguments"
          },
          "sort_field": null,
          "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 5)",
          "first_seen": "2026-12-12",
          "last_confirmed": "2026-12-12",
          "reason_excluded": null,
          "notes": "One DDL for each overload (ARGUMENTS)."
        },
        {
          "rule_order": 60,
          "is_active": true,
          "status": "enabled",
          "min_nps": "7.2",
          "max_nps": null,
          "object": "synonym",
          "list_query": "synonyms",
          "list_args": {
            "database": "database",
            "schema_pattern": "schema"
          },
          "list_values": {},
          "ddl_params": {
            "database": "database",
            "schema": "schema",
            "synonym": "synonym_name"
          },
          "sort_field": null,
          "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 5)",
          "first_seen": "2026-12-12",
          "last_confirmed": "2026-12-12",
          "reason_excluded": null,
          "notes": "Last: a synonym names an object that must exist."
        }
      ]
    }
  }
}
SMARTWIRE_CATALOG_JSON;
}

/**
 * (B2, CATALOG-AND-LOAD.md 7.3) A load value that PHP has no own type for:
 * bytes (VARBINARY), an exact decimal (NUMERIC), a date or a time of day.
 * The load reads a PHP null, bool, int, float, string and
 * \DateTimeInterface by itself (SmartWireLoad::valueKind()).
 *
 *   SmartWireValue::bytes("\x01\xff"), SmartWireValue::decimal('12.50'),
 *   SmartWireValue::date('2024-02-29'), SmartWireValue::time('13:45:00.5')
 */
final class SmartWireValue
{
    private string $kind;
    private string $text;

    private function __construct(string $kind, string $text)
    {
        $this->kind = $kind;
        $this->text = $text;
    }

    /** Bytes for a VARBINARY column (the kind bytes). */
    public static function bytes(string $bytes): self
    {
        return new self('bytes', $bytes);
    }

    /**
     * An exact decimal (the kind decimal): digits with an optional sign and
     * an optional fraction, no exponent. An integer beyond the range of a
     * PHP int is a decimal with no fraction: it gives NUMERIC(p,0).
     */
    public static function decimal(string $text): self
    {
        if (!preg_match('/\A[+-]?[0-9]+(\.[0-9]+)?\z/', $text)) {
            throw new \InvalidArgumentException(
                'SmartWireValue::decimal() takes digits with an optional sign and fraction, no exponent');
        }
        return new self('decimal', ltrim($text, '+'));
    }

    /** A date (the kind date): 'YYYY-MM-DD', or the date of a \DateTimeInterface. */
    public static function date($value): self
    {
        if ($value instanceof \DateTimeInterface) {
            $value = $value->format('Y-m-d');
        }
        if (!is_string($value) || !preg_match('/\A([0-9]{4})-([0-9]{2})-([0-9]{2})\z/', $value, $m)
            || (int) $m[1] < 1 || !checkdate((int) $m[2], (int) $m[3], (int) $m[1])) {
            throw new \InvalidArgumentException('SmartWireValue::date() takes a valid date YYYY-MM-DD (year 1 to 9999)');
        }
        return new self('date', $value);
    }

    /**
     * A time of day with no time zone (the kind time): 'HH:MM:SS' with up
     * to 6 fraction digits, or the wall-clock time of a \DateTimeInterface.
     */
    public static function time($value): self
    {
        if ($value instanceof \DateTimeInterface) {
            $us = (int) $value->format('u');
            $value = $value->format('H:i:s') . ($us !== 0 ? '.' . $value->format('u') : '');
        }
        if (!is_string($value) || !preg_match('/\A([0-9]{2}):([0-9]{2}):([0-9]{2})(\.[0-9]{1,6})?\z/', $value, $m)
            || (int) $m[1] > 23 || (int) $m[2] > 59 || (int) $m[3] > 59) {
            throw new \InvalidArgumentException('SmartWireValue::time() takes a time HH:MM:SS[.ffffff] with no time zone');
        }
        return new self('time', $value);
    }

    /** The value kind of bulk-load.json: bytes, decimal, date or time. */
    public function kind(): string { return $this->kind; }

    /** The text form (the raw bytes for the kind bytes). */
    public function text(): string { return $this->text; }
}

/**
 * (B2) The result of SmartWire::loadRows() and SmartWire::loadCsv().
 * getInserted() comes from the command tag of the INSERT, never from the
 * number of rows sent; getRejected() is sent - inserted.
 */
final class SmartWireLoadResult
{
    private string $table;
    private int $sent;
    private int $inserted;
    private bool $created;
    /** @var list<array<string, mixed>> */
    private array $badRows;

    /** @param list<array<string, mixed>> $badRows */
    public function __construct(string $table, int $sent, int $inserted, bool $created, array $badRows)
    {
        $this->table = $table;
        $this->sent = $sent;
        $this->inserted = $inserted;
        $this->created = $created;
        $this->badRows = $badRows;
    }

    /** The loaded table as SQL text: "SCHEMA"."TABLE". */
    public function getTable(): string { return $this->table; }
    /** The number of rows written to the file. */
    public function getSent(): int { return $this->sent; }
    /** The number of rows that the server inserted (the INSERT command tag). */
    public function getInserted(): int { return $this->inserted; }
    /** sent - inserted: the rows that the server refused (at most max_errors). */
    public function getRejected(): int { return $this->sent - $this->inserted; }
    /** True when the load created the table. */
    public function isCreated(): bool { return $this->created; }
    /**
     * The rows that the server logged as bad: arrays with 'row' (1-based
     * record of the load), 'line' (CSV line or null), 'column', 'type' and
     * 'reason' (the full server text; it can quote the field value).
     * @return list<array<string, mixed>>
     */
    public function getBadRows(): array { return $this->badRows; }
}

/**
 * (B2) A failed load after the INSERT went to the server. getSqlState() is
 * the SQLSTATE of the server error, or '22000' for
 * SmartWireBadRowsException. getBadRows() lists the rows that the server
 * logged as bad (it may be empty), getRowsSent() the rows of the file. The
 * message names a bad row by its number, line, column and error class only;
 * the full server reason (it can quote the field value) is in getBadRows().
 */
class SmartWireLoadException extends SmartWireException
{
    /** @var list<array<string, mixed>> */
    private array $badRows;
    private int $rowsSent;

    /** @param list<array<string, mixed>> $badRows */
    public function __construct(string $message, ?string $sqlState, array $badRows, int $rowsSent,
                                ?\Throwable $previous = null)
    {
        parent::__construct($message, $sqlState, [], $previous);
        $this->badRows = $badRows;
        $this->rowsSent = $rowsSent;
    }

    /** @return list<array<string, mixed>> */
    public function getBadRows(): array { return $this->badRows; }
    public function getRowsSent(): int { return $this->rowsSent; }
}

/**
 * (B2) The server refused more rows than max_errors allows. With
 * max_errors 0 one bad row fails the load, and no row is loaded. SQLSTATE
 * 22000.
 */
final class SmartWireBadRowsException extends SmartWireLoadException
{
}

/**
 * (B2, CATALOG-AND-LOAD.md section 7) The bulk load of SmartWire::loadRows()
 * and SmartWire::loadCsv(). Both load through ONE external-table statement
 * INSERT INTO t SELECT * FROM EXTERNAL '<file>' (...) USING (...) from a
 * private temporary client file. libsmartwire sends the file (its
 * REMOTESOURCE 'odbc' handling), so the load works on NPS 7.2 and NPS 11.2.
 *
 * Every rule is DATA: SHIPPED_JSON, a byte-equal copy of
 * smartwire-drivers/bulk-load.json (test/bulk_load_b2_test.php proves it).
 * The SQL text, the USING options, the type of a new column, the CSV
 * reading of a value, the encoding of a column and the escaping of a value
 * come from it. The only list in this class is the map from a PHP value to
 * a kind (valueKind()). The reference is smartwire/load.py of the Python
 * driver.
 * @internal use SmartWire::loadRows() and SmartWire::loadCsv()
 */
final class SmartWireLoad
{
    /** The 'version' of the file layout that this reader knows. */
    public const SUPPORTED_FILE_VERSION = 1;
    /** The SQLSTATE of SmartWireBadRowsException. */
    public const BAD_ROWS_STATE = '22000';
    private const CREATE_VALUES = ['if_missing', 'never'];
    /** A caller's column type goes into the SQL text: words and an optional (n) or (n,m). */
    private const SQL_TYPE_RE = '/\A[A-Za-z][A-Za-z0-9_]*(?: [A-Za-z][A-Za-z0-9_]*)*(?:\(\s*[0-9]+\s*(?:,\s*[0-9]+\s*)?\))?\z/';
    private const TAG_RE = '/\AINSERT [0-9]+ ([0-9]+)\z/';
    /** A line of the "Found bad records" list of an .nzlog file: 1: 6(16) [3, DATE] month greater than 12, "2024-13-45". */
    private const BAD_RE = '/^\s*\d+:\s+(\d+)\(\d+\)\s+\[(\d+),\s*([^\]]*)\]\s*(.*)$/';

    /** @var array<string, mixed>|null the parsed shipped file */
    private static ?array $shipped = null;

    /** @var (\Closure(string): void)|null test seam: runs before the INSERT with the work directory */
    public static ?\Closure $beforeInsertHook = null;

    /**
     * The parsed bulk-load file: the shipped copy, or the JSON text $json.
     * A file that does not parse, or that has a key or value that this
     * reader does not know, throws.
     * @return array<string, mixed>
     */
    public static function document(?string $json = null): array
    {
        if ($json === null && self::$shipped !== null) {
            return self::$shipped;
        }
        $doc = json_decode($json ?? self::SHIPPED_JSON, true, 512, JSON_BIGINT_AS_STRING);
        if (!is_array($doc)) {
            throw new SmartWireException('bulk-load.json does not parse: ' . json_last_error_msg());
        }
        self::checkDocument($doc);
        if ($json === null) {
            self::$shipped = $doc;
        }
        return $doc;
    }

    private static function bad(string $what): SmartWireException
    {
        return new SmartWireException("bulk-load.json: $what");
    }

    /**
     * The structure that this reader relies on. RULE KEYS (review of jdbc
     * #1117): a key of csv_rules or escape_rules, an encoding, a float form
     * or a kind that this reader does not implement is an error, never a
     * silent default (an unknown encoding must not read as ASCII).
     */
    private static function checkDocument(array $doc): void
    {
        if (($doc['version'] ?? null) !== self::SUPPORTED_FILE_VERSION) {
            throw self::bad('file version ' . var_export($doc['version'] ?? null, true)
                            . ' is not supported (this driver reads version ' . self::SUPPORTED_FILE_VERSION . ')');
        }
        foreach (['statements', 'using_options', 'kind_merge', 'type_rules', 'text_rules', 'column_encodings',
                  'float_text_rules', 'value_refusals', 'target_relation_types', 'value_kinds'] as $k) {
            if (!is_array($doc[$k] ?? null) || !self::isList($doc[$k])) {
                throw self::bad("'$k' must be a list");
            }
        }
        foreach (['escape_rules', 'csv_rules'] as $k) {
            if (!is_array($doc[$k] ?? null) || self::isList($doc[$k])) {
                throw self::bad("'$k' must be an object");
            }
        }
        $kinds = [];
        foreach ($doc['value_kinds'] as $r) {
            $kinds[] = $r['kind'] ?? null;
        }
        foreach (array_merge(['integer', 'float', 'decimal', 'boolean', 'date', 'timestamp', 'time', 'text', 'bytes'], $kinds) as $k) {
            if (!in_array($k, ['integer', 'float', 'decimal', 'boolean', 'date', 'timestamp', 'time', 'text', 'bytes'], true)
                || !in_array($k, $kinds, true)) {
                throw self::bad('value_kinds has ' . var_export($k, true) . ' (the reader knows integer, float, decimal, '
                                . 'boolean, date, timestamp, time, text, bytes, and needs each of them)');
            }
        }
        $csv = $doc['csv_rules'];
        foreach (array_keys($csv) as $k) {
            if (!in_array($k, ['encoding', 'strip_bom', 'unquoted_empty', 'quoted_empty', 'record_ends',
                               'skip_empty_lines', 'conflict_kind', 'about'], true)) {
                throw self::bad("csv_rules has the key '$k' that this reader does not know");
            }
        }
        if (($csv['encoding'] ?? null) !== 'utf-8') {
            throw self::bad('csv_rules.encoding is ' . var_export($csv['encoding'] ?? null, true) . ' (only utf-8 is known)');
        }
        if (($csv['unquoted_empty'] ?? null) !== 'null' || ($csv['quoted_empty'] ?? null) !== 'empty_string') {
            throw self::bad('csv_rules.unquoted_empty must be null and quoted_empty empty_string (the only values that the reader knows)');
        }
        if (!is_bool($csv['strip_bom'] ?? null) || !is_bool($csv['skip_empty_lines'] ?? null)) {
            throw self::bad('csv_rules.strip_bom and skip_empty_lines must be true or false');
        }
        $ends = $csv['record_ends'] ?? null;
        if (!is_array($ends) || count($ends) !== 3 || array_diff(["\r\n", "\n", "\r"], $ends) !== []) {
            throw self::bad('csv_rules.record_ends is not CR LF, LF and CR (the only record ends that the reader knows)');
        }
        if (!in_array($csv['conflict_kind'] ?? null, $kinds, true) || !in_array($doc['null_kind'] ?? null, $kinds, true)) {
            throw self::bad('csv_rules.conflict_kind and null_kind must be value kinds');
        }
        $esc = $doc['escape_rules'];
        foreach (array_keys($esc) as $k) {
            if (!in_array($k, ['delimiter', 'escape', 'null_marker', 'record_end', 'escaped_characters',
                               'refused_characters', 'about', 'proof'], true)) {
                throw self::bad("escape_rules has the key '$k' that this reader does not know");
            }
        }
        foreach (['delimiter', 'escape', 'null_marker', 'record_end'] as $k) {
            if (!is_string($esc[$k] ?? null) || $esc[$k] === '' || preg_match('/[^\x01-\x7f]/', $esc[$k])) {
                throw self::bad("escape_rules.$k must be ASCII text");
            }
        }
        foreach (['escaped_characters', 'refused_characters'] as $k) {
            if (!is_array($esc[$k] ?? null)) {
                throw self::bad("escape_rules.$k must be a list");
            }
            foreach ($esc[$k] as $c) {
                if (!is_string($c) || strlen($c) !== 1 || ord($c) > 0x7f) {
                    throw self::bad("escape_rules.$k holds a value that is not one ASCII character");
                }
            }
        }
        if (strlen($esc['escape']) !== 1) {
            throw self::bad('escape_rules.escape must be one character');
        }
        // An inactive row may name a value that this driver does not
        // implement yet (team rule: keep unused rows switched off). The
        // driver never reads such a row, so only the active rows must hold
        // known values.
        $on = fn(array $rows): array => array_filter($rows, fn($r) => is_array($r) && ($r['is_active'] ?? false) === true);
        foreach ($on($doc['column_encodings']) as $r) {
            if (!in_array($r['encoding'] ?? null, ['latin9', 'utf-8', 'ascii', 'binary'], true)) {
                throw self::bad('column_encodings has the encoding ' . var_export($r['encoding'] ?? null, true)
                                . ' (known: latin9, utf-8, ascii, binary)');
            }
        }
        foreach ($on($doc['float_text_rules']) as $r) {
            if (!in_array($r['form'] ?? null, ['positional', 'shortest'], true)) {
                throw self::bad('float_text_rules has the form ' . var_export($r['form'] ?? null, true) . ' (known: positional, shortest)');
            }
        }
        foreach (array_merge($on($doc['type_rules']), $on($doc['text_rules'])) as $r) {
            if (!in_array($r['kind'] ?? null, $kinds, true)) {
                throw self::bad('a rule has the kind ' . var_export($r['kind'] ?? null, true) . ', not a value kind');
            }
        }
        // RULE KEYS DETAIL: the stats and template placeholders that
        // stats() gives, and a boolean ignore_case (as _check_rule_keys of
        // the Python reference).
        $stats = ['min_value', 'max_value', 'precision', 'scale', 'max_chars', 'max_bytes'];
        foreach ($on($doc['type_rules']) as $r) {
            if (!is_array($r['limits'] ?? null)) {
                throw self::bad('type_rules: a rule has no list of limits');
            }
            foreach ($r['limits'] as $lim) {
                if (!is_array($lim) || array_diff(array_keys($lim), ['stat', 'min', 'max']) !== []
                    || !in_array($lim['stat'] ?? null, $stats, true)) {
                    throw self::bad('type_rules: a limit has the stat ' . var_export(is_array($lim) ? ($lim['stat'] ?? null) : $lim, true)
                                    . ' or a key other than stat, min and max (known stats: ' . implode(', ', $stats) . ')');
                }
            }
            preg_match_all('/\{([^}]*)\}/', (string) ($r['template'] ?? ''), $m);
            foreach ($m[1] as $p) {
                if (!in_array($p, $stats, true)) {
                    throw self::bad("type_rules: the template {$r['template']} has the unknown placeholder {{$p}}");
                }
            }
        }
        foreach ($on($doc['value_refusals']) as $r) {
            if (!is_bool($r['ignore_case'] ?? null)) {
                throw self::bad('value_refusals.ignore_case must be true or false');
            }
        }
        foreach ($on($doc['text_rules']) as $r) {
            if ($r['kind'] === 'bytes') {
                throw self::bad('text_rules: the kind bytes cannot come from CSV text');
            }
        }
        foreach ($on($doc['using_options']) as $r) {
            if (preg_match_all('/\{([^}]*)\}/', (string) ($r['value'] ?? ''), $m)) {
                foreach ($m[1] as $p) {
                    if ($p !== 'maxerrors' && $p !== 'logdir') {
                        throw self::bad("using_options: the value of {$r['option']} has the unknown placeholder {{$p}}");
                    }
                }
            }
        }
    }

    /** True for an array with the keys 0, 1, 2, ... (array_is_list() of PHP 8.1). */
    private static function isList(array $a): bool
    {
        $i = 0;
        foreach ($a as $k => $_) {
            if ($k !== $i++) {
                return false;
            }
        }
        return true;
    }

    // ------------------------------------------------------------ rows of the file

    /** A bound "7.2" holds 7.2.1.11: it compares on as many numbers as it has. */
    private static function inRange(array $row, array $version): bool
    {
        foreach (['min_nps' => 1, 'max_nps' => -1] as $key => $dir) {
            $b = $row[$key] ?? null;
            if ($b === null) {
                continue;
            }
            $bound = array_map('intval', explode('.', (string) $b));
            $cmp = array_slice($version, 0, count($bound)) <=> $bound;
            if ($cmp * $dir < 0) {
                return false;
            }
        }
        return true;
    }

    /** The active rows in the version range, in rule_order. */
    private static function active(array $rows, array $version): array
    {
        $out = array_values(array_filter($rows, fn($r) => ($r['is_active'] ?? false) === true && self::inRange($r, $version)));
        usort($out, fn($a, $b) => ($a['rule_order'] ?? 0) <=> ($b['rule_order'] ?? 0));
        return $out;
    }

    /** @param array<string, string> $values */
    private static function statement(array $doc, string $key, array $version, array $values): string
    {
        foreach (self::active($doc['statements'], $version) as $row) {
            if (($row['key'] ?? null) === $key) {
                return (string) preg_replace_callback('/\{([a-z_]+)\}/', function (array $m) use ($values, $key) {
                    if (!array_key_exists($m[1], $values)) {
                        throw self::bad("statement '$key': unknown placeholder {{$m[1]}}");
                    }
                    return $values[$m[1]];
                }, $row['sql']);
            }
        }
        throw self::bad("no active statement '$key' for NPS " . implode('.', $version));
    }

    /** A PCRE of a pattern of the file: '.' matches every character, '$' only at the end. */
    public static function pcre(string $pattern, bool $ignoreCase = false): string
    {
        return '~' . str_replace('~', '\~', $pattern) . '~sDu' . ($ignoreCase ? 'i' : '');
    }

    private static function firstMatch(array $rows, array $version, string $field, string $text, string $what): array
    {
        foreach (self::active($rows, $version) as $row) {
            if (preg_match(self::pcre($row[$field]), $text)) {
                return $row;
            }
        }
        throw self::bad("no active $what row for " . var_export($text, true));
    }

    // ------------------------------------------------------------ names

    /**
     * The load uses the catalog fold (SmartWire::foldName()) as its ONLY
     * parser of a name. Before the fold, and before any statement, it
     * refuses four inputs as a programming error (contract 7.2 rule 5 and
     * the review of PR #1118): an empty quoted name (""), a plain name with
     * a double quote inside (a"b), a quoted name that is not complete (a
     * lone quote), and a plain name with a '.' (sales.orders: the load
     * would make a table named SALES.ORDERS; quote the name or give the
     * schema). A quoted "a.b" stays allowed. Blanks around a plain name are
     * not part of it (NAME TRIM, the same trim as the fold).
     */
    public static function checkLoadName(string $what, $name): string
    {
        if (!is_string($name) || $name === '' || strpos($name, "\0") !== false) {
            throw new \InvalidArgumentException("$what must be a non-empty name with no NUL character");
        }
        $name = SmartWireCatalog::trimName($name);
        if ($name === '') {
            throw new \InvalidArgumentException("$what must be a non-empty name, not only blanks");
        }
        if ($name[0] === '"') {
            $inner = strlen($name) >= 2 && substr($name, -1) === '"' ? substr($name, 1, -1) : null;
            if ($inner === null || strpos(str_replace('""', '', $inner), '"') !== false) {
                throw new \InvalidArgumentException("$what $name: a quoted name must start and end with a double quote, "
                    . 'with "" for a double quote inside');
            }
            if ($inner === '') {
                throw new \InvalidArgumentException("$what $name: a quoted name must not be empty");
            }
        } elseif (strpos($name, '"') !== false) {
            throw new \InvalidArgumentException("$what $name: a plain name must not hold a double quote; write the "
                . 'name in double quotes, with "" for a double quote inside');
        } elseif (strpos($name, '.') !== false) {
            throw new \InvalidArgumentException("$what $name: a plain name must not hold a '.'; give the schema in the "
                . 'schema argument, or write the name in double quotes');
        }
        return $name;
    }

    private static function ident(string $name): string
    {
        return '"' . str_replace('"', '""', $name) . '"';
    }

    private static function literal(string $text): string
    {
        return "'" . str_replace("'", "''", $text) . "'";
    }

    /**
     * [[name, TYPE or null], ...] from the given columns (names, or [name,
     * type] pairs), or null.
     * @return list<array{0: string, 1: ?string}>|null
     */
    private static function parseColumns(?array $columns, string $label): ?array
    {
        if ($columns === null) {
            return null;
        }
        if ($columns === [] || !self::isList($columns)) {
            throw new \InvalidArgumentException("$label: columns must be a non-empty list of names or [name, type] pairs");
        }
        $out = [];
        foreach ($columns as $item) {
            if (is_string($item)) {
                $out[] = [$item, null];
                continue;
            }
            if (!is_array($item) || count($item) !== 2 || !self::isList($item) || !is_string($item[0])
                || !($item[1] === null || is_string($item[1]))) {
                throw new \InvalidArgumentException("$label: columns holds an item that is not a name or a [name, type] pair");
            }
            $type = $item[1];
            if ($type !== null) {
                $type = trim((string) preg_replace('/\s+/', ' ', $type));
                if (!preg_match(self::SQL_TYPE_RE, $type)) {
                    throw new \InvalidArgumentException("$label: columns: '$type' is not a column type such as INTEGER, "
                        . 'NUMERIC(12,2) or NVARCHAR(40)');
                }
                $type = strtoupper($type);
            }
            $out[] = [$item[0], $type];
        }
        return $out;
    }

    // ------------------------------------------------------------ value kinds

    /**
     * The kind of a PHP value (bulk-load.json value_kinds), or null for
     * null. The only list of types in this class.
     * @throws \InvalidArgumentException for a value of another type
     */
    public static function valueKind($value): ?string
    {
        if ($value === null) {
            return null;
        }
        if (is_bool($value)) {
            return 'boolean';
        }
        if (is_int($value)) {
            return 'integer';
        }
        if (is_float($value)) {
            return 'float';
        }
        if (is_string($value)) {
            return 'text';
        }
        if ($value instanceof SmartWireValue) {
            return $value->kind();
        }
        if ($value instanceof \DateTimeInterface) {
            return 'timestamp';
        }
        throw new \InvalidArgumentException('a ' . get_debug_type($value) . ' value cannot load; give null, bool, int, '
            . 'float, string, a DateTimeInterface in UTC or a SmartWireValue');
    }

    /** The shortest digits of a finite float: [sign, digits, exponent of the first digit]. */
    private static function floatDigits(float $f): array
    {
        for ($d = 1; $d <= 17; $d++) {
            $e = sprintf('%.' . ($d - 1) . 'e', $f);
            if ((float) $e === $f) {
                break;
            }
        }
        preg_match('/^(-?)(\d)(?:\.(\d+))?e([+-]\d+)$/', $e, $m);
        $digits = rtrim($m[2] . ($m[3] ?? ''), '0');
        return [$m[1], $digits === '' ? '0' : $digits, (int) $m[4]];
    }

    /**
     * The text of a float. 'shortest': the shortest text that reads back as
     * the same float (an exponent is allowed; inf, -inf, nan). 'positional':
     * no exponent (the external-table reader refuses one in NUMERIC, #842).
     */
    public static function floatText(float $f, string $form): string
    {
        if (is_nan($f) || is_infinite($f)) {
            if ($form === 'positional') {
                throw new \DomainException('NaN or infinity cannot load into a NUMERIC column');
            }
            return is_nan($f) ? 'nan' : ($f > 0 ? 'inf' : '-inf');
        }
        if ($f == 0.0) {
            return fdiv(1.0, $f) < 0 ? '-0' : '0';
        }
        [$sign, $digits, $exp] = self::floatDigits($f);
        if ($form === 'shortest' && ($exp < -4 || $exp >= 16)) {
            return $sign . $digits[0] . (strlen($digits) > 1 ? '.' . substr($digits, 1) : '') . 'e' . ($exp < 0 ? '-' : '+')
                   . str_pad((string) abs($exp), 2, '0', STR_PAD_LEFT);
        }
        if ($exp < 0) {
            return $sign . '0.' . str_repeat('0', -$exp - 1) . $digits;
        }
        $int = str_pad(substr($digits, 0, $exp + 1), $exp + 1, '0');
        $frac = substr($digits, $exp + 1);
        return $sign . $int . ($frac !== '' ? '.' . $frac : '');
    }

    /**
     * The text of a PHP value of a kind, or the bytes for the kind bytes.
     * @throws \DomainException why the value cannot load (no value in the text)
     */
    private static function phpText($value, string $kind, string $floatForm): string
    {
        switch ($kind) {
            case 'boolean':
                return $value ? '1' : '0';
            case 'integer':
                return (string) $value;
            case 'float':
                return self::floatText($value, $floatForm);
            case 'timestamp':
                /** @var \DateTimeInterface $value */
                $zone = $value->getTimezone();
                $name = $zone === false ? '' : $zone->getName();
                if ($value->getOffset() !== 0 || !in_array(strtoupper($name), ['UTC', 'Z', '+00:00', 'ETC/UTC', 'GMT', 'ETC/GMT'], true)) {
                    throw new \DomainException('a DateTimeInterface with a time zone other than UTC: NPS TIMESTAMP has no time zone, '
                        . 'so the load takes only UTC (->setTimezone(new DateTimeZone(\'UTC\'))); for a DATE or TIME '
                        . 'value use SmartWireValue::date() or ::time()');
                }
                $us = (int) $value->format('u');
                return $value->format('Y-m-d H:i:s') . ($us !== 0 ? '.' . $value->format('u') : '');
            case 'text':
                return $value;
            default:                                  // SmartWireValue: bytes, decimal, date, time
                return $value->text();
        }
    }

    /** The characters of a UTF-8 text (code points). */
    private static function chars(string $s): int
    {
        return strlen($s) - (int) preg_match_all('/[\x80-\xbf]/', $s);
    }

    // ------------------------------------------------------------ CSV kinds

    /**
     * load_csv: after a text_rules pattern matches, the value must also
     * convert to its kind; otherwise the next rule is tried ("2024-13-45"
     * stays text).
     */
    private static function converts(string $kind, string $t): bool
    {
        switch ($kind) {
            case 'integer':
            case 'decimal':
                return (bool) preg_match('/\A[+-]?[0-9]+(\.[0-9]+)?\z/', $t);
            case 'float':
                return is_numeric($t);
            case 'boolean':
                return $t === '1' || $t === '0';
            case 'date':
                return (bool) preg_match('/\A([0-9]{4})-([0-9]{2})-([0-9]{2})\z/', $t, $m)
                       && (int) $m[1] >= 1 && checkdate((int) $m[2], (int) $m[3], (int) $m[1]);
            case 'timestamp':
                return (bool) preg_match('/\A([0-9]{4}-[0-9]{2}-[0-9]{2}) ([0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,6})?)\z/', $t, $m)
                       && self::converts('date', $m[1]) && self::converts('time', $m[2]);
            case 'time':
                return (bool) preg_match('/\A([0-9]{2}):([0-9]{2}):([0-9]{2})(\.[0-9]{1,6})?\z/', $t, $m)
                       && (int) $m[1] <= 23 && (int) $m[2] <= 59 && (int) $m[3] <= 59;
            default:
                return true;
        }
    }

    /** @return list<array{0: string, 1: string}> [[pcre, kind], ...] */
    private static function textRules(array $doc, array $version): array
    {
        $out = [];
        foreach (self::active($doc['text_rules'], $version) as $r) {
            $out[] = [self::pcre($r['pattern']), $r['kind']];
        }
        return $out;
    }

    private static function csvKind(array $rules, string $text): string
    {
        foreach ($rules as [$re, $kind]) {
            if (preg_match($re, $text) && self::converts($kind, $text)) {
                return $kind;
            }
        }
        throw self::bad('text_rules: no rule reads a value of ' . self::chars($text) . ' characters');
    }

    // ------------------------------------------------------------ columns

    /** One loaded column: name, SQL type, write rules, and the statistics of a new column. */
    private static function newCol(string $name, ?string $type): array
    {
        return ['name' => $name, 'key' => $name, 'type' => $type, 'kinds' => [], 'min' => null, 'max' => null,
                'int_digits' => 0, 'scale' => 0, 'max_chars' => 0, 'max_bytes' => 0,
                'encoding' => null, 'float_form' => null, 'refusals' => []];
    }

    /** Compare two integer texts (canonical: no leading zero, an optional '-'). */
    private static function cmpInt(string $a, string $b): int
    {
        $na = $a[0] === '-';
        $nb = $b[0] === '-';
        if ($na !== $nb) {
            return $na ? -1 : 1;
        }
        $x = ltrim($a, '-');
        $y = ltrim($b, '-');
        $c = strlen($x) <=> strlen($y) ?: strcmp($x, $y) <=> 0;
        return $na ? -$c : $c;
    }

    /** Collect the kind and the statistics of one value (pass 1). $text: the integer/decimal text, or the CSV text. */
    private static function observe(array &$col, string $kind, $value, ?string $csvText = null): void
    {
        $col['kinds'][$kind] = true;
        if ($csvText !== null) {
            // load_csv: a conflict of kinds makes the column text, so the
            // length of every value counts.
            $col['max_chars'] = max($col['max_chars'], self::chars($csvText));
        }
        switch ($kind) {
            case 'integer':
                $t = (string) $value;
                $t = ltrim($t, '+');
                $neg = $t[0] === '-';
                $t = ($neg ? '-' : '') . (ltrim(ltrim($t, '-'), '0') ?: '0');
                if ($t === '-0') {
                    $t = '0';
                }
                $col['min'] = $col['min'] === null || self::cmpInt($t, $col['min']) < 0 ? $t : $col['min'];
                $col['max'] = $col['max'] === null || self::cmpInt($t, $col['max']) > 0 ? $t : $col['max'];
                $col['int_digits'] = max($col['int_digits'], strlen(ltrim($t, '-')));
                break;
            case 'decimal':
                $t = ltrim(ltrim((string) $value, '+'), '-');
                [$whole, $frac] = array_pad(explode('.', $t, 2), 2, '');
                $col['int_digits'] = max($col['int_digits'], strlen(ltrim($whole, '0')));
                $col['scale'] = max($col['scale'], strlen($frac));
                break;
            case 'text':
                $col['max_chars'] = max($col['max_chars'], self::chars($value));
                break;
            case 'bytes':
                $col['max_bytes'] = max($col['max_bytes'], strlen($value));
                break;
        }
    }

    private static function stats(array $col): array
    {
        return ['min_value' => $col['min'], 'max_value' => $col['max'],
                'precision' => (string) max(1, $col['int_digits'] + $col['scale']), 'scale' => (string) $col['scale'],
                'max_chars' => (string) max(1, $col['max_chars']), 'max_bytes' => (string) max(1, $col['max_bytes'])];
    }

    private static function mergeKind(array $doc, array $version, array $col, ?string $conflictKind, string $label): string
    {
        $kinds = array_keys($col['kinds']);
        sort($kinds, SORT_STRING);
        if ($kinds === []) {
            return $doc['null_kind'];
        }
        $kind = $kinds[0];
        foreach (array_slice($kinds, 1) as $other) {
            $merged = null;
            foreach (self::active($doc['kind_merge'], $version) as $row) {
                $pair = $row['kinds'];
                sort($pair, SORT_STRING);
                $want = [$kind, $other];
                sort($want, SORT_STRING);
                if ($pair === $want) {
                    $merged = $row['result'];
                    break;
                }
            }
            if ($merged === null) {
                if ($conflictKind === null) {
                    throw new \InvalidArgumentException("$label: column {$col['name']} holds $kind and $other values; "
                        . 'give its type in columns');
                }
                return $conflictKind;
            }
            $kind = $merged;
        }
        return $kind;
    }

    private static function typeFor(array $doc, array $version, array $col, string $kind, string $label): string
    {
        $stats = self::stats($col);
        foreach (self::active($doc['type_rules'], $version) as $row) {
            if ($row['kind'] !== $kind) {
                continue;
            }
            $ok = true;
            foreach ($row['limits'] as $lim) {
                $v = $stats[$lim['stat']] ?? null;
                if ($v === null || (isset($lim['min']) && self::cmpInt($v, (string) $lim['min']) < 0)
                    || (isset($lim['max']) && self::cmpInt($v, (string) $lim['max']) > 0)) {
                    $ok = false;
                    break;
                }
            }
            if ($ok) {
                return (string) preg_replace_callback('/\{([a-z_]+)\}/', fn($m) => (string) $stats[$m[1]], $row['template']);
            }
        }
        // TYPE-RULE MESSAGE: min_value and max_value are field values, so
        // the message never shows them (LOG PRIVACY). It shows only the
        // sizes and names the limit that failed.
        $shown = [];
        foreach (['precision', 'scale', 'max_chars', 'max_bytes'] as $k) {
            $shown[] = "$k=" . ($stats[$k] ?? 'None');
        }
        $failed = [];
        foreach (self::active($doc['type_rules'], $version) as $row) {
            if ($row['kind'] !== $kind) {
                continue;
            }
            foreach ($row['limits'] as $lim) {
                $v = $stats[$lim['stat']] ?? null;
                if ($v === null || (isset($lim['min']) && self::cmpInt($v, (string) $lim['min']) < 0)
                    || (isset($lim['max']) && self::cmpInt($v, (string) $lim['max']) > 0)) {
                    $failed[$lim['stat']] = true;
                }
            }
        }
        if ($failed !== []) {
            $shown[] = 'failed limit: ' . implode(', ', array_keys($failed));
        }
        throw self::bad("$label: no type rule fits the $kind values of column {$col['name']} (" . implode(', ', $shown)
                        . '); give its type in columns');
    }

    /** The write rules of the column type (column_encodings, float_text_rules, value_refusals). */
    private static function bindRules(array &$col, array $doc, array $version): void
    {
        $t = strtoupper($col['type']);
        $col['encoding'] = self::firstMatch($doc['column_encodings'], $version, 'format_type_pattern', $t, 'column_encodings')['encoding'];
        $col['float_form'] = self::firstMatch($doc['float_text_rules'], $version, 'format_type_pattern', $t, 'float_text_rules')['form'];
        $col['refusals'] = [];
        foreach (self::active($doc['value_refusals'], $version) as $r) {
            if (preg_match(self::pcre($r['format_type_pattern']), $t)) {
                $col['refusals'][] = [self::pcre($r['text_pattern'], ($r['ignore_case'] ?? false) === true), $r['reason']];
            }
        }
    }

    // ------------------------------------------------------------ the writer

    /** The LATIN9 bytes of a UTF-8 text, or null when a character has no LATIN9 byte. */
    /** The code point of one UTF-8 character. */
    private static function codePoint(string $c): int
    {
        if (strlen($c) === 1) {
            return ord($c);
        }
        $cp = ord($c[0]) & (0xff >> (strlen($c) + 1));
        for ($k = 1; $k < strlen($c); $k++) {
            $cp = ($cp << 6) | (ord($c[$k]) & 0x3f);
        }
        return $cp;
    }

    /** The 1-based character position of the byte offset $at of valid UTF-8 text. */
    private static function charPos(string $text, int $at): int
    {
        return preg_match_all('/[^\x80-\xbf]/', substr($text, 0, $at)) + 1;
    }

    private static function latin9(string $s): string
    {
        if (!preg_match('/[\x80-\xff]/', $s)) {
            return $s;
        }
        static $map = null;
        if ($map === null) {
            $map = [];
            for ($b = 0x80; $b <= 0xff; $b++) {
                $map[self::utf8($b)] = chr($b);
            }
            foreach ([0xa4 => 0x20ac, 0xa6 => 0x160, 0xa8 => 0x161, 0xb4 => 0x17d, 0xb8 => 0x17e,
                      0xbc => 0x152, 0xbd => 0x153, 0xbe => 0x178] as $b => $cp) {
                unset($map[self::utf8($b)]);
                $map[self::utf8($cp)] = chr($b);
            }
        }
        $chars = preg_split('//u', $s, -1, PREG_SPLIT_NO_EMPTY);
        $out = '';
        foreach ($chars as $pos => $c) {
            if (strlen($c) === 1) {
                $out .= $c;
            } elseif (isset($map[$c])) {
                $out .= $map[$c];
            } else {
                throw new \DomainException(sprintf('LATIN9 cannot hold the character U+%04X at character %d of the value',
                                                   self::codePoint($c), $pos + 1));
            }
        }
        return $out;
    }

    /** The UTF-8 bytes of a code point below U+10000. */
    private static function utf8(int $cp): string
    {
        if ($cp < 0x80) {
            return chr($cp);
        }
        if ($cp < 0x800) {
            return chr(0xc0 | ($cp >> 6)) . chr(0x80 | ($cp & 0x3f));
        }
        return chr(0xe0 | ($cp >> 12)) . chr(0x80 | (($cp >> 6) & 0x3f)) . chr(0x80 | ($cp & 0x3f));
    }

    /** The escape rules as a writer: [null bytes, delimiter, record end, escape map, refused characters]. */
    private static function writer(array $rules): array
    {
        $map = [];
        foreach ($rules['escaped_characters'] as $c) {
            $map[$c] = $rules['escape'] . $c;
        }
        return ['null' => $rules['null_marker'], 'delim' => $rules['delimiter'], 'end' => $rules['record_end'],
                'map' => $map, 'refused' => $rules['refused_characters']];
    }

    /**
     * The bytes of one field. $value is null or the text form (bytes for a
     * binary column). $isBytes says that the value came as bytes.
     * @throws \DomainException why the value cannot load; the text names no value
     */
    private static function field(array $w, array $col, ?string $value, bool $isBytes): string
    {
        if ($value === null) {
            return $w['null'];
        }
        if ($col['encoding'] === 'binary') {
            if (!$isBytes) {
                throw new \DomainException("the column type {$col['type']} takes bytes (SmartWireValue::bytes()), not text");
            }
            foreach ($w['refused'] as $c) {
                if (strpos($value, $c) !== false) {
                    throw new \DomainException(sprintf('the byte 0x%02x cannot load (the server refuses it)', ord($c)));
                }
            }
            return strtr($value, $w['map']);
        }
        if ($isBytes) {
            throw new \DomainException("bytes cannot load into the column type {$col['type']}");
        }
        if (!preg_match('//u', $value)) {
            throw new \DomainException('the text is not valid UTF-8');
        }
        foreach ($w['refused'] as $c) {
            if (($at = strpos($value, $c)) !== false) {
                throw new \DomainException(sprintf('the character U+%04X at character %d cannot load (the server refuses it)',
                                                   ord($c), self::charPos($value, $at)));
            }
        }
        foreach ($col['refusals'] as [$re, $reason]) {
            if (preg_match($re, $value)) {
                throw new \DomainException("the value cannot load into {$col['type']}: $reason");
            }
        }
        $text = strtr($value, $w['map']);
        switch ($col['encoding']) {
            case 'utf-8':
                return $text;
            case 'latin9':
                // Never replace a character. The error names the character
                // (U+XXXX) and its position, no other part of the value.
                return self::latin9($text);
            case 'ascii':
                if (preg_match('/[\x80-\xff]/', $text, $m, PREG_OFFSET_CAPTURE)) {
                    $at = $m[0][1];
                    preg_match('/\G./su', $text, $c, 0, $at);
                    throw new \DomainException(sprintf('the column type %s takes ASCII text; the character U+%04X at '
                        . 'character %d is not ASCII', $col['type'], self::codePoint($c[0]), self::charPos($text, $at)));
                }
                return $text;
        }
        throw self::bad("unknown column encoding '{$col['encoding']}'");
    }

    // ------------------------------------------------------------ CSV reader

    /**
     * The physical lines of a file with their line end (CR LF, LF or CR),
     * read in blocks, so the memory stays flat.
     * @param resource $h
     */
    private static function physicalLines($h, string $label): \Generator
    {
        $pending = '';
        while (!feof($h)) {
            $chunk = fread($h, 1 << 20);
            if ($chunk === false) {
                throw new SmartWireException("$label: the CSV file cannot be read");
            }
            $pending .= $chunk;
            $len = strlen($pending);
            $start = 0;
            while (true) {
                $p = $start + strcspn($pending, "\r\n", $start);
                if ($p >= $len) {
                    break;
                }
                if ($pending[$p] === "\r") {
                    if ($p + 1 >= $len && !feof($h)) {
                        break;                        // CR at the end of a block: LF may follow
                    }
                    $end = ($p + 1 < $len && $pending[$p + 1] === "\n") ? $p + 2 : $p + 1;
                } else {
                    $end = $p + 1;
                }
                yield substr($pending, $start, $end - $start);
                $start = $end;
            }
            $pending = (string) substr($pending, $start);
        }
        if ($pending !== '') {
            yield $pending;
        }
    }

    /**
     * The records of a CSV file (csv_rules of bulk-load.json):
     * [line of the record start, [field, ...]]. A field is null for an
     * unquoted empty field and '' for a quoted empty field ("").
     */
    public static function csvRecords(string $path, string $delim, ?string $quote, array $rules, string $label): \Generator
    {
        $h = @fopen($path, 'rb');
        if ($h === false) {
            $err = error_get_last();
            throw new SmartWireException("$label: cannot open the CSV file $path: " . ($err['message'] ?? 'unknown error'));
        }
        try {
            $START = 0; $UNQUOTED = 1; $QUOTED = 2; $AFTER = 3;
            $fields = [];
            $buf = '';
            $state = $START;
            $wasQuoted = false;
            $recLine = 0;
            $lineNo = 0;
            $dl = strlen($delim);
            $ql = $quote === null ? 0 : strlen($quote);
            foreach (self::physicalLines($h, $label) as $line) {
                $lineNo++;
                if ($lineNo === 1 && $rules['strip_bom'] && strncmp($line, "\xEF\xBB\xBF", 3) === 0) {
                    $line = (string) substr($line, 3);
                }
                if (!preg_match('//u', $line)) {
                    throw new SmartWireException("$label: line $lineNo of the CSV file is not UTF-8", '22021');
                }
                if ($state === $START && $fields === []) {
                    $recLine = $lineNo;
                    if ($rules['skip_empty_lines'] && ($line === "\n" || $line === "\r" || $line === "\r\n" || $line === '')) {
                        continue;
                    }
                    if ($quote === null || strpos($line, $quote) === false) {
                        // The fast path: a record on one line with no quote.
                        $body = rtrim($line, "\r\n");
                        yield [$recLine, array_map(fn($f) => $f === '' ? null : $f, explode($delim, $body))];
                        continue;
                    }
                }
                $n = strlen($line);
                $i = 0;
                while ($i < $n) {
                    if ($state === $QUOTED) {
                        $k = strpos($line, $quote, $i);
                        if ($k === false) {
                            $buf .= substr($line, $i);
                            break;
                        }
                        $buf .= substr($line, $i, $k - $i);
                        $i = $k + $ql;
                        $state = $AFTER;
                        continue;
                    }
                    if ($state === $AFTER && substr_compare($line, $quote, $i, $ql) === 0) {
                        $buf .= $quote;                       // "" inside a quoted field
                        $i += $ql;
                        $state = $QUOTED;
                        continue;
                    }
                    $c = $line[$i];
                    $isDelim = substr_compare($line, $delim, $i, $dl) === 0;
                    if ($isDelim || $c === "\r" || $c === "\n") {
                        $fields[] = ($buf !== '' || $wasQuoted) ? $buf : null;
                        $buf = '';
                        $wasQuoted = false;
                        $state = $START;
                        if ($isDelim) {
                            $i += $dl;
                            continue;
                        }
                        yield [$recLine, $fields];
                        $fields = [];
                        $i += ($c === "\r" && $i + 1 < $n && $line[$i + 1] === "\n") ? 2 : 1;
                        $recLine = $lineNo + 1;
                        continue;
                    }
                    if ($state === $AFTER) {
                        throw new \InvalidArgumentException("$label: line $lineNo: a character other than the delimiter or "
                            . 'a line end follows a closing quote');
                    }
                    if ($state === $START && $quote !== null && substr_compare($line, $quote, $i, $ql) === 0) {
                        $state = $QUOTED;
                        $wasQuoted = true;
                        $i += $ql;
                        continue;
                    }
                    // Unquoted data up to the next delimiter or line end (a
                    // quote inside an unquoted field is data).
                    $state = $UNQUOTED;
                    $k = $i + 1 + strcspn($line, "\r\n" . $delim[0], $i + 1);
                    $buf .= substr($line, $i, $k - $i);
                    $i = $k;
                }
            }
            if ($state === $QUOTED) {
                throw new \InvalidArgumentException("$label: the quoted field that starts on line $recLine has no closing quote");
            }
            if ($buf !== '' || $fields !== [] || $wasQuoted) {
                $fields[] = ($buf !== '' || $wasQuoted) ? $buf : null;
                yield [$recLine, $fields];
            }
        } finally {
            fclose($h);
        }
    }

    // ------------------------------------------------------------ the load

    private static function checkCommon(string $label, string $table, ?string $schema, string $create, int $maxErrors): void
    {
        if (!in_array($create, self::CREATE_VALUES, true)) {
            throw new \InvalidArgumentException("$label: create must be 'if_missing' or 'never' (got " . var_export($create, true) . ')');
        }
        if ($maxErrors < 0) {
            throw new \InvalidArgumentException("$label: max_errors must be 0 or more (got $maxErrors)");
        }
    }

    /** Strip a \\?\ verbatim prefix (Windows): it must never reach SQL text or a containment check. */
    private static function noVerbatim(string $p): string
    {
        return strncmp($p, '\\\\?\\', 4) === 0 ? substr($p, 4) : $p;
    }

    /**
     * Load rows from memory (SmartWire::loadRows()).
     * @param iterable<array<int|string, mixed>> $rows
     */
    public static function rows(SmartWire $nz, ?string $localDataDir, string $table, iterable $rows, ?array $columns,
                                ?string $schema, string $create, int $maxErrors): SmartWireLoadResult
    {
        $label = 'loadRows';
        self::checkCommon($label, $table, $schema, $create, $maxErrors);
        $given = self::parseColumns($columns, $label);
        if (!is_array($rows)) {
            $rows = iterator_to_array($rows, false);
        }
        $rows = array_values($rows);
        $mapping = $rows !== [] && is_array($rows[0]) && $rows[0] !== [] && !self::isList($rows[0]);
        $names = null;
        if ($mapping && $given === null) {
            $names = [];
            foreach (array_keys($rows[0]) as $k) {
                if (!is_string($k)) {
                    throw new \InvalidArgumentException("$label: row 1 mixes names and positions as keys");
                }
                $names[] = $k;
            }
        }
        $valuesOf = function (int $k, $row, array $cols) use ($mapping, $label): array {
            if (!is_array($row)) {
                throw new \InvalidArgumentException("$label: row $k is not an array");
            }
            if ($mapping) {
                $keys = array_keys($row);
                $want = array_column($cols, 'key');
                $a = array_map('strval', $keys);
                $b = $want;
                sort($a, SORT_STRING);
                sort($b, SORT_STRING);
                if ($a !== $b) {
                    // An extra key would be a value that the load drops.
                    throw new \InvalidArgumentException("$label: row $k has the keys " . implode(', ', $a)
                        . ', and the loaded columns are ' . implode(', ', $want));
                }
                $out = [];
                foreach ($want as $key) {
                    $out[] = $row[$key];
                }
                return $out;
            }
            if (!self::isList($row)) {
                throw new \InvalidArgumentException("$label: row $k is not a list like row 1");
            }
            if (count($row) !== count($cols)) {
                throw new \InvalidArgumentException("$label: row $k has " . count($row) . ' values, and ' . count($cols)
                    . ' columns are loaded');
            }
            return $row;
        };
        $kindOf = function (int $k, array $col, $value) use ($label): ?string {
            try {
                return self::valueKind($value);
            } catch (\InvalidArgumentException $e) {
                throw new \InvalidArgumentException("$label: row $k, column {$col['name']}: " . $e->getMessage());
            }
        };
        $pass1 = function (array &$cols) use ($rows, $valuesOf, $kindOf): int {
            foreach ($rows as $i => $row) {
                foreach ($valuesOf($i + 1, $row, $cols) as $c => $v) {
                    $kind = $kindOf($i + 1, $cols[$c], $v);
                    if ($kind !== null) {
                        self::observe($cols[$c], $kind, $v instanceof SmartWireValue ? $v->text() : $v);
                    }
                }
            }
            return count($rows);
        };
        $pass2 = function (array $cols, array $w, $out) use ($rows, $valuesOf, $kindOf, $label): int {
            $n = 0;
            foreach ($rows as $i => $row) {
                $fields = [];
                foreach ($valuesOf($i + 1, $row, $cols) as $c => $v) {
                    $col = $cols[$c];
                    $kind = $kindOf($i + 1, $col, $v);
                    try {
                        $text = $kind === null ? null : self::phpText($v, $kind, $col['float_form']);
                        $fields[] = self::field($w, $col, $text, $kind === 'bytes');
                    } catch (\DomainException $e) {
                        throw new SmartWireLoadException("$label: row " . ($i + 1) . ", column {$col['name']}: "
                            . $e->getMessage() . '; nothing was sent', '22000', [], 0);
                    }
                }
                self::write($out, implode($w['delim'], $fields) . $w['end'], $label);
                $n++;
            }
            return $n;
        };
        return self::load($nz, $localDataDir, $label, $table, $schema, $create, $maxErrors, $given, $names,
                          $pass1, $pass2, null, null);
    }

    /** Load a CSV file (SmartWire::loadCsv()). */
    public static function csv(SmartWire $nz, ?string $localDataDir, string $table, string $path, bool $header,
                               string $delimiter, ?string $quote, ?array $columns, ?string $schema, string $create,
                               int $maxErrors): SmartWireLoadResult
    {
        $label = 'loadCsv';
        self::checkCommon($label, $table, $schema, $create, $maxErrors);
        $given = self::parseColumns($columns, $label);
        foreach (['delimiter' => $delimiter, 'quote' => $quote] as $what => $ch) {
            if ($ch === null && $what === 'quote') {
                continue;
            }
            if (!preg_match('/\A[^\r\n]\z/u', (string) $ch)) {
                throw new \InvalidArgumentException("$label: $what must be one character, not CR or LF");
            }
        }
        if ($quote === $delimiter) {
            throw new \InvalidArgumentException("$label: the quote and the delimiter must differ");
        }
        $doc = self::document();
        $rules = $doc['csv_rules'];
        $records = function () use ($path, $delimiter, $quote, $rules, $label, $header): \Generator {
            $it = self::csvRecords($path, $delimiter, $quote, $rules, $label);
            if ($header) {
                if (!$it->valid()) {
                    throw new \InvalidArgumentException("$label: the CSV file $path has no header line");
                }
                $it->next();
            }
            yield from $it;
        };
        $names = null;
        if ($header) {
            $it = self::csvRecords($path, $delimiter, $quote, $rules, $label);
            if (!$it->valid()) {
                throw new \InvalidArgumentException("$label: the CSV file $path has no header line");
            }
            [$hl, $first] = $it->current();
            unset($it);
            if ($given === null) {
                foreach ($first as $f) {
                    if ($f === null || $f === '') {
                        throw new \InvalidArgumentException("$label: the header on line $hl has an empty name");
                    }
                }
                $names = $first;
            }
        }
        $lineOf = new SmartWireCsvLineMap();
        $checked = function (int $line, array $fields, array $cols) use ($label): array {
            if (count($fields) !== count($cols)) {
                throw new \InvalidArgumentException("$label: line $line has " . count($fields) . ' fields, and '
                    . count($cols) . ' columns are loaded');
            }
            return $fields;
        };
        $pass1 = function (array &$cols) use ($records, $checked, $doc, $nz): int {
            $tr = self::textRules($doc, $nz->npsVersion());
            $n = 0;
            foreach ($records() as [$line, $fields]) {
                $n++;
                foreach ($checked($line, $fields, $cols) as $c => $text) {
                    if ($text !== null) {
                        self::observe($cols[$c], self::csvKind($tr, $text), $text, $text);
                    }
                }
            }
            return $n;
        };
        $pass2 = function (array $cols, array $w, $out) use ($records, $checked, $label, $lineOf): int {
            $lineOf->clear();
            $n = 0;
            foreach ($records() as [$line, $fields]) {
                $row = [];
                foreach ($checked($line, $fields, $cols) as $c => $text) {
                    try {
                        $row[] = self::field($w, $cols[$c], $text, false);
                    } catch (\DomainException $e) {
                        throw new SmartWireLoadException("$label: row " . ($n + 1) . " (line $line), column {$cols[$c]['name']}: "
                            . $e->getMessage() . '; nothing was sent', '22000', [], 0);
                    }
                }
                self::write($out, implode($w['delim'], $row) . $w['end'], $label);
                $lineOf->add($line);
                $n++;
            }
            return $n;
        };
        return self::load($nz, $localDataDir, $label, $table, $schema, $create, $maxErrors, $given, $names,
                          $pass1, $pass2, $rules['conflict_kind'], $lineOf);
    }

    /** @param resource $out */
    private static function write($out, string $bytes, string $label): void
    {
        if (fwrite($out, $bytes) !== strlen($bytes)) {
            throw new SmartWireException("$label: the write of the temporary data file failed (disk full?)");
        }
    }

    /**
     * The common load. $pass1(&$cols) collects the statistics of every
     * value and gives the row count; $pass2($cols, $writer, $out) writes the
     * records and gives the count.
     */
    private static function load(SmartWire $nz, ?string $localDataDir, string $label, string $table, ?string $schema,
                                 string $create, int $maxErrors, ?array $given, ?array $names, \Closure $pass1,
                                 \Closure $pass2, ?string $conflictKind, ?SmartWireCsvLineMap $lineOf): SmartWireLoadResult
    {
        $doc = self::document();
        // Every name is checked before any statement of the load: the four
        // refusals first, then the ONE fold of the catalog.
        $table = self::checkLoadName('table', $table);
        if ($schema !== null) {
            $schema = self::checkLoadName('schema', $schema);
        }
        $raw = $given !== null ? array_column($given, 0) : ($names ?? []);
        foreach ($raw as $n) {
            self::checkLoadName('a column name', $n);
        }
        $version = $nz->npsVersion();
        $table = $nz->foldName($table);
        if ($schema !== null) {
            $schema = $nz->foldName($schema);
        }
        // Two names that are one column never reach the server (review of
        // PR #1110, N3): the CSV header a,a or a and A, two mapping keys,
        // two given columns. Checked before any temporary file or statement.
        $givenBy = [];
        $resolve = function (string $n) use ($nz, &$givenBy, $label): string {
            $r = $nz->foldName($n);
            if (array_key_exists($r, $givenBy)) {
                throw new \InvalidArgumentException("$label: the column names {$givenBy[$r]} and $n are the same name "
                    . self::ident($r));
            }
            $givenBy[$r] = $n;
            return $r;
        };
        if ($given !== null) {
            foreach ($given as $i => [$n, $t]) {
                $given[$i] = [$resolve($n), $t];
            }
        } elseif ($names !== null) {
            $names = array_map($resolve, $names);
        }
        if ($schema === null) {
            $rows = $nz->queryResult(self::statement($doc, 'current_schema', $version, []))->getValues();
            $s = $rows[0][0] ?? null;
            if (!is_string($s) || $s === '') {
                throw new SmartWireException("$label: the server gave no current schema");
            }
            $schema = $s;
        }
        $existing = null;
        try {
            $crow = $nz->catalogQuery('columns', ['schema' => $schema, 'relation' => $table]);
            $kind = $crow[0]['relation_type'] ?? null;
            if (!in_array($kind, $doc['target_relation_types'], true)) {
                throw new \InvalidArgumentException("$label: $schema.$table is a $kind, not a table");
            }
            $existing = [];
            foreach ($crow as $r) {
                $existing[(string) $r['attname']] = strtoupper((string) $r['format_type']);
            }
        } catch (SmartWireException $e) {
            if ($e->getSqlState() !== '42704') {
                throw $e;
            }
        }
        if ($existing === null && $create === 'never') {
            throw new SmartWireException("$label: the table $schema.$table does not exist and create is 'never'", '42704');
        }
        // The columns in load order.
        $givenTypes = [];
        if ($given !== null) {
            $names = [];
            foreach ($given as [$n, $t]) {
                $names[] = $n;
                $givenTypes[$n] = $t;
            }
        }
        $cols = [];
        if ($existing !== null) {
            foreach ($names ?? array_keys($existing) as $n) {
                if (!array_key_exists($n, $existing)) {
                    throw new \InvalidArgumentException("$label: $schema.$table has no column $n (a plain name folds to "
                        . 'the case of the server; the columns are ' . implode(', ', array_keys($existing)) . ')');
                }
                // The type of the table decides, also when columns gives one.
                $cols[] = self::newCol($n, $existing[$n]);
            }
        } else {
            if ($names === null) {
                throw new \InvalidArgumentException("$label: $schema.$table does not exist, and the rows give no column "
                    . 'names: pass columns');
            }
            foreach ($names as $n) {
                $cols[] = self::newCol($n, $givenTypes[$n] ?? null);
            }
        }
        foreach ($cols as $i => $col) {
            $cols[$i]['key'] = $givenBy[$col['name']] ?? $col['name'];
        }
        $qualified = self::ident($schema) . '.' . self::ident($table);
        $createSql = null;
        if ($existing === null) {
            $untyped = array_filter($cols, fn($c) => $c['type'] === null);
            if ($untyped !== []) {
                // Every value of the file or of the rows, never a sample.
                $seen = $pass1($cols);
                foreach ($cols as $i => $col) {
                    if ($col['type'] !== null) {
                        continue;
                    }
                    if ($seen === 0) {
                        // Review of PR #1110 (N5): no row, so no rule can
                        // choose the type.
                        throw new \InvalidArgumentException("$label: the load has no row, so column {$col['name']} has no "
                            . "value to take its type from; give its type in columns, for example ['{$col['name']}', 'INTEGER']");
                    }
                    $kind = self::mergeKind($doc, $version, $col, $conflictKind, $label);
                    $cols[$i]['type'] = self::typeFor($doc, $version, $col, $kind, $label);
                }
            }
            $createSql = self::statement($doc, 'create_table', $version, [
                'table' => $qualified,
                'columns' => implode(', ', array_map(fn($c) => self::ident($c['name']) . ' ' . $c['type'], $cols)),
            ]);
        }
        foreach ($cols as $i => $col) {
            self::bindRules($cols[$i], $doc, $version);
        }
        $w = self::writer($doc['escape_rules']);

        $work = self::makeWorkDir($localDataDir, $label);
        try {
            $data = $work . DIRECTORY_SEPARATOR . 'rows.txt';
            $out = @fopen($data, 'xb');                  // O_CREAT | O_EXCL: never an existing file or link
            if ($out === false) {
                throw new SmartWireException("$label: cannot create the temporary data file: "
                    . (error_get_last()['message'] ?? 'unknown error'));
            }
            try {
                @chmod($data, 0600);
                $sent = $pass2($cols, $w, $out);
                if (!fflush($out)) {
                    throw new SmartWireException("$label: the write of the temporary data file failed");
                }
            } finally {
                fclose($out);
            }
            return self::execute($nz, $doc, $version, $label, $qualified, $cols, $createSql, $data, $work, $sent,
                                 $maxErrors, $lineOf);
        } finally {
            self::removeWorkDir($work, $label);
        }
    }

    /**
     * A private directory (mode 0700) for the data file and the server
     * logs. Inside realpath(local_data_dir) when it is set, so that the
     * containment check of libsmartwire passes unchanged.
     */
    private static function makeWorkDir(?string $localDataDir, string $label): string
    {
        $root = $localDataDir !== null && $localDataDir !== '' ? $localDataDir : sys_get_temp_dir();
        // WINDOWS CONTAINMENT: strip a \\?\ prefix before and after the resolve.
        $real = realpath(self::noVerbatim($root));
        if ($real === false) {
            throw new SmartWireException("$label: the directory $root for the temporary file cannot be resolved");
        }
        $real = self::noVerbatim($real);
        for ($try = 0; $try < 100; $try++) {
            $dir = $real . DIRECTORY_SEPARATOR . 'smartwire-load-' . bin2hex(random_bytes(8));
            if (@mkdir($dir, 0700)) {
                if (!@chmod($dir, 0700)) {
                    @rmdir($dir);
                    throw new SmartWireException("$label: cannot set the mode 0700 of the temporary directory");
                }
                return $dir;
            }
            if (!file_exists($dir)) {
                throw new SmartWireException("$label: cannot create the temporary directory in $real: "
                    . (error_get_last()['message'] ?? 'unknown error'));
            }
        }
        throw new SmartWireException("$label: cannot create a temporary directory with a new name in $real");
    }

    /** Delete the work directory and every file in it. A failure is a WARNING, never the error of the load. */
    private static function removeWorkDir(string $work, string $label): void
    {
        $left = [];
        foreach (scandir($work) ?: [] as $f) {
            if ($f === '.' || $f === '..') {
                continue;
            }
            $p = $work . DIRECTORY_SEPARATOR . $f;
            if (!(is_link($p) || is_file($p) ? @unlink($p) : @rmdir($p))) {
                $left[] = $f;
            }
        }
        if (!@rmdir($work)) {
            error_log("SmartWire WARNING: $label: cannot remove the temporary directory $work"
                      . ($left !== [] ? ' (left: ' . implode(', ', $left) . ')' : '') . ': '
                      . (error_get_last()['message'] ?? 'unknown error'));
        }
    }

    /**
     * The bad rows that the server logged in the .nzlog file of the load
     * ("Found bad records"); 'row' is the 1-based record of the file. A log
     * that cannot be read is a WARNING; it never replaces the error or the
     * result of the load.
     */
    private static function badRows(string $work, array $cols, ?SmartWireCsvLineMap $lineOf): array
    {
        $bad = [];
        $files = @scandir($work);
        if ($files === false) {
            error_log("SmartWire WARNING: cannot list the load work directory $work");
            return $bad;
        }
        foreach ($files as $f) {
            if (!str_ends_with($f, '.nzlog') && strpos($f, '.nzlog.') === false) {
                continue;
            }
            $h = @fopen($work . DIRECTORY_SEPARATOR . $f, 'rb');
            if ($h === false) {
                error_log("SmartWire WARNING: cannot read the server load log $f; the bad rows in it are not named");
                continue;
            }
            while (($line = fgets($h)) !== false) {
                if (preg_match(self::BAD_RE, rtrim($line, "\r\n"), $m)) {
                    $row = (int) $m[1];
                    $colNo = (int) $m[2];
                    $bad[] = ['row' => $row, 'line' => $lineOf !== null ? $lineOf->lineOf($row) : null,
                              'column' => $colNo > 0 && $colNo <= count($cols) ? $cols[$colNo - 1]['name'] : $colNo,
                              'type' => trim($m[3]), 'reason' => trim($m[4])];
                }
            }
            fclose($h);
        }
        return $bad;
    }

    /**
     * The bad rows for a WARNING or an exception message (SERVER REASON
     * CLASS, second version): fixed driver text only, with the count, the
     * row, the line, the column and its type. No part of the server reason
     * goes here: the reason can quote the field value anywhere in its text
     * ('Bad numeric value Smith in column 3'), also as letters only. The
     * full reason stays in getBadRows().
     */
    public static function describeBad(array $bad): string
    {
        $shown = [];
        foreach (array_slice($bad, 0, 10) as $b) {
            $shown[] = "row {$b['row']}" . ($b['line'] !== null ? " line {$b['line']}" : '')
                       . " (column {$b['column']}, {$b['type']})";
        }
        return count($bad) . ' bad ' . (count($bad) === 1 ? 'row' : 'rows') . ' refused by the server: '
               . implode('; ', $shown) . (count($bad) > 10 ? '; and ' . (count($bad) - 10) . ' more' : '')
               . ' (the reasons are in getBadRows())';
    }

    /**
     * Where the rows of a failed load are. With a transaction of the caller
     * the INSERT ran in it (review of PR #1110, N4): the text names
     * rollBack(), never "nothing is loaded".
     */
    private static function kept(bool $ownTx): string
    {
        return $ownTx ? '; the load is rolled back' : '; the INSERT ran in your open transaction, and the driver marked it failed: '
                                                    . 'call rollBack() (commit() rolls back and throws 40000)';
    }

    private static function execute(SmartWire $nz, array $doc, array $version, string $label, string $qualified,
                                    array $cols, ?string $createSql, string $data, string $work, int $sent,
                                    int $maxErrors, ?SmartWireCsvLineMap $lineOf): SmartWireLoadResult
    {
        $options = [];
        $seen = [];
        foreach (self::active($doc['using_options'], $version) as $r) {
            if (isset($seen[$r['option']])) {
                continue;
            }
            $seen[$r['option']] = true;
            // NPS fails the statement when the bad rows REACH MAXERRORS, and
            // MAXERRORS 0 means no limit: send max_errors + 1.
            $options[] = $r['option'] . ' ' . str_replace(['{maxerrors}', '{logdir}'],
                [(string) ($maxErrors + 1), self::literal($work)], (string) $r['value']);
        }
        $insertSql = self::statement($doc, 'insert', $version, [
            'table' => $qualified,
            'target_columns' => implode(', ', array_map(fn($c) => self::ident($c['name']), $cols)),
            'file' => self::literal($data),
            'external_columns' => implode(', ', array_map(fn($c) => self::ident($c['name']) . ' ' . $c['type'], $cols)),
            'options' => implode(' ', $options),
        ]);
        // With no open transaction the load owns one for CREATE TABLE and
        // the INSERT, so that a failure leaves neither a table nor rows. In
        // the caller's transaction it never commits.
        $ownTx = !$nz->inTransaction();
        $created = false;
        $commitTried = false;
        $insertSent = false;
        $bad = [];
        $inserted = 0;
        try {
            if ($ownTx) {
                $nz->beginTransaction();
            }
            if ($createSql !== null) {
                $nz->execute($createSql);
                $created = true;
            }
            if ($sent > 0) {
                if (self::$beforeInsertHook !== null) {
                    (self::$beforeInsertHook)($work);
                }
                $insertSent = true;
                (fn() => $this->loadGuardBegin($data, $work))->call($nz);
                $served = null;
                try {
                    try {
                        $tag = $nz->queryResult($insertSql)->getTag();
                    } finally {
                        // The guard ends on every path, also after an error.
                        $served = (fn() => $this->loadGuardEnd())->call($nz);
                    }
                } catch (SmartWireException $e) {
                    $logged = self::badRows($work, $cols, $lineOf);
                    // Review of PR #1118: the bad-rows error only when the
                    // server logged more bad rows than max_errors allows. Any
                    // other server error (a cancel, a lost link) keeps its own
                    // SQLSTATE, with the bad rows attached.
                    if (count($logged) > $maxErrors) {
                        throw new SmartWireBadRowsException(
                            "$label: the server refused " . count($logged) . " of $sent rows, and max_errors is $maxErrors, "
                            . 'so nothing is loaded: ' . self::describeBad($logged) . self::kept($ownTx),
                            self::BAD_ROWS_STATE, $logged, $sent, $e);
                    }
                    throw new SmartWireLoadException(
                        $e->getMessage() . ($logged !== [] ? ' (the server also logged bad rows: ' . self::describeBad($logged) . ')' : ''),
                        $e->getSqlState(), $logged, $sent, $e);
                }
                if ($served === 0) {
                    // The count came from a file that the server never read:
                    // it cannot be a count of the rows that were sent.
                    throw new SmartWireLoadException("$label: the server did not read the load file, so the count of the INSERT "
                        . "(" . var_export($tag, true) . ") is not a count of the rows that were sent" . self::kept($ownTx), null, [], $sent);
                }
                if ($tag === null || !preg_match(self::TAG_RE, $tag, $m)) {
                    throw new SmartWireLoadException("$label: the INSERT gave the command tag " . var_export($tag, true)
                        . ", not 'INSERT 0 <rows>'" . self::kept($ownTx), null, [], $sent);
                }
                if (strlen($m[1]) > 18 || (int) $m[1] > $sent) {
                    throw new SmartWireLoadException("$label: the server inserted {$m[1]} rows, but $sent were sent"
                        . self::kept($ownTx), null, [], $sent);
                }
                $inserted = (int) $m[1];
                $bad = self::badRows($work, $cols, $lineOf);
                if ($sent - $inserted > $maxErrors) {
                    // MAXERRORS should have failed the statement; a load never
                    // drops a row in silence.
                    throw new SmartWireBadRowsException("$label: the server inserted $inserted of $sent rows, and max_errors "
                        . "is $maxErrors: " . ($bad !== [] ? self::describeBad($bad) : 'no bad row is logged') . self::kept($ownTx),
                        self::BAD_ROWS_STATE, $bad, $sent);
                }
            }
            if ($ownTx) {
                $commitTried = true;
                $nz->commit();
            }
        } catch (\Throwable $e) {
            if ($ownTx && !$commitTried) {
                // A failed ROLLBACK is a WARNING; the error of the load goes to the caller.
                try {
                    if ($nz->inTransaction()) {
                        $nz->rollBack();
                    }
                } catch (\Throwable $r) {
                    error_log("SmartWire WARNING: $label: the ROLLBACK after the failed load failed: " . $r->getMessage());
                }
            } elseif ($created && !$ownTx) {
                self::dropCreated($nz, self::statement($doc, 'drop_table', $version, ['table' => $qualified]), $qualified, $label);
            }
            if (!$ownTx && $insertSent) {
                // The server can have inserted the rows of this failed load
                // into the caller's transaction. Fail that transaction, so
                // that commit() rolls back and never stores them.
                (fn() => $this->failTransactionAfterLoad())->call($nz);
            }
            throw $e;
        }
        $result = new SmartWireLoadResult($qualified, $sent, $inserted, $created, $bad);
        if ($result->getRejected() > 0) {
            // LOG PRIVACY: the server reason can quote the field, so the
            // WARNING names the row, the column, the type and the error class.
            error_log("SmartWire WARNING: $label: $qualified: {$result->getRejected()} rows rejected (max_errors $maxErrors): "
                      . ($bad !== [] ? self::describeBad($bad) : 'no bad row is logged'));
        }
        return $result;
    }

    /** A table that the load created in the caller's transaction must not stay after a failed load. */
    private static function dropCreated(SmartWire $nz, string $sql, string $qualified, string $label): void
    {
        try {
            $status = $nz->transactionStatus();
        } catch (\Throwable $e) {
            return;
        }
        if ($status === SmartWire::TX_FAILED) {
            error_log("SmartWire WARNING: $label: the load failed and the transaction is aborted; rollBack() removes the "
                      . "table $qualified that the load created");
            return;
        }
        if ($status !== SmartWire::TX_ACTIVE) {
            return;                        // a closed session: the server rolled back
        }
        try {
            $nz->execute($sql);
        } catch (\Throwable $e) {
            error_log("SmartWire WARNING: $label: DROP TABLE $qualified after the failed load failed: " . $e->getMessage()
                      . '; rollBack() removes it');
        }
    }

    /**
     * The shipped bulk-load file: a byte-equal copy of
     * smartwire-drivers/bulk-load.json (test/bulk_load_b2_test.php checks
     * it; run that test with --update after a change of the master file).
     */
    public const SHIPPED_JSON = <<<'SMARTWIRE_BULK_LOAD_JSON'
{
  "_about": "The rules of the bulk-load helper (load_rows, load_csv) that the SmartWire drivers share (CATALOG-AND-LOAD.md section 7.3). Rows are data: add or change a row, not code. A driver ships a byte-equal copy; the gate packaging/bulk_load.py validates the file and compares every copy. Row selection: rows with is_active=true whose min_nps..max_nps range holds the server version (a bound compares on as many numbers as it has; null means no limit), in rule_order; 'first match wins' where a section says so. The Python driver (smartwire/load.py) is the reference reader.",
  "version": 1,
  "identifier_folds_about": "No rows here. The load takes the identifier fold from the section identifier_folds of catalog-queries.json and the function smartwire.catalog.fold_name, the same one that the catalog uses, and reads identifier_case once for each connection through the query identifier_case of that file (CATALOG-AND-LOAD.md section 5.1: one source for the rule). A name in double quotes keeps its case, with a doubled quote for a quote inside; the gate packaging/bulk_load.py refuses a second copy of the rows in this file.",
  "statements": [
    {
      "key": "current_schema", "rule_order": 10, "is_active": true, "status": "enabled",
      "min_nps": "7.2", "max_nps": null,
      "sql": "SELECT CURRENT_SCHEMA",
      "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null,
      "notes": "Gives the schema of the session (ADMIN for the lab password-login user on both appliances) when the caller gives no schema. The first column of the one row is the schema name as NPS stores it."
    },
    {
      "key": "create_table", "rule_order": 10, "is_active": true, "status": "enabled",
      "min_nps": "7.2", "max_nps": null,
      "sql": "CREATE TABLE {table} ({columns}) DISTRIBUTE ON RANDOM",
      "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null,
      "notes": "{table} is \"SCHEMA\".\"TABLE\"; {columns} is '\"NAME\" TYPE' for each column, joined with ', '. RANDOM distribution: the helper does not know a good distribution key, and the first column (the NPS default) can skew. NPS runs CREATE TABLE inside a transaction: a ROLLBACK removes the table (live 7.2 and 11.2)."
    },
    {
      "key": "insert", "rule_order": 10, "is_active": true, "status": "enabled",
      "min_nps": "7.2", "max_nps": null,
      "sql": "INSERT INTO {table} ({target_columns}) SELECT * FROM EXTERNAL {file} ({external_columns}) USING ({options})",
      "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null,
      "notes": "ONE statement for the whole load. {target_columns} is '\"NAME\"' for each loaded column; {external_columns} is '\"NAME\" TYPE' with the type of the target column; {file} is the client file as an SQL string literal; {options} is the using_options rows, joined with ' '. The command tag 'INSERT 0 <n>' gives the inserted row count."
    },
    {
      "key": "drop_table", "rule_order": 10, "is_active": true, "status": "enabled",
      "min_nps": "7.2", "max_nps": null,
      "sql": "DROP TABLE {table}",
      "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null,
      "notes": "Only for a table that the helper created in the caller's transaction, when the load failed on the client side and the transaction is not aborted. Under autocommit the helper runs CREATE TABLE and the INSERT in one transaction of its own, and a failure rolls both back."
    }
  ],
  "target_relation_types": ["TABLE", "TEMP TABLE"],
  "target_relation_types_about": "The RELATION_TYPE values of the catalog 'columns' query that the helper loads into (live 7.2 and 11.2: a temporary table of the session gives 'TEMP TABLE'). A view or a sequence is an error.",
  "using_options": [
    {"rule_order": 10, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "option": "REMOTESOURCE", "value": "'odbc'", "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": "The file is on the client. Each driver rewrites the value to what the server accepts from its announced client type (the REMOTESOURCE handling of the driver); 'odbc' is the value for the default ODBC client type on 7.2 and 11.2."},
    {"rule_order": 20, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "option": "DELIMITER", "value": "'|'", "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": "Must equal escape_rules.delimiter."},
    {"rule_order": 30, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "option": "ESCAPECHAR", "value": "'\\'", "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": "Must equal escape_rules.escape."},
    {"rule_order": 40, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "option": "NULLVALUE", "value": "'\\N'", "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": "Must equal escape_rules.null_marker. The server compares the field with the marker before it removes the escapes, so the text \\N (written \\\\N) loads as text."},
    {"rule_order": 50, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "option": "ENCODING", "value": "'internal'", "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": "The server takes the bytes of each field as they are: LATIN9 bytes for CHAR and VARCHAR, UTF-8 bytes for NCHAR and NVARCHAR, in the same file (live: euro sign and S caron round-trip in both)."},
    {"rule_order": 60, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "option": "CTRLCHARS", "value": "TRUE", "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": "A control character (TAB, CR, LF) in a text value loads as data."},
    {"rule_order": 70, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "option": "CRINSTRING", "value": "TRUE", "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": "A CR in a text value loads as data."},
    {"rule_order": 80, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "option": "DATESTYLE", "value": "'YMD'", "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": "Dates are written YYYY-MM-DD."},
    {"rule_order": 90, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "option": "DATEDELIM", "value": "'-'", "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": null},
    {"rule_order": 100, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "option": "TIMESTYLE", "value": "'24HOUR'", "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": "Times are written HH:MM:SS[.ffffff]. A timestamp has a space between date and time; the server refuses 'T' (live)."},
    {"rule_order": 110, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "option": "BOOLSTYLE", "value": "'1_0'", "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": "A boolean is written 1 or 0. The server refuses t, f, true and false with this style (live)."},
    {"rule_order": 120, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "option": "TRUNCSTRING", "value": "FALSE", "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": "A text value that is longer than its column is a bad row, never cut."},
    {"rule_order": 130, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "option": "MAXERRORS", "value": "{maxerrors}", "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": "{maxerrors} is max_errors + 1. NPS fails the statement when the count of bad rows REACHES MAXERRORS, and MAXERRORS 0 means NO limit (live 7.2 and 11.2). So max_errors=0 sends MAXERRORS 1: one bad row fails the load. Never send 0."},
    {"rule_order": 140, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "option": "LOGDIR", "value": "{logdir}", "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": "{logdir} is the private temporary directory of the load as an SQL string literal. The server sends the .nzlog and .nzbad files there; the helper reads the bad rows from the .nzlog and deletes the directory."}
  ],
  "value_kinds": [
    {"kind": "integer", "text": "decimal digits with an optional '-', no exponent"},
    {"kind": "float", "text": "the form of float_text_rules: 'shortest' (the shortest text that reads back as the same double, exponent allowed, inf, -inf, nan) or 'positional' (no exponent)"},
    {"kind": "decimal", "text": "positional digits with an optional '-' and '.', no exponent; NaN and infinity are an error"},
    {"kind": "boolean", "text": "1 or 0 (BOOLSTYLE '1_0')"},
    {"kind": "date", "text": "YYYY-MM-DD"},
    {"kind": "timestamp", "text": "YYYY-MM-DD HH:MM:SS[.ffffff]; a value with a time zone or with nanoseconds is an error"},
    {"kind": "time", "text": "HH:MM:SS[.ffffff]; a value with a time zone is an error"},
    {"kind": "text", "text": "the characters, escaped by escape_rules, encoded by column_encodings"},
    {"kind": "bytes", "text": "the bytes, escaped by escape_rules; only for a column whose column_encodings row says binary"}
  ],
  "value_kinds_about": "Each language maps its own value types to these kinds in code; that is the only list in code. A value of another type is an error that names the row and the column.",
  "kind_merge": [
    {"rule_order": 10, "is_active": true, "kinds": ["integer", "decimal"], "result": "decimal", "notes": null},
    {"rule_order": 20, "is_active": true, "kinds": ["integer", "float"], "result": "float", "notes": null},
    {"rule_order": 30, "is_active": true, "kinds": ["decimal", "float"], "result": "float", "notes": null}
  ],
  "kind_merge_about": "When one column holds values of two kinds, the first active row with the two kinds (in any order) gives the kind of the column. With no row: load_rows raises an error that names the column; load_csv uses csv_rules.conflict_kind.",
  "null_kind": "text",
  "null_kind_about": "The kind of a new column whose values are all NULL.",
  "type_rules": [
    {"rule_order": 10, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "kind": "integer", "template": "BIGINT", "limits": [{"stat": "min_value", "min": -9223372036854775808}, {"stat": "max_value", "max": 9223372036854775807}], "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": "BIGINT, not a type sized to the values: a later load with larger values must fit too."},
    {"rule_order": 20, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "kind": "integer", "template": "NUMERIC({precision},0)", "limits": [{"stat": "precision", "max": 38}], "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": null},
    {"rule_order": 30, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "kind": "float", "template": "DOUBLE PRECISION", "limits": [], "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": "DOUBLE PRECISION holds inf and -inf from an external table; the server refuses NaN (a bad row, live)."},
    {"rule_order": 40, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "kind": "decimal", "template": "NUMERIC({precision},{scale})", "limits": [{"stat": "precision", "max": 38}], "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": null},
    {"rule_order": 50, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "kind": "boolean", "template": "BOOLEAN", "limits": [], "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": null},
    {"rule_order": 60, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "kind": "date", "template": "DATE", "limits": [], "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": null},
    {"rule_order": 70, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "kind": "timestamp", "template": "TIMESTAMP", "limits": [], "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": null},
    {"rule_order": 80, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "kind": "time", "template": "TIME", "limits": [], "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": null},
    {"rule_order": 90, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "kind": "text", "template": "NVARCHAR({max_chars})", "limits": [{"stat": "max_chars", "max": 16000}], "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": "NVARCHAR holds every Unicode character that NPS stores; VARCHAR holds only LATIN9."},
    {"rule_order": 100, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "kind": "bytes", "template": "VARBINARY({max_bytes})", "limits": [{"stat": "max_bytes", "max": 64000}], "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": "The server takes the escaped bytes as they are (live: 0x00 is a bad row, every other byte round-trips)."}
  ],
  "type_rules_about": "For a new column of a kind, the first active row of that kind (in rule_order, in the version range) whose limits all hold gives the SQL type. No row: an error that names the column. A limit {stat, min} needs stat >= min; {stat, max} needs stat <= max. The statistics come from EVERY value of the column: min_value and max_value (integer), precision (digits before the point + scale, at least 1), scale (digits after the point), max_chars (characters of the text form, at least 1), max_bytes (bytes, at least 1). The template placeholders are {precision}, {scale}, {max_chars} and {max_bytes}.",
  "text_rules": [
    {"rule_order": 10, "is_active": true, "kind": "integer", "pattern": "^[+-]?(0|[1-9][0-9]*)$", "notes": "No leading zero: 00123 stays text, so a code like a postal code keeps its zeros."},
    {"rule_order": 20, "is_active": true, "kind": "decimal", "pattern": "^[+-]?(0|[1-9][0-9]*)\\.[0-9]+$", "notes": null},
    {"rule_order": 30, "is_active": true, "kind": "float", "pattern": "^[+-]?(0|[1-9][0-9]*)(\\.[0-9]+)?[eE][+-]?[0-9]+$", "notes": "An exponent makes a float."},
    {"rule_order": 40, "is_active": true, "kind": "timestamp", "pattern": "^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]{1,6})?$", "notes": null},
    {"rule_order": 50, "is_active": true, "kind": "date", "pattern": "^[0-9]{4}-[0-9]{2}-[0-9]{2}$", "notes": null},
    {"rule_order": 60, "is_active": true, "kind": "time", "pattern": "^[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]{1,6})?$", "notes": null},
    {"rule_order": 1000, "is_active": true, "kind": "text", "pattern": "^.*$", "notes": "The last rule: everything else is text."}
  ],
  "text_rules_about": "load_csv reads each CSV value of a NEW column as a kind: the first active row whose pattern matches the WHOLE value (full match: '$' must not match before a final newline; '.' matches every character, newlines too) AND whose kind converts the value (a valid date, time or number) gives the kind of the value. The kind of the column comes from EVERY value of the file (kind_merge), never from a sample. Use only regex features that every language has: no lookaround, no backreference, no \\d (it matches non-ASCII digits in some languages).",
  "csv_rules": {
    "encoding": "utf-8",
    "strip_bom": true,
    "unquoted_empty": "null",
    "quoted_empty": "empty_string",
    "record_ends": ["\r\n", "\n", "\r"],
    "skip_empty_lines": true,
    "conflict_kind": "text",
    "about": "The CSV reader of load_csv. A field that starts with the quote character is quoted: a doubled quote inside it is one quote, and it may hold the delimiter and record ends. After the closing quote only the delimiter or a record end may follow. A quote inside an unquoted field is data. An unquoted empty field is NULL; a quoted empty field (\"\") is the empty string. A line with no characters is skipped. Every record must have as many fields as the header. The file is UTF-8 (a BOM is removed); a byte that is not UTF-8 is an error."
  },
  "column_encodings": [
    {"rule_order": 10, "is_active": true, "format_type_pattern": "^(NATIONAL CHARACTER|NCHAR|NVARCHAR)", "encoding": "utf-8", "notes": "NCHAR and NVARCHAR take UTF-8."},
    {"rule_order": 15, "is_active": true, "format_type_pattern": "^(JSON|JSONB|JSONPATH)$", "encoding": "utf-8", "notes": "JSON, JSONB and JSONPATH (NPS 11.2; NPS 7.2 has no JSON type) take UTF-8 under ENCODING 'internal'. Live run 2026-12-13 on NPS 11.2.1.10: e acute, euro, CJK, an emoji, a backslash and the delimiter round-trip in each type; LATIN9 bytes give the bad row 'invalid UTF-8 sequence'. JSONB stores its own text form (a space after the colon), as a bound INSERT does. Review of PR #1110 (S1): before this row, JSON matched the ascii row and a non-ASCII value was refused."},
    {"rule_order": 20, "is_active": true, "format_type_pattern": "^(CHARACTER|CHAR|VARCHAR)", "encoding": "latin9", "notes": "CHAR and VARCHAR take LATIN9. A character that LATIN9 cannot hold is an error that names the row and the column; the helper never replaces a character."},
    {"rule_order": 30, "is_active": true, "format_type_pattern": "^(BINARY VARYING|VARBINARY|ST_GEOMETRY)", "encoding": "binary", "notes": "Only a bytes value; a text value is an error."},
    {"rule_order": 1000, "is_active": true, "format_type_pattern": "^.*$", "encoding": "ascii", "notes": "Numbers, dates, times and booleans: ASCII text. A non-ASCII character is an error that names the row and the column."}
  ],
  "column_encodings_about": "The first active row whose pattern matches the start of the column type (the FORMAT_TYPE of the catalog 'columns' query, or the type of a new column, in upper case) gives how the helper writes the values of the column: latin9, utf-8, ascii (text), or binary (bytes).",
  "float_text_rules": [
    {"rule_order": 10, "is_active": true, "format_type_pattern": "^(NUMERIC|DECIMAL)", "form": "positional", "notes": "The external-table reader refuses an exponent in a NUMERIC column (live, #842): 1e-07 is written 0.0000001."},
    {"rule_order": 1000, "is_active": true, "format_type_pattern": "^.*$", "form": "shortest", "notes": "DOUBLE PRECISION and REAL read an exponent (live: 1e-07, 1.5E+300, 5e-324)."}
  ],
  "value_refusals": [
    {"rule_order": 10, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "format_type_pattern": "^REAL", "text_pattern": "^[+-]?(inf|infinity)$", "ignore_case": true, "reason": "NPS stores 0.0 for an infinite REAL value from an external table", "source": "live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10", "first_seen": "2026-12-12", "last_confirmed": "2026-12-12", "reason_excluded": null, "notes": "The server takes inf into REAL with no error and stores 0.0. The helper refuses the value on the client: an error that names the row and the column."}
  ],
  "value_refusals_about": "A value whose text form matches text_pattern (full match) for a column whose type matches format_type_pattern is an error on the client that names the row, the column and the reason: the server would change the value with no error.",
  "escape_rules": {
    "delimiter": "|",
    "escape": "\\",
    "null_marker": "\\N",
    "record_end": "\n",
    "escaped_characters": ["\\", "|", "\r", "\n"],
    "refused_characters": ["\u0000"],
    "about": "How the helper writes one field. NULL is the null marker \\N with no escape. Every other value is its text form with the escape character put before each escaped character (the escape character itself first, in one pass). So the empty string is an empty field, and the text \\N is written \\\\N and loads as text. A refused character is an error that names the row and the column. A record ends with record_end.",
    "proof": "Live on NPS 7.2.1.11-P2 and 11.2.1.10 (2026-12-12), in one file with ENCODING 'internal', a VARCHAR column (LATIN9 bytes) and an NVARCHAR column (UTF-8 bytes): NULL, the empty string, \\, |, CR, LF, CR LF, the text \\N, the text \\\\N, the text NULL, TAB, ' a ' and the euro sign with S caron all loaded back equal. VARBINARY: every byte except 0x00 round-trips; 0x00 is a bad row."
  }
}
SMARTWIRE_BULK_LOAD_JSON;
}

/**
 * (B2) SPARSE CSV LINE MAP (review of jdbc #1117): the CSV line of each
 * record of a load, for the bad rows. It keeps only the records whose line
 * is not the line of the record before plus one (after a skipped empty line
 * or a quoted line break), so a load of 200 million one-line records keeps
 * one entry, not 200 million.
 * @internal
 */
final class SmartWireCsvLineMap
{
    /** @var list<array{0: int, 1: int}> [record, line] where the run of lines breaks */
    private array $breaks = [];
    private int $count = 0;

    public function clear(): void
    {
        $this->breaks = [];
        $this->count = 0;
    }

    /** Record count + 1 starts on $line. */
    public function add(int $line): void
    {
        $this->count++;
        $last = end($this->breaks);
        if ($last !== false && $last[1] + ($this->count - $last[0]) === $line) {
            return;
        }
        $this->breaks[] = [$this->count, $line];
    }

    /** The number of kept entries (for the tests). */
    public function entries(): int { return count($this->breaks); }

    /** The line of the 1-based record, or null when it is unknown. */
    public function lineOf(int $record): ?int
    {
        if ($record < 1 || $record > $this->count || $this->breaks === []) {
            return null;
        }
        $lo = 0;
        $hi = count($this->breaks) - 1;
        while ($lo < $hi) {
            $mid = intdiv($lo + $hi + 1, 2);
            if ($this->breaks[$mid][0] <= $record) {
                $lo = $mid;
            } else {
                $hi = $mid - 1;
            }
        }
        return $this->breaks[$lo][1] + ($record - $this->breaks[$lo][0]);
    }
}
