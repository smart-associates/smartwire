<?php
/*
 * Offline test for #862 through the PHP binding: a failed unload removes the
 * file that the statement created by an exclusive create, so the same unload
 * can run again. A success keeps the file; an error of a LATER statement of
 * the same text keeps the file of an earlier one. The PHP layer passes the
 * work to libsmartwire; this test proves the whole path.
 *
 * A forked fake appliance on 127.0.0.1 answers each SQL text with the frames
 * that NPS sends (an unload 'u' and 'U', a tag, an error, ready).
 *
 * Needs ext-ffi, ext-pcntl and a built libsmartwire: SMARTWIRE_LIB, or
 * ../../smartwire-c/build/libsmartwire.so (`make -C smartwire-c all`).
 * Run: php -d ffi.enable=1 smartwire-php/test/unload_cleanup_862_test.php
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

function fr(string $type, string $body = ''): string
{
    return $type . "\xFF\xFF\xFF\xFF" . pack('N', strlen($body)) . $body;
}
function fr_s(string $type, string $s): string { return fr($type, $s . "\0"); }
function fr_z(): string { return fr('Z'); }

/* 'u' (file name) and 'U' (one block, DONE) as NPS sends an unload. */
function unload_frames(string $path): string
{
    return 'u' . "\xFF\xFF\xFF\xFF" . str_repeat("\0", 26) . pack('N', strlen($path) + 1) . $path . "\0"
        . 'U' . "\xFF\xFF\xFF\xFF" . str_repeat("\0", 4) . pack('N', 1) . pack('N', 4) . "a,b\n" . pack('N', 3);
}

function script(string $target): array
{
    $err = fr_s('E', "ERROR:  a value holds the delimiter\n");
    return [
        'UNLOAD FAIL' => unload_frames($target) . $err . fr_z(),
        'UNLOAD OK' => unload_frames($target) . fr_s('C', 'INSERT 0 1') . fr_z(),
        'UNLOAD THEN FAIL' => unload_frames($target) . fr_s('C', 'INSERT 0 1') . $err . fr_z(),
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

function fake_server($srv, string $target): void
{
    $s = stream_socket_accept($srv, 10);
    if (!$s) exit(2);
    fclose($srv);
    for (;;) {
        $len = unpack('N', read_n($s, 4))[1];
        $p = read_n($s, $len - 4);
        if (unpack('n', substr($p, 0, 2))[1] === 1000) break;
        fwrite($s, 'N');
    }
    fwrite($s, "R\0\0\0\0" . fr_z());
    $script = script($target);
    try {
        for (;;) {
            read_n($s, 5);
            $sql = '';
            while (($ch = read_n($s, 1)) !== "\0") $sql .= $ch;
            fwrite($s, $script[$sql] ?? fr_z());
            if (isset($script[$sql])) {
                read_n($s, 4);                     // the 4 zero bytes of the unload ack
            }
        }
    } catch (RuntimeException $e) {
        exit(0);
    }
}

function open_conn(string $lib, string $target): array
{
    $srv = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
    if (!$srv) throw new RuntimeException($errstr);
    $port = (int) substr(strrchr(stream_socket_get_name($srv, false), ':'), 1);
    $pid = pcntl_fork();
    if ($pid === 0) {
        fake_server($srv, $target);
    }
    fclose($srv);
    return [SmartWire::connect('127.0.0.1', 'DB', 'u862', 'dummy', $port, 0, $lib), $pid];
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

$dir = sys_get_temp_dir() . '/sw862php_' . getmypid();
mkdir($dir);
$target = $dir . '/out.csv';
[$nz, $pid] = open_conn($lib, $target);
try {
    $e = raises(fn() => $nz->query('UNLOAD FAIL'));
    check($e !== null && str_contains($e->getMessage(), 'delimiter') && !str_contains($e->getMessage(), 'could not remove'),
          'the server error stays the error (' . ($e ? $e->getMessage() : 'no error') . ')');
    check(!file_exists($target), 'the failed unload removed its file');
    $e = raises(fn() => $nz->query('UNLOAD OK'));
    check($e === null && file_get_contents($target) === "a,b\n", 'the same unload works now and keeps the file (' . ($e ? $e->getMessage() : 'ok') . ')');
    unlink($target);
    $e = raises(fn() => $nz->query('UNLOAD THEN FAIL'));
    check($e !== null && file_exists($target), 'an error after the tag of the unload keeps the file');
    @unlink($target);
} finally {
    $nz->close();
    pcntl_waitpid($pid, $status);
    @unlink($target);
    @rmdir($dir);
}

if ($failed) {
    fwrite(STDERR, "$failed check(s) FAILED\n");
    exit(1);
}
echo "ALL OK\n";
