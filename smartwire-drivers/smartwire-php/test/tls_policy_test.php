<?php
/*
 * Offline test for #134 (forward secrecy) and #179 (TLS floor) through the
 * PHP binding.
 *
 * A forked fake appliance on 127.0.0.1 answers the NPS handshake, says 'S'
 * to the TLS request and runs a PHP TLS server with one cipher. It counts the
 * bytes it receives after the TLS handshake, so the test can prove that a
 * refused session sent no user name and no password. The client runs in a
 * child PHP process, so the test can read the WARNING that libsmartwire
 * writes to stderr.
 *
 * Needs ext-ffi, ext-pcntl, ext-openssl and a built libsmartwire:
 * SMARTWIRE_LIB, or ../../smartwire-c/build/libsmartwire.so
 * (`make -C smartwire-c all`).
 * Run: php -d ffi.enable=1 smartwire-php/test/tls_policy_test.php
 */
require_once __DIR__ . '/../src/SmartWire.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;

$lib = getenv('SMARTWIRE_LIB') ?: __DIR__ . '/../../smartwire-c/build/libsmartwire.so';

/* ---- client mode: one connect, the result as JSON on stdout ---- */
if (($argv[1] ?? '') === '--client') {
    [, , $port, $level, $require] = $argv;
    $out = ['connected' => false, 'error' => null, 'tls' => null, 'rows' => null];
    try {
        $nz = SmartWire::connect('127.0.0.1', 'DB', 'fsvictim134', 'S3cretDummy', (int) $port,
                                 (int) $level, $lib, null, null, null, $require === '1');
        $out['connected'] = true;
        $out['tls'] = $nz->tlsInfo();
        $nz->query('SELECT 1');                      // must not warn again
        $nz->close();
        $out['tls_after_close'] = $nz->tlsInfo();
    } catch (SmartWireException $e) {
        $out['error'] = $e->getMessage();
    }
    echo json_encode($out), "\n";
    exit(0);
}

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

if (!is_file($lib)) {
    fwrite(STDERR, "FAIL: libsmartwire not found at $lib; run `make -C smartwire-drivers/smartwire-c all` or set SMARTWIRE_LIB\n");
    exit(1);
}
foreach (['pcntl_fork', 'openssl_pkey_new'] as $fn) {
    if (!function_exists($fn)) {
        fwrite(STDERR, "FAIL: $fn() is required (ext-pcntl, ext-openssl)\n");
        exit(1);
    }
}

/* A self-signed RSA certificate and its key in one PEM file. */
$pem = sys_get_temp_dir() . '/swp134_' . getmypid() . '.pem';
$key = openssl_pkey_new(['private_key_bits' => 2048, 'private_key_type' => OPENSSL_KEYTYPE_RSA]);
$csr = openssl_csr_new(['commonName' => 'fake-nps'], $key, ['digest_alg' => 'sha256']);
$crt = openssl_csr_sign($csr, null, $key, 1, ['digest_alg' => 'sha256']);
openssl_x509_export($crt, $crtPem);
openssl_pkey_export($key, $keyPem);
file_put_contents($pem, $crtPem . $keyPem);
chmod($pem, 0600);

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

function fr_z(): string { return "Z\xFF\xFF\xFF\xFF\0\0\0\0"; }

/* Fake appliance for one connection. $crypto is a STREAM_CRYPTO_METHOD_*
 * server constant, or 0 for a cleartext session. Writes "hs=<0|1> bytes=<n>"
 * to $report when the client goes away. */
