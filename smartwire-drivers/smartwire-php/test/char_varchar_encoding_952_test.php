<?php
/*
 * Offline test for #952: the connect option char_varchar_encoding
 * (charVarcharEncoding: in connect() and connectKerberos()).
 *
 * - The default and every LATIN9 spelling decode CHAR and VARCHAR as LATIN9.
 * - Every LATIN1 spelling decodes them as LATIN1. NVARCHAR stays UTF-8.
 * - Every UTF-8 spelling keeps valid UTF-8 bytes. Bytes that are not valid
 *   UTF-8 fail the statement with the column name and SQLSTATE 22021. The
 *   connection stays usable: SELECT 1 works after the error.
 * - An unknown value fails the connect before any network I/O.
 * - A library that does not read the option is refused when the option is
 *   set. It would decode as LATIN9 in silence. This case runs only when
 *   SMARTWIRE_OLD_LIB names a libsmartwire 0.2.10 (built from main before
 *   #948), because CI builds only the current library.
 *
 * A forked fake appliance on 127.0.0.1 answers with X (descriptor), T and Y
 * (binary row) frames, as NPS does for a table scan.
 * Needs ext-ffi, ext-pcntl and a built libsmartwire: SMARTWIRE_LIB, or
 * ../../smartwire-c/build/libsmartwire.so (`make -C smartwire-c all`).
 * Run: php -d ffi.enable=1 smartwire-php/test/char_varchar_encoding_952_test.php
 */
require_once __DIR__ . '/../src/SmartWire.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;

$failed = 0;
function check(bool $ok, string $what): void
{
    global $failed;
    if ($ok) {
        echo "ok $what\n";
    } else {
        fwrite(STDERR, "FAIL: $what\n");
        $failed++;
    }
}

$lib = getenv('SMARTWIRE_LIB') ?: __DIR__ . '/../../smartwire-c/build/libsmartwire.so';
if (!is_file($lib)) {
    fwrite(STDERR, "FAIL: libsmartwire not found at $lib; run `make -C smartwire-drivers/smartwire-c all` or set SMARTWIRE_LIB\n");
    exit(1);
}
if (!function_exists('pcntl_fork')) {
    fwrite(STDERR, "FAIL: ext-pcntl is required for the fake server\n");
    exit(1);
}

/* ---- the values ---- */
const EURO_UTF8 = '€uro Š ž œ Ÿ';
const EURO_LATIN9 = "\xA4uro \xA6 \xB8 \xBD \xBE";       // the stored bytes
const EURO_AS_LATIN1 = '¤uro ¦ ¸ ½ ¾';
const CAFE_UTF8 = 'café ż €';                             // valid UTF-8 bytes in a VARCHAR
const CHAR_LEN = 14;                                       // CHAR(14): 2 blanks of padding

/* ---- frames: [type][4-byte marker][int32 body length][body] ---- */
function fr(string $type, string $body = ''): string
{
    return $type . "\xFF\xFF\xFF\xFF" . pack('N', strlen($body)) . $body;
}
function fr_s(string $type, string $s): string { return fr($type, $s . "\0"); }
function fr_z(): string { return fr('Z'); }

/*
 * Descriptor of three fields, each at a fixed record offset:
 * V VARCHAR(20) at 4, C CHAR(14) at 26, N NVARCHAR(20) at 40.
 * Type codes: 16 VARCHAR, 15 CHAR, 26 NVARCHAR.
 */
