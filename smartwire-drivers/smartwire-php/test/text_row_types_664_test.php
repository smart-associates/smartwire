<?php
/*
 * Offline test for #664: a query with no FROM (the text row path) gives the
 * same BOOLEAN and VARBINARY value as the table path: 'true' and 'false',
 * and raw bytes. NPS sends t/f and the text X'00FF'. The fix is in the C
 * library (#663); the binding reads the values with smartwire_value_len().
 * A forked fake appliance answers with T (oid 16, 2568) and D frames. Needs
 * ext-ffi, ext-pcntl and a libsmartwire built from this tree.
 * Run: php -d ffi.enable=1 smartwire-php/test/text_row_types_664_test.php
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
/* One text-row SELECT: columns [name, oid], values $vals. */
function fr_select(array $cols, array $vals): string
{
    $t = pack('n', count($cols));
    foreach ($cols as [$name, $oid]) {
        $t .= $name . "\0" . pack('N', $oid) . str_repeat("\0", 7);
    }
    $bits = 0;
    $d = '';
    foreach ($vals as $i => $val) {
        $bits |= 0x80 >> $i;
        $d .= pack('N', strlen($val) + 4) . $val;
    }
    return fr_s('P', 'blank') . fr('T', $t) . fr('D', chr($bits) . $d) . fr_s('C', 'SELECT') . fr_z();
}
function script(): array
{
    return [
        'SELECT TYPES' => fr_select([['B', 16], ['F', 16], ['VB', 2568], ['HL', 2569], ['E', 2568]],
            ['t', 'f', "X'00FF'", "X'0102'", "X''"]),
        'SELECT BAD' => fr_select([['VB', 2568]], ['00FF']),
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

/* Fake appliance for one connection; appends each SQL text it receives to $log. */
function fake_server($srv, string $log): void
{
    $s = stream_socket_accept($srv, 10);
    if (!$s) exit(2);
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
            file_put_contents($log, $sql . "\n", FILE_APPEND);
            fwrite($s, $script[$sql] ?? fr_z());
        }
    } catch (RuntimeException $e) {
        exit(0);                                  // client closed
    }
}

/* Connect to a fresh fake server. Returns [SmartWire, pid, log path]. */
function open(string $lib): array
{
    $srv = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
    if (!$srv) throw new RuntimeException($errstr);
    $port = (int) substr(strrchr(stream_socket_get_name($srv, false), ':'), 1);
    $log = sys_get_temp_dir() . '/swp532_' . getmypid() . '_' . $port . '.log';
    @unlink($log);
    $pid = pcntl_fork();
    if ($pid === 0) {
        fake_server($srv, $log);
    }
    fclose($srv);
    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u532', 'dummy', $port, 0, $lib);
    return [$nz, $pid, $log];
}
function finish(SmartWire $nz, int $pid, string $log): void
{
    $nz->close();
    pcntl_waitpid($pid, $status);
    @unlink($log);
}
/* The SQL texts the server received since the call to mark(). */
function sent_since(string $log, int $mark): array
{
    $lines = is_file($log) ? explode("\n", rtrim(file_get_contents($log), "\n")) : [];
    return array_slice($lines, $mark);
}
function mark(string $log): int
{
    return is_file($log) ? count(explode("\n", rtrim(file_get_contents($log), "\n"))) : 0;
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


[$nz, $pid, $log] = open($lib);
$rows = $nz->query('SELECT TYPES');
$r = $rows[0] ?? [];
check(($r['B'] ?? '?') === 'true', "BOOLEAN t is 'true'");
check(($r['F'] ?? '?') === 'false', "BOOLEAN f is 'false'");
check(bin2hex($r['VB'] ?? '?') === '00ff', "VARBINARY X'00FF' is the bytes 00 ff");
check(bin2hex($r['HL'] ?? '?') === '0102', "hex literal X'0102' is the bytes 01 02");
check(($r['E'] ?? '?') === '', "VARBINARY X'' is the empty string");
$e = raises(fn() => $nz->query('SELECT BAD'));
check($e !== null, 'a VARBINARY text that is not X\'..\' raises');
finish($nz, $pid, $log);

exit($failed ? 1 : 0);