function fake_server($srv, string $pem, int $crypto, string $ciphers, string $report): void
{
    $hs = 0;
    $bytes = 0;
    $s = stream_socket_accept($srv, 10);
    if (!$s) exit(2);
    /* No PHP read buffer. The client sends SSL_CONNECT and its ClientHello
     * without a wait between them (the appliance does not answer SSL_CONNECT).
     * A buffered fread() of the SSL_CONNECT frame can take the ClientHello
     * into the PHP buffer as well when both are in the socket. OpenSSL reads
     * the file descriptor, not that buffer, so it then waits for a ClientHello
     * that never comes, until default_socket_timeout (60 s) closes the socket:
     * "unexpected eof while reading" at the client, hs=0 at the server. Without
     * the buffer, each fread() takes only the bytes it asks for. */
    stream_set_read_buffer($s, 0);
    try {
        for (;;) {                                // cleartext prelude
            $len = unpack('N', read_n($s, 4))[1];
            $op = unpack('n', substr(read_n($s, $len - 4), 0, 2))[1];
            if ($op === 11) {                     // SSL_NEGOTIATE
                fwrite($s, $crypto ? 'S' : 'N');
                if (!$crypto) break;
                continue;
            }
            if ($op === 12) break;                // SSL_CONNECT: no reply
            fwrite($s, 'N');
        }
        if ($crypto) {
            // PHP 8.3 has stream_context_set_options() for an array; PHP 8.4
            // deprecates the array form of stream_context_set_option().
            $set = function_exists('stream_context_set_options') ? 'stream_context_set_options' : 'stream_context_set_option';
            $set($s, ['ssl' => [
                'local_cert' => $pem, 'ciphers' => $ciphers, 'security_level' => 0,
                'verify_peer' => false, 'crypto_method' => $crypto]]);
            if (@stream_socket_enable_crypto($s, true, $crypto) !== true) {
                throw new RuntimeException('handshake failed');
            }
            $hs = 1;
        }
        $in = function (int $n) use ($s, &$bytes): string {
            $d = read_n($s, $n);
            $bytes += $n;
            return $d;
        };
        for (;;) {                                // handshake: 'N' to each step
            $len = unpack('N', $in(4))[1];
            if (unpack('n', substr($in($len - 4), 0, 2))[1] === 1000) break;
            fwrite($s, 'N');
        }
        fwrite($s, "R\0\0\0\0" . fr_z());          // AUTH_REQ_OK + ready
        for (;;) {                                // every query: bare ReadyForQuery
            $in(5);
            while ($in(1) !== "\0");
            fwrite($s, fr_z());
        }
    } catch (RuntimeException $e) {
        $eof = $e->getMessage() === 'client closed' ? 1 : 0;
        file_put_contents($report, "hs=$hs bytes=$bytes eof=$eof");
        exit(0);
    }
}

