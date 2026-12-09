<?php
/*
 * Offline test for #816: SmartWire::stream() reads the rows one at a time
 * through the libsmartwire stream API, so the PHP memory stays flat; a
 * break out of the foreach drains the rest (the connection stays in step);
 * a second query while a stream is open is refused; an error in the middle
 * of the rows throws with the server text and the SQLSTATE.
 * A forked fake appliance on 127.0.0.1 answers each SQL text with NPS frames.
 *
 * Needs ext-ffi, ext-pcntl and a built libsmartwire: SMARTWIRE_LIB, or
 * ../../smartwire-c/build/libsmartwire.so (`make -C smartwire-c all`).
 * Run: php -d ffi.enable=1 smartwire-php/test/stream_816_test.php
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
const MANY = 200000;
const BREAK_OFF = "\0BREAK";
function script(): array
{
    return [
        'MANY' => rows('N', 1, MANY) . fr_s('C', 'SELECT') . fr_z(),
        'SMALL' => rows('N', 1, 30) . fr_s('C', 'SELECT') . fr_z(),
        'SELECT 1' => rows('ONE', 1, 1) . fr_s('C', 'SELECT') . fr_z(),
        'ERR MID' => rows('N', 1, 2) . fr_s('E', "ERROR:  Divide by 0\n") . fr_z(),
        // a slow live server: 30 parts 50 ms apart (1.5 s in all)
        'SLOW' => array_merge([rows('N', 1, 100)], array_map(fn($k) => substr(rows('N', $k * 100 + 1, $k * 100 + 100), strlen(rows('N', 1, 0))), range(1, 29)), [fr_s('C', 'SELECT') . fr_z()]),
        // a server that goes silent after 30 rows
        'SILENT' => [rows('N', 1, 30), null, fr_s('C', 'SELECT') . fr_z()],
        'ERR FIRST' => fr_s('E', "ERROR:  relation does not exist SWTEST.ADMIN.NO_SUCH\n") . fr_z(),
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
            if ($answer === BREAK_OFF) {
                fwrite($s, "C\xFF\xFF");          // half a frame, then the link is gone
                fclose($s);
                exit(0);
            }
            if (is_array($answer)) {              // (#816) parts with gaps; null = 3 s silence
                foreach ($answer as $part) {
                    if ($part === null) { sleep(3); continue; }
                    fwrite($s, $part);
                    usleep(50000);
                }
                continue;
            }
            fwrite($s, $answer);
        }
    } catch (RuntimeException $e) {
        exit(0);                                  // client closed
    }
}

function open(string $lib, int $drainMs = 60000): array
{
    $srv = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
    if (!$srv) throw new RuntimeException($errstr);
    $port = (int) substr(strrchr(stream_socket_get_name($srv, false), ':'), 1);
    $pid = pcntl_fork();
    if ($pid === 0) {
        fake_server($srv);
    }
    fclose($srv);
    return [SmartWire::connect('127.0.0.1', 'DB', 'u816', 'dummy', $port, 0, $lib,
                               drainTimeoutMs: $drainMs), $pid];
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
function in_step(SmartWire $nz): bool
{
    $r = $nz->query('SELECT 1');
    return count($r) === 1 && $r[0]['ONE'] === '1';
}
try {
    /* 1. MANY rows: right values, flat memory */
    $base = memory_get_usage();
    $peak = 0; $n = 0; $bad = 0;
    foreach ($nz->stream('MANY') as $row) {
        $n++;
        if ($row !== ['N' => (string) $n]) $bad++;
        if ($n % 1000 === 0) $peak = max($peak, memory_get_usage() - $base);
    }
    check($n === MANY && $bad === 0, "stream: all " . MANY . " rows in order (got $n, $bad wrong)");
    check($peak < 1024 * 1024, "stream: PHP memory stays flat (growth $peak bytes)");
    check(in_step($nz), 'stream: the connection is in step after the end');

    /* 2. break after 10 rows: the rest is drained */
    $n = 0;
    foreach ($nz->stream('SMALL') as $row) { if (++$n === 10) break; }
    check($n === 10 && in_step($nz), 'break after 10 rows: the connection is in step');

    /* 3. a query while a stream is open is refused */
    $g = $nz->stream('SMALL');
    $first = $g->current();
    $e = raises(fn() => $nz->query('SELECT 1'));
    check($first === ['N' => '1'] && $e !== null && str_contains($e->getMessage(), 'a stream is open'),
          'query() while a stream is open is refused (' . msg($e) . ')');
    unset($g);                                     // the generator's finally drains
    check(in_step($nz), 'after unset() of the open stream the connection is in step');

    /* 4. an error after rows */
    $got = [];
    $e = raises(function () use ($nz, &$got) { foreach ($nz->stream('ERR MID') as $r) $got[] = $r['N']; });
    check($got === ['1', '2'] && $e !== null && str_contains($e->getMessage(), 'Divide by 0')
          && $e->getSqlState() === '22012', 'error after two rows: throws with 22012 (' . msg($e) . ')');
    check(in_step($nz), 'error after rows: the connection is in step');

    /* 5. an error before the first row */
    $e = raises(function () use ($nz) { foreach ($nz->stream('ERR FIRST') as $r) {} });
    check($e !== null && $e->getSqlState() === '42P01', 'error before rows: throws with 42P01 (' . msg($e) . ')');
    check(in_step($nz), 'error before rows: the connection is in step');

    /* 5b. A slow live server (gaps 50 ms under the 300 ms drain timeout,
     * 1.5 s in all): a break reads the rest with no error. */
    $nz->setDrainTimeout(300);
    $n = 0;
    $t0 = microtime(true);
    foreach ($nz->stream('SLOW') as $row) { if (++$n === 10) break; }
    $took = microtime(true) - $t0;
    check($took > 1.0 && in_step($nz), sprintf('slow server: the break reads the rest, no error (%.1f s)', $took));
    $nz->setDrainTimeout(60000);

    /* 6. close() of the connection with an open stream, then the generator ends */
    $g = $nz->stream('SMALL');
    $g->current();
    $nz->close();
    $e = raises(function () use ($g) { $g->next(); });
    check($e !== null && str_contains($e->getMessage(), 'closed before the end of the stream'),
          'close() with an open stream: the generator throws, never a normal end (' . msg($e) . ')');
    unset($g);
} finally {
    finish($nz, $pid);
}

/* 7. A silent server after a break: after the drain timeout (connect
 * parameter, 300 ms) the driver closes the connection with an error. */
[$nz, $pid] = open($lib, 300);
try {
    $n = 0;
    $t0 = microtime(true);
    foreach ($nz->stream('SILENT') as $row) { if (++$n === 10) break; }
    $took = microtime(true) - $t0;
    $e = raises(fn() => $nz->query('SELECT 1'));
    check($took < 2.0 && $e !== null && str_contains($e->getMessage(), 'connection closed'),
          sprintf('silent server: closed after the drain timeout (%.1f s; %s)', $took, msg($e)));
} finally {
    finish($nz, $pid);
}

if ($failed) {
    fwrite(STDERR, "stream_816_test.php: $failed FAILED\n");
    exit(1);
}
echo "stream_816_test.php: all passed\n";
