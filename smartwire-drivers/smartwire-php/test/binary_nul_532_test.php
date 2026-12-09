<?php
/*
 * Offline test for #532: a VARBINARY value that holds a NUL byte comes back
 * whole. Before the fix the binding read the value as a NUL-terminated C
 * string, so x'00ff00' was the empty string and x'ff01' was fine. The
 * binding now reads the byte length with smartwire_value_len().
 *
 * A forked fake appliance on 127.0.0.1 answers with an X (descriptor), T and
 * Y (binary row) frame. Needs ext-ffi, ext-pcntl and a built libsmartwire.
 * Run: php -d ffi.enable=1 smartwire-php/test/binary_nul_532_test.php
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
/* One SELECT statement with INT4 columns $cols and one row $vals. */
function fr_select(array $cols, array $vals): string
{
    $t = pack('n', count($cols));
    foreach ($cols as $col) {
        $t .= $col . "\0" . "\0\0\0\x17" . str_repeat("\0", 7);
    }
    $bits = 0;
    $d = '';
    foreach ($vals as $i => $val) {
        $bits |= 0x80 >> $i;
        $d .= pack('N', strlen($val) + 4) . $val;
    }
    return fr_s('P', 'blank') . fr('T', $t) . fr('D', chr($bits) . $d) . fr_s('C', 'SELECT');
}

function fr_x_varbinary(): string
{
    $b = str_repeat("\0", 72);
    foreach ([4 => 0, 24 => 4, 32 => 1, 36 => 23, 40 => 10, 48 => 4, 52 => 0, 64 => 1] as $off => $v) {
        $b = substr_replace($b, pack('N', $v), $off, 4);
    }
    return fr('X', $b);
}
function fr_y_varbinary(string $bytes): string
{
    $rec = "\0\0\0\0" . pack('v', strlen($bytes) + 2) . $bytes;
    return fr('Y', pack('N', strlen($rec)) . $rec);
}
function fr_t(string $col): string
{
    return fr('T', pack('n', 1) . $col . "\0" . "\0\0\x04\x07" . str_repeat("\0", 7));
}
function script(): array
{
    $one = fn(string $v) => fr_s('P', 'blank') . fr_x_varbinary() . fr_t('VB') . fr_y_varbinary($v)
        . fr_s('C', 'SELECT') . fr_z();
    return [
        'SELECT NUL' => $one("\x00\xff\x00"),
        'SELECT NONUL' => $one("\xff\x01"),
        'SELECT EMPTY' => $one(''),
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

/*
 * Run $fn in a forked child. The child exits 0 only when $fn throws a
 * SmartWireException with the text $want. Return the child's outcome as
 * text: "ok", "exit N" or "signal N" (a crash).
 */
function in_child(callable $fn, string $want): string
{
    $pid = pcntl_fork();
    if ($pid === 0) {
        try {
            $fn();
            $code = 3;                            // no exception: a silent result
        } catch (SmartWireException $e) {
            $code = $e->getMessage() === $want ? 0 : 4;
        } catch (\Throwable $e) {
            $code = 5;
        }
        exit($code);
    }
    pcntl_waitpid($pid, $status);
    if (pcntl_wifsignaled($status)) {
        return 'signal ' . pcntl_wtermsig($status);
    }
    $code = pcntl_wexitstatus($status);
    return $code === 0 ? 'ok' : "exit $code";
}

/* ---- the values come back as raw bytes ---- */
[$nz, $pid, $log] = open($lib);
$rows = $nz->query('SELECT NUL');
check(bin2hex($rows[0]['VB'] ?? '?') === '00ff00', 'VARBINARY x\'00ff00\' keeps its NUL bytes');
$rows = $nz->query('SELECT NONUL');
check(bin2hex($rows[0]['VB'] ?? '?') === 'ff01', 'VARBINARY x\'ff01\' still reads whole');
$rows = $nz->query('SELECT EMPTY');
check(($rows[0]['VB'] ?? '?') === '', 'an empty VARBINARY is the empty string, not null');
finish($nz, $pid, $log);

exit($failed ? 1 : 0);