const FIELDS = [[16, 20, 4], [15, CHAR_LEN, 26], [26, 80, 40]];
const REC_LEN = 40 + 2 + 80;
function fr_x(): string
{
    $b = str_repeat("\0", 36 + 36 * count(FIELDS));
    $put = function (int $off, int $v) use (&$b) { $b = substr_replace($b, pack('N', $v), $off, 4); };
    $put(24, REC_LEN);                    // fixed_fields_size
    $put(32, count(FIELDS));              // num_fields
    foreach (FIELDS as $i => [$type, $size, $offset]) {
        $p = 36 + 36 * $i;
        $put($p, $type);
        $put($p + 4, $size);
        $put($p + 12, $offset);
        $put($p + 16, $i);                // physical field number
        $put($p + 28, 1);                 // fixed position
    }
    return fr('X', $b);
}
function fr_t(): string
{
    $t = pack('n', 3);
    foreach (['V' => 1043, 'C' => 1042, 'N' => 1043] as $name => $oid) {
        $t .= $name . "\0" . pack('N', $oid) . str_repeat("\0", 7);
    }
    return fr('T', $t);
}
/* One record: $v and $n get a 2-byte length that counts itself; $c is fixed. */
function fr_y(string $v, string $c, string $n): string
{
    $rec = str_repeat("\0", REC_LEN);
    $rec = substr_replace($rec, pack('v', strlen($v) + 2) . $v, 4, 2 + strlen($v));
    $rec = substr_replace($rec, str_pad($c, CHAR_LEN), 26, CHAR_LEN);
    $rec = substr_replace($rec, pack('v', strlen($n) + 2) . $n, 40, 2 + strlen($n));
    return fr('Y', pack('N', strlen($rec)) . $rec);
}
function script(): array
{
    $scan = fn(string ...$rows) => fr_s('P', 'blank') . fr_x() . fr_t() . implode('', $rows)
        . fr_s('C', 'SELECT') . fr_z();
    $one = fr_s('P', 'blank')
        . fr('T', pack('n', 1) . "ONE\0" . pack('N', 23) . str_repeat("\0", 7))
        . fr('D', chr(0x80) . pack('N', 5) . '1') . fr_s('C', 'SELECT') . fr_z();
    return [
        // The LATIN9 bytes in V and C, the UTF-8 bytes in N, as NPS stores them.
        'SELECT ENC' => $scan(fr_y(EURO_LATIN9, EURO_LATIN9, EURO_UTF8)),
        // A valid row, then the LATIN9 row: under utf8 the second row fails.
        'SELECT MIXED' => $scan(fr_y('ok', 'ok', 'ok'), fr_y(EURO_LATIN9, 'ok', 'ok')),
        // The raw UTF-8 bytes of an application in V and C.
        'SELECT UTF8' => $scan(fr_y(CAFE_UTF8, CAFE_UTF8, CAFE_UTF8)),
        'SELECT 1' => $one,
    ];
}

function read_n($s, int $n): string
{
    $out = '';
    while (strlen($out) < $n) {
        $chunk = fread($s, $n - strlen($out));
        if ($chunk === false || $chunk === '') {
            throw new RuntimeException('client closed');
        }
        $out .= $chunk;
    }
    return $out;
}

/* Fake appliance for one connection. */
function fake_server($srv): void
{
    $s = stream_socket_accept($srv, 10);
    if (!$s) exit(2);
    fclose($srv);
    for (;;) {                                    // handshake: 'N' to each step
        $len = unpack('N', read_n($s, 4))[1];
        $p = read_n($s, $len - 4);
        if (unpack('n', substr($p, 0, 2))[1] === 1000) break;
        fwrite($s, 'N');
    }
    fwrite($s, "R\0\0\0\0" . fr_z());              // AUTH_REQ_OK + ready
    $script = script();
    try {
        for (;;) {
            read_n($s, 5);                        // 'P' + 4-byte marker
            $sql = '';
            while (($ch = read_n($s, 1)) !== "\0") $sql .= $ch;
            fwrite($s, $script[$sql] ?? fr_z());
        }
    } catch (RuntimeException $e) {
        exit(0);                                  // client closed
    }
}

