<?php
/*
 * Offline test for #188 through the PHP binding: setQueryTimeout() stops a
 * running statement with the NPS CancelRequest and drains the answer; it
 * does not close the socket (NPS 7.2 restarts when a client does that while
 * a query runs).
 *
 * A forked fake appliance on 127.0.0.1 sends BackendKeyData ('K') at login.
 * Each connection runs in its own child. "SLOW <ms>" runs until a cancel
 * file appears; a CancelRequest connection checks the key, writes that file
 * and closes. Every SQL text and CancelRequest goes to a log.
 *
 * Needs ext-ffi, ext-pcntl and a built libsmartwire: SMARTWIRE_LIB, or
 * ../../smartwire-c/build/libsmartwire.so (`make -C smartwire-c all`).
 * Run: php -d ffi.enable=1 smartwire-php/test/cancel_test.php
 */
require_once __DIR__ . '/../src/SmartWire.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;

const FAKE_PID = 4711;
const FAKE_KEY = 0x5eed1234;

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

$dir = sys_get_temp_dir() . '/swp188_' . getmypid();
@mkdir($dir, 0700);
$log = "$dir/log";
$flag = "$dir/cancel";

function fr(string $type, string $body = ''): string
{
    return $type . "\xFF\xFF\xFF\xFF" . pack('N', strlen($body)) . $body;
}
function fr_s(string $type, string $s): string { return fr($type, $s . "\0"); }
function fr_select(string $val): string
{
    $t = "\0\1" . "V\0" . "\0\0\0\x17" . str_repeat("\0", 7);
    $d = "\x80" . pack('N', strlen($val) + 4) . $val;
    return fr_s('P', 'blank') . fr('T', $t) . fr('D', $d) . fr_s('C', 'SELECT');
}
function read_n($s, int $n): string
{
    $out = '';
    while (strlen($out) < $n) {
        $chunk = fread($s, $n - strlen($out));
        if ($chunk === false || $chunk === '') throw new RuntimeException('closed');
        $out .= $chunk;
    }
    return $out;
}

function serve($s, string $log, string $flag): void
{
    $h = read_n($s, 4);
    if (unpack('N', $h)[1] === 16) {                     // CancelRequest
        $v = unpack('Ncode/Npid/Nkey', read_n($s, 12));
        $ok = $v['code'] === 80877102 && $v['pid'] === FAKE_PID && $v['key'] === FAKE_KEY;
        if ($ok) touch($flag);
        file_put_contents($log, 'CANCEL ' . ($ok ? 'ok' : 'badkey') . "\n", FILE_APPEND);
        return;                                          // close = cancel applied
    }
    $len = unpack('N', $h)[1];
    for (;;) {                                           // login: 'N' to each step
        $p = read_n($s, $len - 4);
        if (unpack('n', substr($p, 0, 2))[1] === 1000) break;
        fwrite($s, 'N');
        $len = unpack('N', read_n($s, 4))[1];
    }
    fwrite($s, "R\0\0\0\0" . fr('K', pack('N2', FAKE_PID, FAKE_KEY)) . fr('Z'));
    for (;;) {
        read_n($s, 5);
        $sql = '';
        while (($ch = read_n($s, 1)) !== "\0") $sql .= $ch;
        file_put_contents($log, "SQL $sql\n", FILE_APPEND);
        if (preg_match('/^SLOW (\d+)$/', $sql, $m)) {
            @unlink($flag);
            $end = microtime(true) + $m[1] / 1000;
            $cancelled = false;
            while (microtime(true) < $end && !($cancelled = file_exists($flag))) usleep(5000);
            @unlink($flag);
            fwrite($s, ($cancelled ? fr_s('E', "ERROR:  Query was cancelled.\n") : fr_select('1')) . fr('Z'));
        } elseif (preg_match('/^SELECT (\d+)$/', $sql, $m)) {
            fwrite($s, fr_select($m[1]) . fr('Z'));
        } else {
            fwrite($s, fr('Z'));
        }
    }
}

/* the fake appliance: one child per connection */
$srv = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
$port = (int) substr(strrchr(stream_socket_get_name($srv, false), ':'), 1);
$server = pcntl_fork();
if ($server === 0) {
    pcntl_alarm(30);
    for (;;) {
        $s = @stream_socket_accept($srv, 30);
        if (!$s) exit(0);
        if (pcntl_fork() === 0) {
            try { serve($s, $log, $flag); } catch (RuntimeException $e) { }
            exit(0);
        }
        fclose($s);
    }
}
fclose($srv);

try {
    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u188', 'pw', $port, 0, $lib);

    $nz->setQueryTimeout(200);
    $t0 = microtime(true);
    $err = '';
    try {
        $nz->query('SLOW 3000');
    } catch (SmartWireException $e) {
        $err = $e->getMessage();
    }
    $dt = (int) ((microtime(true) - $t0) * 1000);
    check(str_contains($err, 'timed out after 200 ms') && str_contains($err, 'Query was cancelled'),
          "timeout: SmartWireException says timed out and cancelled ($err)");
    check($dt < 1500, "timeout: the call returned after $dt ms, not 3000");
    check(!str_contains($err, 'connection closed'), 'timeout: the connection stays open');
    $nz->setQueryTimeout(0);
    check($nz->query('SELECT 42') === [['V' => '42']], 'timeout: the next query returns its own answer');
    check($nz->query('SLOW 300') === [['V' => '1']], 'setQueryTimeout(0): no timeout');
    $e = null;
    try { $nz->setQueryTimeout(-1); } catch (SmartWireException $e) { }
    check($e !== null, 'a negative timeout is refused');
    $e = null;
    try { $nz->setQueryTimeout(3000000000); } catch (SmartWireException $e) { }
    check($e !== null, 'a timeout above 2147483647 ms is refused (FFI would cut it to a negative int)');
    $nz->close();
    usleep(100000);
    $lines = is_file($log) ? file($log, FILE_IGNORE_NEW_LINES) : [];
    check(count(array_keys($lines, 'CANCEL ok')) === 1 && !in_array('CANCEL badkey', $lines, true),
          'one CancelRequest with the login key (' . implode(' | ', $lines) . ')');
} finally {
    exec("kill -9 " . (int) $server);     // ext-posix is optional
    pcntl_waitpid($server, $status);
    @unlink($log);
    @unlink($flag);
    @rmdir($dir);
}

if ($failed) {
    fwrite(STDERR, "$failed FAILED\n");
    exit(1);
}
echo "ALL OK\n";
