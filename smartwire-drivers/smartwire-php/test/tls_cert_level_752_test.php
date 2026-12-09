<?php
/*
 * Offline test for #752 through the PHP binding: a certificate check
 * (sslVerify ca/full or sslRootCert) needs a TLS session.
 *   1. securityLevel 1: connect() throws a configuration error before any
 *      network I/O (the port is closed), with no "on-path attacker" text.
 *   2. securityLevel 0: the library asks for TLS (level 2 on the wire).
 *      Before, it sent 0 and the server answered 'N'.
 * The check is in libsmartwire (smartwire-c); PHP passes the options through.
 *
 * Needs ext-ffi, ext-pcntl and a built libsmartwire: SMARTWIRE_LIB, or
 * ../../smartwire-c/build/libsmartwire.so (`make -C smartwire-c all`).
 * Run: php -d ffi.enable=1 smartwire-php/test/tls_cert_level_752_test.php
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

/* Answer 'N' to each handshake step. The child exits with the security
 * level that the client sent in the SSL negotiation step (code 11). */
function fake_server($srv): void
{
    $s = stream_socket_accept($srv, 10);
    if (!$s) exit(250);
    $level = 249;
    try {
        for (;;) {
            $len = unpack('N', read_n($s, 4))[1];
            $p = read_n($s, $len - 4);
            $op = unpack('n', substr($p, 0, 2))[1];
            if ($op === 11) $level = unpack('N', substr($p, 2, 4))[1];
            if ($op === 1000) break;
            fwrite($s, 'N');
        }
    } catch (RuntimeException $e) {
    }
    exit($level);
}

function connect_against_fake(string $lib, ?string $verify): array
{
    $srv = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
    if (!$srv) throw new RuntimeException($errstr);
    $port = (int) substr(strrchr(stream_socket_get_name($srv, false), ':'), 1);
    $pid = pcntl_fork();
    if ($pid === 0) {
        fake_server($srv);
    }
    fclose($srv);
    try {
        SmartWire::connect('127.0.0.1', 'DB752', 'U752', 'dummy', $port, 0, $lib, null, $verify)->close();
    } catch (SmartWireException $e) {
    }
    pcntl_waitpid($pid, $status);
    return [pcntl_wexitstatus($status)];
}

foreach (['ca', 'full'] as $v) {
    $got = '';
    try {
        SmartWire::connect('127.0.0.1', 'DB752', 'U752', 'dummy', 1, 1, $lib, null, $v);
    } catch (SmartWireException $e) {
        $got = $e->getMessage();
    }
    check(strpos($got, 'needs TLS, but security_level=1 allows only cleartext') !== false
          && strpos($got, 'on-path') === false && strpos($got, 'connect 127') === false,
          "sslVerify=$v at level 1 is refused before any network I/O (got: $got)");
}
$got = '';
try {
    SmartWire::connect('127.0.0.1', 'DB752', 'U752', 'dummy', 1, 1, $lib, null, null, __FILE__);
} catch (SmartWireException $e) {
    $got = $e->getMessage();
}
check(strpos($got, 'needs TLS, but security_level=1') !== false,
      "sslRootCert at level 1 is refused before any network I/O (got: $got)");

[$level] = connect_against_fake($lib, 'ca');
check($level === 2, "sslVerify=ca at level 0 asks for TLS (level $level sent)");

if ($failed) {
    fwrite(STDERR, "$failed check(s) FAILED\n");
    exit(1);
}
echo "ALL OK\n";