/* Connect to a fresh fake server with the option $enc. Returns [SmartWire, pid]. */
function open(string $lib, ?string $enc): array
{
    $srv = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
    if (!$srv) throw new RuntimeException($errstr);
    $port = (int) substr(strrchr(stream_socket_get_name($srv, false), ':'), 1);
    $pid = pcntl_fork();
    if ($pid === 0) {
        fake_server($srv);
    }
    fclose($srv);
    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u952', 'dummy', $port, 0, $lib,
                             charVarcharEncoding: $enc);
    return [$nz, $pid];
}
function finish(SmartWire $nz, int $pid): void
{
    $nz->close();
    pcntl_waitpid($pid, $status);
}
/* Run $fn; return the SmartWireException it throws, or null. */
function raises(callable $fn): ?SmartWireException
{
    try {
        $fn();
    } catch (SmartWireException $e) {
        return $e;
    }
    return null;
}
/*
 * Connect with $enc to a fresh socket. A forked child accepts one connection,
 * writes a mark file and closes it, so a client that wrongly connects gets an
 * error at once and never waits. Return [exception or null, true when the
 * client opened a TCP connection].
 */
function connect_refused(string $lib, string $enc): array
{
    $srv = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
    $port = (int) substr(strrchr(stream_socket_get_name($srv, false), ':'), 1);
    $mark = sys_get_temp_dir() . '/swp952_' . getmypid() . '_' . $port;
    @unlink($mark);
    $pid = pcntl_fork();
    if ($pid === 0) {
        $s = @stream_socket_accept($srv, 1);
        if ($s) {
            touch($mark);
            fclose($s);
        }
        exit(0);
    }
    fclose($srv);
    $e = raises(fn() => SmartWire::connect('127.0.0.1', 'DB', 'u952', 'dummy', $port, 0, $lib,
                                           charVarcharEncoding: $enc));
    pcntl_waitpid($pid, $status);
    $touched = is_file($mark);
    @unlink($mark);
    return [$e, $touched];
}

/* ---- LATIN9: the default and its spellings ---- */
foreach ([null, 'latin9', 'LATIN-9', 'Iso-8859-15'] as $enc) {
    $label = $enc === null ? 'default' : $enc;
    [$nz, $pid] = open($lib, $enc);
    $row = $nz->query('SELECT ENC')[0] ?? [];
    check(($row['V'] ?? null) === EURO_UTF8, "$label: VARCHAR is LATIN9 [" . ($row['V'] ?? 'null') . ']');
    check(($row['C'] ?? null) === EURO_UTF8 . '  ', "$label: CHAR is LATIN9 with its blanks");
    check(($row['N'] ?? null) === EURO_UTF8, "$label: NVARCHAR is UTF-8");
    finish($nz, $pid);
}

/* ---- LATIN1: its spellings; NVARCHAR stays UTF-8 ---- */
foreach (['latin1', 'Latin', 'ISO-8859-1'] as $enc) {
    [$nz, $pid] = open($lib, $enc);
    $row = $nz->query('SELECT ENC')[0] ?? [];
    check(($row['V'] ?? null) === EURO_AS_LATIN1, "$enc: VARCHAR is LATIN1 [" . ($row['V'] ?? 'null') . ']');
    check(($row['C'] ?? null) === EURO_AS_LATIN1 . '  ', "$enc: CHAR is LATIN1 with its blanks");
    check(($row['N'] ?? null) === EURO_UTF8, "$enc: NVARCHAR stays UTF-8");
    finish($nz, $pid);
}