/* Run one client against a fresh fake appliance. */
function run(string $pem, int $crypto, string $ciphers, int $level, bool $require): array
{
    global $lib;
    $srv = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
    if (!$srv) throw new RuntimeException($errstr);
    $port = (int) substr(strrchr(stream_socket_get_name($srv, false), ':'), 1);
    $report = sys_get_temp_dir() . '/swp134_' . getmypid() . '_' . $port . '.rep';
    @unlink($report);
    $pid = pcntl_fork();
    if ($pid === 0) {
        fake_server($srv, $pem, $crypto, $ciphers, $report);
    }
    fclose($srv);
    $cmd = [PHP_BINARY, '-d', 'ffi.enable=1', __FILE__, '--client', (string) $port,
            (string) $level, $require ? '1' : '0'];
    $p = proc_open($cmd, [1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $pipes,
                   null, ['SMARTWIRE_LIB' => $lib] + getenv());
    $stdout = stream_get_contents($pipes[1]);
    $stderr = stream_get_contents($pipes[2]);
    proc_close($p);
    pcntl_waitpid($pid, $status);
    $r = json_decode($stdout, true) ?? ['connected' => false, 'error' => "client crashed: $stdout"];
    $r['stderr'] = $stderr;
    $r['warnings'] = substr_count($stderr, 'TLS session without forward secrecy');
    preg_match('/hs=(\d) bytes=(\d+) eof=(\d)/', (string) @file_get_contents($report), $m);
    $r['hs'] = (int) ($m[1] ?? -1);
    $r['bytes'] = (int) ($m[2] ?? -1);
    $r['eof'] = (int) ($m[3] ?? -1);
    @unlink($report);
    return $r;
}

$TLS12 = STREAM_CRYPTO_METHOD_TLSv1_2_SERVER;
$RSA_KX = 'AES256-SHA256:@SECLEVEL=0';
$ECDHE = 'ECDHE-RSA-AES256-GCM-SHA384';

try {
    /* 1. default: RSA key exchange connects, one warning, tlsInfo says so */
    $r = run($pem, $TLS12, $RSA_KX, 2, false);
    check($r['connected'], 'rsa_kx connects by default (' . ($r['error'] ?? '') . ')');
    check($r['warnings'] === 1, "exactly one WARNING on stderr (got {$r['warnings']})");
    check(str_contains($r['stderr'], '(TLSv1.2 AES256-SHA256)'), 'the warning names protocol and cipher');
    check(($r['tls'] ?? null) === ['protocol' => 'TLSv1.2', 'cipher' => 'AES256-SHA256',
                                   'forward_secret' => false],
          'tlsInfo(): ' . json_encode($r['tls'] ?? null));
    check(array_key_exists('tls_after_close', $r) && $r['tls_after_close'] === null,
          'tlsInfo() is null after close');
    check($r['hs'] === 1 && $r['bytes'] > 0, "the fake server counts accepted auth bytes ({$r['bytes']})");

    /* 2. ECDHE: no warning, forward_secret true */
    $r = run($pem, $TLS12, $ECDHE, 2, false);
    check($r['connected'] && $r['warnings'] === 0 && ($r['tls']['forward_secret'] ?? null) === true,
          'ecdhe: no warning, forward_secret true (' . json_encode($r['tls'] ?? null) . ')');

    /* 3. requireForwardSecrecy refuses RSA key exchange before authentication */
    $r = run($pem, $TLS12, $RSA_KX, 3, true);
    check(!$r['connected'], 'requireForwardSecrecy refuses rsa_kx');
    check(str_contains((string) $r['error'], 'TLSv1.2') && str_contains((string) $r['error'], 'AES256-SHA256')
          && str_contains((string) $r['error'], 'forward secrecy'),
          'the error names protocol and cipher: ' . $r['error']);
    check($r['hs'] === 1 && $r['bytes'] === 0,
          "no byte after the handshake: no user name, no password (hs={$r['hs']} bytes={$r['bytes']})");

    /* 4. requireForwardSecrecy accepts ECDHE, and it demands TLS (amendments
     * 1 and 2): at level 0 it asks for TLS; a server that declines TLS is
     * refused before any login byte, and the socket is closed (EOF) */
    $r = run($pem, $TLS12, $ECDHE, 3, true);
    check($r['connected'], 'requireForwardSecrecy accepts ecdhe (' . ($r['error'] ?? '') . ')');
    $r = run($pem, $TLS12, $ECDHE, 0, true);
    check($r['connected'] && ($r['tls']['forward_secret'] ?? null) === true,
          'securityLevel 0 + requireForwardSecrecy asks for TLS and connects (' . ($r['error'] ?? '') . ')');
    $r = run($pem, 0, '', 0, true);
    check(!$r['connected'] && str_contains((string) $r['error'], 'require_forward_secrecy needs a TLS session')
          && $r['bytes'] === 0 && $r['eof'] === 1,
          "server declines TLS: refused, no login byte, EOF at the server (bytes={$r['bytes']} eof={$r['eof']}) "
          . $r['error']);
    $r = run($pem, 0, '', 0, false);
    check($r['connected'] && $r['tls'] === null && $r['warnings'] === 0,
          'cleartext without the option: connects as before, tlsInfo() is null (' . ($r['error'] ?? '') . ')');

    /* 5. (#179) a TLS 1.0-only server is refused, and gets nothing */
    $r = run($pem, STREAM_CRYPTO_METHOD_TLSv1_0_SERVER, 'AES256-SHA:@SECLEVEL=0', 2, false);
    check(!$r['connected'] && str_contains((string) $r['error'], 'TLS handshake failed')
          && str_contains((string) $r['error'], 'enable_tls_v12') && $r['bytes'] <= 0,
          'TLS 1.0-only server refused (' . $r['error'] . ')');

    /* 6. (#134 review) an older libsmartwire gives a clear error, not a bare
     * FFI "Failed resolving C function". A stub library stands in for it: it
     * has smartwire_libversion() and nothing else. The main process has not
     * loaded the binding yet (every connect above ran in a child). */
    $stubDir = sys_get_temp_dir() . '/swp134_stub_' . getmypid();
    @mkdir($stubDir, 0700);
    file_put_contents("$stubDir/stub.c", 'const char *smartwire_libversion(void) { return "0.2.7"; }' . "\n");
    exec('cc -shared -fPIC -o ' . escapeshellarg("$stubDir/libold.so") . ' '
         . escapeshellarg("$stubDir/stub.c") . ' 2>&1', $ccOut, $ccRc);
    check($ccRc === 0, 'build the old-library stub (' . implode(' ', $ccOut) . ')');
    if ($ccRc === 0) {
        $msg = '';
        try {
            SmartWire::connect('127.0.0.1', 'DB', 'u', 'p', 1, 0, "$stubDir/libold.so");
        } catch (SmartWireException $e) {
            $msg = $e->getMessage();
        } catch (Throwable $e) {
            $msg = get_class($e) . ': ' . $e->getMessage();
        }
        check(str_contains($msg, 'is too old') && str_contains($msg, 'version 0.2.7')
              && str_contains($msg, SmartWire::MIN_LIBRARY_VERSION . ' or later'),
              "old library: clear SmartWireException ($msg)");
    }

    /* 7. (0.2.8) a library that has every bound function except
     * smartwire_set_query_timeout (#188) gives the same clear error and
     * names that function. The stub exports every other CDEF name; FFI only
     * resolves the symbols, so the stub bodies are never called. */
    $cdef = (new ReflectionClassConstant(SmartWire::class, 'CDEF'))->getValue();
    preg_match_all('/\b(smartwire_[a-z0-9_]+)\s*\(/', $cdef, $fm);
    $names = array_values(array_unique($fm[1]));
    check(in_array('smartwire_set_query_timeout', $names, true),
          'CDEF binds smartwire_set_query_timeout');
    $src = 'const char *smartwire_libversion(void) { return "0.2.7"; }' . "\n";
    foreach ($names as $n) {
        if ($n !== 'smartwire_libversion' && $n !== 'smartwire_set_query_timeout') {
            $src .= "void $n(void) {}\n";
        }
    }
    file_put_contents("$stubDir/stub2.c", $src);
    $ccOut = [];
    exec('cc -shared -fPIC -o ' . escapeshellarg("$stubDir/libnotimeout.so") . ' '
         . escapeshellarg("$stubDir/stub2.c") . ' 2>&1', $ccOut, $ccRc);
    check($ccRc === 0, 'build the no-timeout stub (' . implode(' ', $ccOut) . ')');
    if ($ccRc === 0) {
        $msg = '';
        try {
            SmartWire::connect('127.0.0.1', 'DB', 'u', 'p', 1, 0, "$stubDir/libnotimeout.so");
        } catch (SmartWireException $e) {
            $msg = $e->getMessage();
        } catch (Throwable $e) {
            $msg = get_class($e) . ': ' . $e->getMessage();
        }
        check(str_contains($msg, 'is too old') && str_contains($msg, 'version 0.2.7')
              && str_contains($msg, 'no smartwire_set_query_timeout()')
              && str_contains($msg, SmartWire::MIN_LIBRARY_VERSION . ' or later'),
              "library without smartwire_set_query_timeout: clear SmartWireException ($msg)");
    }
    /* 8. (0.2.9, #257) a 0.2.8 library has every other bound function but not
     * smartwire_connect_opts2. The binding passes the size of the struct to
     * that function, so an old library must be refused with the same clear
     * error, which names the function and the minimum version. */
    check(in_array('smartwire_connect_opts2', $names, true), 'CDEF binds smartwire_connect_opts2');
    $src = 'const char *smartwire_libversion(void) { return "0.2.8"; }' . "\n";
    foreach ($names as $n) {
        if ($n !== 'smartwire_libversion' && $n !== 'smartwire_connect_opts2') {
            $src .= "void $n(void) {}\n";
        }
    }
    file_put_contents("$stubDir/stub3.c", $src);
    $ccOut = [];
    exec('cc -shared -fPIC -o ' . escapeshellarg("$stubDir/libnoopts2.so") . ' '
         . escapeshellarg("$stubDir/stub3.c") . ' 2>&1', $ccOut, $ccRc);
    check($ccRc === 0, 'build the no-opts2 stub (' . implode(' ', $ccOut) . ')');
    if ($ccRc === 0) {
        $msg = '';
        try {
            SmartWire::connect('127.0.0.1', 'DB', 'u', 'p', 1, 0, "$stubDir/libnoopts2.so");
        } catch (SmartWireException $e) {
            $msg = $e->getMessage();
        } catch (Throwable $e) {
            $msg = get_class($e) . ': ' . $e->getMessage();
        }
        check(str_contains($msg, 'is too old') && str_contains($msg, 'version 0.2.8')
              && str_contains($msg, 'no smartwire_connect_opts2()')
              && str_contains($msg, SmartWire::MIN_LIBRARY_VERSION . ' or later'),
              "library without smartwire_connect_opts2: clear SmartWireException ($msg)");
    }
    @unlink("$stubDir/libnoopts2.so");
    @unlink("$stubDir/stub3.c");
    @unlink("$stubDir/libnotimeout.so");
    @unlink("$stubDir/stub2.c");
    @unlink("$stubDir/libold.so");
    @unlink("$stubDir/stub.c");
    @rmdir($stubDir);
} finally {
    @unlink($pem);
}

if ($failed) {
    fwrite(STDERR, "$failed FAILED\n");
    exit(1);
}
echo "ALL OK\n";
