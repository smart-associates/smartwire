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

/** Thrown on any connection or query failure — carries smartwire's message. */
class SmartWireException extends \RuntimeException {}

/**
 * One NPS connection. Backed by an opaque smartwire handle; one in-flight
 * statement at a time (the protocol is request/response).
 */
final class SmartWire
{
    /* Version surface for package verification — the installer's smoke test
       reads this to prove which SmartWire.php actually landed on disk. */
    public const VERSION = '0.1.0';

    /** The FFI\CData smartwire_conn* handle. */
    private $conn;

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
        const char *smartwire_value(const smartwire_result *r, int row, int col);
        void smartwire_result_free(smartwire_result *r);
        C;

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
     */
    public static function connect(string $host, string $database, string $user,
                                   string $password, int $port = 5480,
                                   int $securityLevel = 0,
                                   ?string $libPath = null,
                                   ?string $localDataDir = null,
                                   ?string $sslVerify = null,
                                   ?string $sslRootCert = null): self
    {
        return self::connectOpts([
            'host' => $host, 'port' => $port, 'database' => $database,
            'user' => $user, 'password' => $password,
            'security_level' => $securityLevel, 'kerberos' => 0,
            'local_data_dir' => $localDataDir,
            'ssl_verify' => $sslVerify, 'ssl_root_cert' => $sslRootCert,
        ], $libPath, 'connect failed');
    }

    /**
     * One path for both connect methods: fill a smartwire_opts struct and
     * call smartwire_connect_opts, the only C entry point that takes
     * local_data_dir. FFI does not copy strings into a struct, so every
     * field string is an owned C buffer that lives until the call returns.
     */
    private static function connectOpts(array $o, ?string $libPath, string $fallback): self
    {
        if (self::$ffi === null) {
            self::$ffi = \FFI::cdef(self::CDEF, $libPath ?? self::libraryPath());
        }
        $ffi = self::$ffi;
        $opts = $ffi->new('smartwire_opts');     // zeroed: every unset field = old behaviour
        $owned = [];
        try {
            foreach (['host', 'database', 'user', 'password', 'local_data_dir',
                      'ssl_verify', 'ssl_root_cert'] as $f) {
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
                $opts->$f = \FFI::cast('char*', $buf);
            }
            $opts->port = $o['port'];
            $opts->security_level = $o['security_level'];
            $opts->kerberos = $o['kerberos'];
            // errbuf is written by smartwire on failure — 512 bytes matches its cap.
            $errbuf = $ffi->new('char[512]');
            $conn = $ffi->smartwire_connect_opts(\FFI::addr($opts), $errbuf, 512);
            if ($conn === null || \FFI::isNull($conn)) {
                // Surface smartwire's own message verbatim — never swallow it or
                // substitute a generic message, since the specific reason
                // (missing libgssapi vs no ticket vs KDC unreachable) is
                // exactly what an operator needs to act on.
                throw new SmartWireException(\FFI::string($errbuf) ?: $fallback);
            }
            return new self($conn);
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
     */
    public static function connectKerberos(string $host, string $database,
                                   string $user = '', int $port = 5480,
                                   int $securityLevel = 0,
                                   ?string $libPath = null,
                                   ?string $localDataDir = null,
                                   ?string $sslVerify = null,
                                   ?string $sslRootCert = null): self
    {
        // kerberos = 1: smartwire ignores password by contract, so none is set.
        // errbuf (in connectOpts) includes the explicit "run kinit" text when
        // no ticket is present.
        return self::connectOpts([
            'host' => $host, 'port' => $port, 'database' => $database,
            'user' => $user, 'password' => null,
            'security_level' => $securityLevel, 'kerberos' => 1,
            'local_data_dir' => $localDataDir,
            'ssl_verify' => $sslVerify, 'ssl_root_cert' => $sslRootCert,
        ], $libPath, 'kerberos connect failed');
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
     *         see updateCount().
     * @throws SmartWireException on server or I/O error (the connection stays
     *         usable — smartwire drains to ready).
     */
    public function query(string $sql): array
    {
        return $this->collect(self::$ffi->smartwire_query($this->conn, $sql), $sql);
    }

    /**
     * Run a query with '?' placeholders bound by smartwire's injection-safe
     * client-side interpolation (quotes doubled; NULL entry = SQL NULL).
     * @param list<?scalar> $params
     */
    public function queryParams(string $sql, array $params): array
    {
        $ffi = self::$ffi;
        $n = count($params);
        // FFI cannot instantiate a zero-size CData: new("char*[0]") throws.
        // Zero parameters means there is nothing to bind — same statement,
        // same result — so degrade to the plain query path.
        if ($n === 0) {
            return $this->query($sql);
        }
        // Build a C char*[] of the string-rendered params; null stays NULL
        // so smartwire emits SQL NULL. Keep the per-param buffers alive until
        // after the call (owned_strings) — FFI does not copy them.
        $arr = $ffi->new("char*[$n]");
        $owned = [];
        for ($i = 0; $i < $n; $i++) {
            $p = $params[$i];
            if ($p === null) {
                $arr[$i] = null;
            } else {
                $s = (string) $p;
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
                \FFI::memcpy($buf, $s, strlen($s));
                $buf[strlen($s)] = "\0";
                $owned[] = $buf;
                $arr[$i] = \FFI::cast('char*', $buf);
            }
        }
        try {
            $res = $ffi->smartwire_query_params($this->conn, $sql, $n, $arr);
            return $this->collect($res, $sql);
        } finally {
            foreach ($owned as $buf) \FFI::free($buf);  // free the manual bufs
        }
    }

    /** DDL/DML helper: the affected-row count (0 when the tag carries none). */
    public function execute(string $sql): int
    {
        $this->query($sql);
        return max(0, $this->updateCount());
    }

    /** Affected-row count from the last statement's command tag (-1 if none). */
    public function updateCount(): int
    {
        return (int) self::$ffi->smartwire_update_count($this->conn);
    }

    public function close(): void
    {
        if ($this->conn !== null) {
            self::$ffi->smartwire_close($this->conn);
            $this->conn = null;
        }
    }

    /** Turn a smartwire smartwire_result* into PHP rows and free it; throw on NULL. */
    private function collect($res, string $sql): array
    {
        $ffi = self::$ffi;
        // A failed statement returns a NULL smartwire_result*, which PHP FFI may
        // surface as either PHP null or a CData NULL pointer — treat both as
        // the error signal and read smartwire's message.
        if ($res === null || \FFI::isNull($res)) {
            throw new SmartWireException(self::cstr($ffi->smartwire_error($this->conn))
                . " (sql: $sql)");
        }
        try {
            $ncols = $ffi->smartwire_ncols($res);
            $nrows = $ffi->smartwire_nrows($res);
            $names = [];
            for ($c = 0; $c < $ncols; $c++) {
                $names[$c] = self::cstr($ffi->smartwire_col_name($res, $c));
            }
            $rows = [];
            for ($r = 0; $r < $nrows; $r++) {
                $row = [];
                for ($c = 0; $c < $ncols; $c++) {
                    // cstr() maps a NULL char* to PHP null (= SQL NULL) and a
                    // non-null one to a UTF-8 string, across PHP versions that
                    // return char* as either CData or an auto-converted string.
                    $row[$names[$c]] = self::cstr($ffi->smartwire_value($res, $r, $c));
                }
                $rows[] = $row;
            }
            return $rows;
        } finally {
            $ffi->smartwire_result_free($res);
        }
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
