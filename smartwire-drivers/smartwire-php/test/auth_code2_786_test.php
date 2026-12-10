<?php
/*
 * Offline test for #786 through the PHP binding: NPS sends auth code 2 (or 7)
 * for a Kerberos user and for a user name that does not exist. The text of
 * the PHP exception must name both causes. The PHP layer passes the text of
 * libsmartwire through, so this proves the whole path. The fake server runs
 * in a forked process, answers the handshake and sends the code.
 *
 * Needs ext-ffi, ext-pcntl and a built libsmartwire: SMARTWIRE_LIB, or
 * ../../smartwire-c/build/libsmartwire.so (`make -C smartwire-c all`).
 * Run: php -d ffi.enable=1 smartwire-php/test/auth_code2_786_test.php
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

function fake_server($srv, int $code): void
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
        fwrite($s, 'R' . pack('N', $code));
        while (fread($s, 64) !== '' && !feof($s)) {}
    } catch (RuntimeException $e) {
    }
    exit(0);
}

function connect_error(string $lib, int $code): string
{
    $srv = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
    if (!$srv) throw new RuntimeException($errstr);
    $port = (int) substr(strrchr(stream_socket_get_name($srv, false), ':'), 1);
    $pid = pcntl_fork();
    if ($pid === 0) {
        fake_server($srv, $code);
    }
    fclose($srv);
    $got = 'no error';
    try {
        SmartWire::connect('127.0.0.1', 'SWTEST', 'NOUSER786', 'secretpw786', $port, 0, $lib)->close();
    } catch (SmartWireException $e) {
        $got = $e->getMessage();
    }
    pcntl_waitpid($pid, $status);
    return $got;
}

foreach ([2, 7] as $code) {
    $got = connect_error($lib, $code);
    check(strpos($got, 'check the user name, or connect with Kerberos') !== false,
          "code $code names both causes (got: $got)");
    check(strpos($got, "'NOUSER786'") !== false && strpos($got, "code $code") !== false,
          "code $code names the user and the code");
    check(strpos($got, 'secretpw786') === false, "code $code: no password in the text");
}

if ($failed) {
    fwrite(STDERR, "$failed check(s) FAILED\n");
    exit(1);
}
echo "ALL OK\n";
