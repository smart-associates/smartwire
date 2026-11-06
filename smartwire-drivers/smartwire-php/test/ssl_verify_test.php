<?php
/*
 * Offline regression test for #88: the PHP binding must reach the C
 * driver's ssl_verify / ssl_root_cert options.
 *
 * A forked fake appliance on 127.0.0.1 answers 'N' (no TLS) to every
 * handshake step, then AUTH_REQ_OK. The control connect (no sslVerify)
 * succeeds. With sslVerify 'ca' or 'full', or with sslRootCert, libsmartwire
 * must refuse the cleartext answer (#39), so the connect must throw. If the
 * binding dropped the options, these connects would succeed.
 *
 * Needs ext-ffi, ext-pcntl and a built libsmartwire: SMARTWIRE_LIB, or
 * ../../smartwire-c/build/libsmartwire.so (`make -C smartwire-c all`).
 * Run: php -d ffi.enable=1 smartwire-php/test/ssl_verify_test.php
 */
require_once __DIR__ . '/../src/SmartWire.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;

function check(bool $ok, string $what): void
{
    if (!$ok) {
        fwrite(STDERR, "FAIL: $what\n");
        exit(1);
    }
    echo "ok $what\n";
}

$lib = getenv('SMARTWIRE_LIB') ?: __DIR__ . '/../../smartwire-c/build/libsmartwire.so';
if (!is_file($lib)) {
    fwrite(STDERR, "FAIL: libsmartwire not found at $lib\n");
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

function fake_server($srv): void
{
    $s = stream_socket_accept($srv, 10);
    if (!$s) exit(2);
    $z = 'Z' . str_repeat("\0", 8);
    try {
        for (;;) {
            $len = unpack('N', read_n($s, 4))[1];
            $p = read_n($s, $len - 4);
            $op = unpack('n', substr($p, 0, 2))[1];
            if ($op === 1000) break;
            fwrite($s, 'N');
        }
        fwrite($s, "R\0\0\0\0" . $z);
        for (;;) {                                // answer bootstrap queries
            read_n($s, 5);
            while (read_n($s, 1) !== "\0") {}
            fwrite($s, $z);
        }
    } catch (RuntimeException $e) {
    }
    exit(0);
}

/* Returns null on a successful connect, else the exception message. */
function attempt(string $lib, ?string $verify, ?string $root, bool $krb = false): ?string
{
    $srv = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
    if (!$srv) throw new RuntimeException($errstr);
    $port = (int) substr(strrchr(stream_socket_get_name($srv, false), ':'), 1);
    $pid = pcntl_fork();
    if ($pid === 0) {
        fake_server($srv);
    }
    fclose($srv);
    $err = null;
    try {
        $nz = $krb
            ? SmartWire::connectKerberos('127.0.0.1', 'DB', 'u88', $port, 0, $lib, null, $verify, $root)
            : SmartWire::connect('127.0.0.1', 'DB', 'u88', 'dummy', $port, 0, $lib, null, $verify, $root);
        $nz->close();
    } catch (SmartWireException $e) {
        $err = $e->getMessage();
    }
    pcntl_waitpid($pid, $status);
    return $err;
}

$err = attempt($lib, null, null);
check($err === null, 'control: without sslVerify the cleartext server is accepted (' . ($err ?? 'connected') . ')');

foreach (['ca', 'full'] as $mode) {
    $err = attempt($lib, $mode, null);
    check($err !== null, "sslVerify='$mode': cleartext server refused ($err)");
}

$pem = tempnam(sys_get_temp_dir(), 'sw88');
file_put_contents($pem, "not a certificate\n");
$err = attempt($lib, null, $pem);
check($err !== null, "sslRootCert set: cleartext server refused ($err)");
unlink($pem);

$err = attempt($lib, 'ca', null, true);
check($err !== null, "connectKerberos sslVerify='ca': refused ($err)");

try {
    SmartWire::connect('127.0.0.1', 'DB', 'u', 'p', 1, 0, $lib, null, "ca\0x");
    check(false, 'NUL in sslVerify refused');
} catch (SmartWireException $e) {
    check(strpos($e->getMessage(), 'NUL') !== false, 'NUL in sslVerify refused');
}
echo "ssl_verify_test: PASS\n";
