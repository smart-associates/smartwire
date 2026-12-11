<?php
/*
 * Offline test for #1005: libsmartwire refuses an NVARCHAR value or a
 * text-format value that is not valid UTF-8, with SQLSTATE 22021 and the
 * column. The PHP binding is an FFI binding over libsmartwire, so the error
 * must reach PHP as a SmartWireException with getSqlState() 22021, in
 * query(), queryParams() and stream(). The connection stays usable. Valid
 * UTF-8 ('€uro Š ž œ Ÿ') reads unchanged.
 * A forked fake appliance on 127.0.0.1 answers each SQL text with NPS frames.
 *
 * Needs ext-ffi, ext-pcntl and a built libsmartwire: SMARTWIRE_LIB, or
 * ../../smartwire-c/build/libsmartwire.so (`make -C smartwire-c all`).
 * Run: php -d ffi.enable=1 smartwire-php/test/utf8_strict_1005_test.php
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

/* ---- frames: [type][4-byte marker][int32 body length][body] ---- */
function fr(string $type, string $body = ''): string
{
    return $type . "\xFF\xFF\xFF\xFF" . pack('N', strlen($body)) . $body;
}
function fr_s(string $type, string $s): string { return fr($type, $s . "\0"); }
function fr_z(): string { return fr('Z'); }
/* RowDescription with one column V of the given oid */
function fr_t(int $oid): string { return fr('T', pack('n', 1) . "V\0" . pack('NnNC', $oid, -1 & 0xFFFF, 0, 0)); }
/* text-format row with one value */
function fr_d(string $v): string { return fr('D', "\x80" . pack('N', strlen($v) + 4) . $v); }
/* dbos descriptor: one varying field of type $type (NVARCHAR = 26) */
function fr_x(int $type): string
{
    $b = str_repeat("\0", 72);
    $b = substr_replace($b, pack('N', 4), 24, 4);     // fixed_fields_size
    $b = substr_replace($b, pack('N', 1), 32, 4);     // num_fields
    $b = substr_replace($b, pack('N', $type), 36, 4);
    $b = substr_replace($b, pack('N', 20), 40, 4);    // size
    return fr('X', $b);
}
/* dbos tuple with the bytes of one varying value */
function fr_y(string $v): string
{
    $n = strlen($v);
    return fr('Y', pack('N', 6 + $n) . "\0\0\0\0" . pack('v', $n + 2) . $v);
}

const EURO = "\xE2\x82\xACuro \xC5\xA0 \xC5\xBE \xC5\x93 \xC5\xB8";   // €uro Š ž œ Ÿ
function script(): array
{
    return [
        'NV_BAD' => fr_t(2530) . fr_x(26) . fr_y('ok') . fr_y("x\xA4") . fr_s('C', 'SELECT 2') . fr_z(),
        'NV_OK' => fr_t(2530) . fr_x(26) . fr_y(EURO) . fr_s('C', 'SELECT 1') . fr_z(),
        "TEXT_BAD 'a'" => fr_t(1043) . fr_d("\xFFbad") . fr_s('C', 'SELECT 1') . fr_z(),
        'TEXT_OK' => fr_t(1043) . fr_d(EURO) . fr_s('C', 'SELECT 1') . fr_z(),
        'STREAM_BAD' => fr_t(1043) . fr_d('good') . fr_d("\xFF") . fr_d('never') . fr_s('C', 'SELECT 3') . fr_z(),
        'ONE' => fr_t(23) . fr_d('1') . fr_s('C', 'SELECT 1') . fr_z(),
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
    fclose($srv);                                 // a cancel request gets "refused" at once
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
            $answer = $script[$sql] ?? fr_z();
            fwrite($s, $answer);
        }
    } catch (RuntimeException $e) {
        exit(0);                                  // client closed
    }
}

function open(string $lib): array
{
    $srv = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
    if (!$srv) throw new RuntimeException($errstr);
    $port = (int) substr(strrchr(stream_socket_get_name($srv, false), ':'), 1);
    $pid = pcntl_fork();
    if ($pid === 0) {
        fake_server($srv);
    }
    fclose($srv);
    return [SmartWire::connect('127.0.0.1', 'DB', 'u816', 'dummy', $port, 0, $lib), $pid];
}
function finish(SmartWire $nz, int $pid): void
{
    $nz->close();
    pcntl_waitpid($pid, $status);
}
function raises(callable $fn): ?SmartWireException
{
    try {
        $fn();
    } catch (SmartWireException $e) {
        return $e;
    }
    return null;
}
function msg(?SmartWireException $e): string
{
    return $e === null ? 'no error' : $e->getMessage() . ' [state ' . var_export($e->getSqlState(), true) . ']';
}

[$nz, $pid] = open($lib);
try {
    $e = raises(fn() => $nz->query('NV_BAD'));
    check($e !== null && $e->getSqlState() === '22021', 'NVARCHAR: SQLSTATE 22021 (' . msg($e) . ')');
    check($e !== null && str_contains($e->getMessage(), 'column 1 (V)')
          && str_contains($e->getMessage(), 'NVARCHAR'), 'NVARCHAR: the message names the column');
    $rows = $nz->query('ONE');
    check(($rows[0]['V'] ?? null) === '1', 'NVARCHAR: the connection stays usable');
    $rows = $nz->query('NV_OK');
    check(($rows[0]['V'] ?? null) === EURO, 'NVARCHAR: valid UTF-8 reads unchanged');

    $e = raises(fn() => $nz->queryParams('TEXT_BAD ?', ['a']));
    check($e !== null && $e->getSqlState() === '22021', 'text row (queryParams): SQLSTATE 22021 (' . msg($e) . ')');
    $rows = $nz->query('TEXT_OK');
    check(($rows[0]['V'] ?? null) === EURO, 'text row: valid UTF-8 reads unchanged');

    $got = [];
    $e = raises(function () use ($nz, &$got) {
        foreach ($nz->stream('STREAM_BAD') as $row) {
            $got[] = $row['V'];
        }
    });
    check($got === ['good'], 'stream: the row before the bad row is given (' . json_encode($got) . ')');
    check($e !== null && $e->getSqlState() === '22021', 'stream: SQLSTATE 22021 (' . msg($e) . ')');
    $rows = $nz->query('ONE');
    check(($rows[0]['V'] ?? null) === '1', 'stream: the connection stays usable');
} finally {
    finish($nz, $pid);
}

if ($failed) {
    fwrite(STDERR, "utf8_strict_1005_test.php: $failed FAILED\n");
    exit(1);
}
echo "utf8_strict_1005_test.php: all passed\n";
