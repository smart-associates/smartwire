<?php
/*
 * Offline test for #273 through the PHP binding: a refused connect shows the
 * reason of the server.
 *
 * NPS answers a wrong database name with a FRAMED 'E' after AUTH_OK (a zero
 * marker, an int32 length, then the text), and a bad password with a bare
 * text. libsmartwire before 0.2.9 read every handshake 'E' as bare text, so
 * PHP showed "authentication failed: " with nothing after it. The PHP layer
 * passes the library text through as is; this test proves the whole path.
 *
 * Needs ext-ffi, ext-pcntl and a built libsmartwire: SMARTWIRE_LIB, or
 * ../../smartwire-c/build/libsmartwire.so (`make -C smartwire-c all`).
 * Run: php -d ffi.enable=1 smartwire-php/test/connect_error_273_test.php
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

const WRONG_DB = "FATAL 1:  Database \"NOSUCH_273\" does not exist.\n";
const BAD_PW = "Password authentication failed for user 'U273'";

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

/* One login: 'N' to each handshake step, then the refusal. The socket stays
 * open after the 'E' until the client closes. */
function fake_server($srv, string $mode): void
{
    $s = stream_socket_accept($srv, 10);
    if (!$s) exit(2);
    try {
        for (;;) {
            $len = unpack('N', read_n($s, 4))[1];
            $p = read_n($s, $len - 4);
            if (unpack('n', substr($p, 0, 2))[1] === 1000) break;
            fwrite($s, 'N');
        }
        if ($mode === 'framed') {
            fwrite($s, "R\0\0\0\0" . 'E' . pack('NN', 0, strlen(WRONG_DB) + 1) . WRONG_DB . "\0");
        } else {
            fwrite($s, "R\0\0\0\3");                 // AUTH_PASSWORD
            $len = unpack('N', read_n($s, 4))[1];
            read_n($s, $len - 4);
            fwrite($s, 'E' . BAD_PW . "\0");
        }
        while (fread($s, 64) !== '' && !feof($s)) {}
    } catch (RuntimeException $e) {
    }
    exit(0);
}

function connect_error(string $lib, string $mode): string
{
    $srv = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
    if (!$srv) throw new RuntimeException($errstr);
    $port = (int) substr(strrchr(stream_socket_get_name($srv, false), ':'), 1);
    $pid = pcntl_fork();
    if ($pid === 0) {
        fake_server($srv, $mode);
    }
    fclose($srv);
    $got = 'no error';
    try {
        SmartWire::connect('127.0.0.1', 'NOSUCH_273', 'U273', 'dummy', $port, 0, $lib)->close();
    } catch (SmartWireException $e) {
        $got = $e->getMessage();
    }
    pcntl_waitpid($pid, $status);
    return $got;
}

$got = connect_error($lib, 'framed');
check($got === 'authentication failed: FATAL 1:  Database "NOSUCH_273" does not exist.',
      "a wrong database shows the server reason (got: $got)");
$got = connect_error($lib, 'bare');
check($got === 'authentication failed: ' . BAD_PW, "a bad password shows the server reason (got: $got)");

if ($failed) {
    fwrite(STDERR, "$failed check(s) FAILED\n");
    exit(1);
}
echo "ALL OK\n";
