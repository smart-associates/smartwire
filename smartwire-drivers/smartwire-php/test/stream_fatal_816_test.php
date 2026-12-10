<?php
/*
 * Offline test for #816: a max_execution_time fatal error inside foreach ($nz->stream(...))
 * skips the generator's finally block. The shutdown function of the driver
 * must still read the rest of the answer, so the socket never closes in the
 * middle of an answer (#188). Before: SmartWire::stream() reads the rows one at a time
 * through the libsmartwire stream API, so the PHP memory stays flat; a
 * break out of the foreach drains the rest (the connection stays in step);
 * a second query while a stream is open is refused; an error in the middle
 * of the rows throws with the server text and the SQLSTATE.
 * A forked fake appliance on 127.0.0.1 answers each SQL text with NPS frames.
 *
 * Needs ext-ffi, ext-pcntl and a built libsmartwire: SMARTWIRE_LIB, or
 * ../../smartwire-c/build/libsmartwire.so (`make -C smartwire-c all`).
 * Run: php -d ffi.enable=1 smartwire-php/test/stream_fatal_816_test.php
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

function rows(string $col, int $from, int $to): string
{
    $t = fr('T', "\0\1" . $col . "\0" . "\0\0\0\x17" . str_repeat("\0", 7));   // one INT4 column
    $out = fr_s('P', 'blank') . $t;
    for ($v = $from; $v <= $to; $v++) {
        $s = (string) $v;
        $out .= fr('D', "\x80" . pack('N', strlen($s) + 4) . $s);
    }
    return $out;
}
const MANY = 300000;
function script(): array
{
    return ['MANY' => rows('N', 1, MANY) . fr_s('C', 'SELECT') . fr_z()];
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

/* Child mode: work on each row until max_execution_time kills PHP with a
 * fatal error inside the foreach. (A memory_limit fatal error runs no
 * shutdown function and no atexit() handler on PHP 8.0, measured: no PHP
 * or C code can drain there. See the README.) */
if (($argv[1] ?? '') === 'child') {
    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u816', 'dummy', (int) $argv[2], 0, $lib);
    foreach ($nz->stream('MANY') as $row) { for ($j = 0; $j < 20000; $j++) {} }
    echo "child: no fatal error\n";
    exit(0);
}

/* The fake server: write the whole answer with blocking writes. When the
 * client reads it to the end, every write succeeds ("ALL SENT"); when the
 * client closes its socket mid-answer, a write fails ("BROKEN"). */
$srv = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
$port = (int) substr(strrchr(stream_socket_get_name($srv, false), ':'), 1);
$logf = tempnam(sys_get_temp_dir(), 'sw816');
$pid = pcntl_fork();
if ($pid === 0) {
    $c = stream_socket_accept($srv, 10);
    if (!$c) exit(2);
    for (;;) {
        $len = unpack('N', read_n($c, 4))[1];
        $p = read_n($c, $len - 4);
        if (unpack('n', substr($p, 0, 2))[1] === 1000) break;
        fwrite($c, 'N');
    }
    fwrite($c, "R\0\0\0\0" . fr_z());
    try {
        for (;;) {
            read_n($c, 5);
            $sql = '';
            while (($ch = read_n($c, 1)) !== "\0") $sql .= $ch;
            $answer = script()[$sql] ?? fr_z();
            $ok = true;
            for ($off = 0; $off < strlen($answer); $off += $w) {
                $w = @fwrite($c, substr($answer, $off, 65536));
                if ($w === false || $w === 0) { $ok = false; break; }
            }
            if ($sql === 'MANY') file_put_contents($logf, $ok ? 'ALL SENT' : 'BROKEN');
            if (!$ok) exit(0);
        }
    } catch (RuntimeException $e) {
        exit(0);
    }
}
fclose($srv);
$cmd = [PHP_BINARY, '-d', 'ffi.enable=1', '-d', 'max_execution_time=1', __FILE__, 'child', (string) $port];
$proc = proc_open($cmd, [1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $pipes, null, ['SMARTWIRE_LIB' => $lib] + getenv());
$out = stream_get_contents($pipes[1]) . stream_get_contents($pipes[2]);
proc_close($proc);
pcntl_waitpid($pid, $st);
$log = (string) @file_get_contents($logf);
@unlink($logf);
check(str_contains($out, 'Maximum execution time'), 'child: the foreach ends with a fatal error (max_execution_time)');
check($log === 'ALL SENT', "after the fatal error the shutdown function read the answer to its end ($log)");

if ($failed) {
    fwrite(STDERR, "stream_fatal_816_test.php: $failed FAILED\n");
    exit(1);
}
echo "stream_fatal_816_test.php: all passed\n";