/* ---- UTF-8: valid bytes pass; invalid bytes fail with the column ---- */
foreach (['utf8', 'UTF-8'] as $enc) {
    [$nz, $pid] = open($lib, $enc);
    $row = $nz->query('SELECT UTF8')[0] ?? [];
    check(($row['V'] ?? null) === CAFE_UTF8, "$enc: VARCHAR keeps valid UTF-8 [" . ($row['V'] ?? 'null') . ']');
    check(($row['C'] ?? null) === CAFE_UTF8 . str_repeat(' ', CHAR_LEN - strlen(CAFE_UTF8)),
          "$enc: CHAR keeps valid UTF-8 with its blanks");
    check(($row['N'] ?? null) === CAFE_UTF8, "$enc: NVARCHAR is UTF-8");

    $e = raises(fn() => $nz->query('SELECT ENC'));
    check($e !== null, "$enc: LATIN9 bytes in a VARCHAR fail the query, no silent value");
    check($e !== null && str_contains($e->getMessage(), 'column 1 (V)'),
          "$enc: the error names the column: " . ($e ? $e->getMessage() : '-'));
    check($e !== null && $e->getSqlState() === '22021',
          "$enc: SQLSTATE 22021 (got " . var_export($e ? $e->getSqlState() : null, true) . ')');
    $one = raises(fn() => $nz->query('SELECT 1'));
    check($one === null, "$enc: SELECT 1 works on the same connection after the error");

    // The same through stream(): the good row first, then the error.
    $got = [];
    $e = raises(function () use ($nz, &$got) {
        foreach ($nz->stream('SELECT MIXED') as $r) {
            $got[] = $r['V'];
        }
    });
    check($got === ['ok'], "$enc: stream() gives the valid row before the error");
    check($e !== null && $e->getSqlState() === '22021' && str_contains($e->getMessage(), 'column 1 (V)'),
          "$enc: stream() fails at the invalid row with 22021: " . ($e ? $e->getMessage() : '-'));
    $rows = $nz->query('SELECT 1');
    check(($rows[0]['ONE'] ?? null) === '1', "$enc: SELECT 1 works after the stream error");
    finish($nz, $pid);
}

/* ---- an unknown value fails at connect, before any network I/O ---- */
foreach (['utf16', '', 'latin 9', 'cp1252'] as $enc) {
    [$e, $touched] = connect_refused($lib, $enc);
    check($e !== null && str_contains($e->getMessage(), 'invalid char_varchar_encoding'),
          "unknown '$enc' fails the connect: " . ($e ? $e->getMessage() : 'no error'));
    check(!$touched, "unknown '$enc': no TCP connection was opened");
}
[$e, $touched] = connect_refused($lib, "utf8\0latin1");
check($e !== null && str_contains($e->getMessage(), 'char_varchar_encoding contains a NUL byte') && !$touched,
      'a NUL byte in the value is refused before any network I/O');

/* ---- a library that does not read the option is refused ---- */
$old = getenv('SMARTWIRE_OLD_LIB');
if ($old !== false && $old !== '') {
    // A separate PHP process: one process binds one library.
    $code = <<<'PHP'
        require_once $argv[1];
        $srv = stream_socket_server('tcp://127.0.0.1:0');
        $port = (int) substr(strrchr(stream_socket_get_name($srv, false), ':'), 1);
        $out = 'no error';
        // A client that wrongly connects gets no answer: the timeout ends it.
        try {
            \SmartAssociates\SmartWire\SmartWire::connect('127.0.0.1', 'DB', 'u952', 'dummy', $port, 0,
                $argv[2], charVarcharEncoding: 'utf8');
        } catch (\SmartAssociates\SmartWire\SmartWireException $e) {
            $out = $e->getMessage();
        }
        $r = [$srv]; $w = $x = null;
        echo (stream_select($r, $w, $x, 0, 200000) > 0 ? 'TOUCHED ' : 'UNTOUCHED '), $out;
        PHP;
    $out = shell_exec(sprintf('timeout 20 %s -d ffi.enable=1 -r %s %s %s 2>&1', escapeshellarg(PHP_BINARY),
        escapeshellarg($code), escapeshellarg(__DIR__ . '/../src/SmartWire.php'), escapeshellarg($old)));
    check(str_starts_with((string) $out, 'UNTOUCHED ') && str_contains((string) $out, 'does not read char_varchar_encoding'),
          'an old library with the option set is refused before any network I/O: ' . trim((string) $out));
} else {
    echo "note: the old-library case needs SMARTWIRE_OLD_LIB (libsmartwire 0.2.10); not run here\n";
}

exit($failed ? 1 : 0);
