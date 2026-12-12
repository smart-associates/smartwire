<?php
/*
 * Offline regression test for #48: the PHP binding must reach the C
 * driver's local_data_dir containment.
 *
 * A forked fake appliance on 127.0.0.1 completes the handshake, then answers
 * the test query with an external-table LOAD ('l') frame that names a dummy
 * file OUTSIDE the allowed directory. With localDataDir set, libsmartwire
 * must refuse it: the query throws the containment error and the server
 * receives no file bytes. The control run without localDataDir proves that
 * the fake server really triggers the upload.
 *
 * Needs ext-ffi, ext-pcntl and a built libsmartwire: SMARTWIRE_LIB, or
 * ../../smartwire-c/build/libsmartwire.so (`make -C smartwire-c all`).
 * Run: php -d ffi.enable=1 smartwire-php/test/local_data_dir_test.php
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
    fwrite(STDERR, "FAIL: libsmartwire not found at $lib; run `make -C smartwire-drivers/smartwire-c all` or set SMARTWIRE_LIB\n");
    exit(1);
}
if (!function_exists('pcntl_fork')) {
    fwrite(STDERR, "FAIL: ext-pcntl is required for the fake server\n");
    exit(1);
}

$base = sys_get_temp_dir() . '/sw48_' . getmypid();
@mkdir("$base/allowed", 0700, true);
@mkdir("$base/outside", 0700, true);
$secret = "$base/outside/secret.dat";
file_put_contents($secret, "DUMMY-SECRET-123\n");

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

/* Fake appliance for one connection. Writes what the client uploaded to $log. */
function fake_server($srv, string $path, string $log): void
{
    $s = stream_socket_accept($srv, 10);
    if (!$s) exit(2);
    $z = 'Z' . str_repeat("\0", 8);           // ReadyForQuery: marker + int32 0
    // handshake: 'N' to each step, then AUTH_REQ_OK (password not needed)
    for (;;) {
        $len = unpack('N', read_n($s, 4))[1];
        $p = read_n($s, $len - 4);
        $op = unpack('n', substr($p, 0, 2))[1];
        if ($op === 1000) break;
        fwrite($s, 'N');
    }
    fwrite($s, "R\0\0\0\0" . $z);
    $uploaded = '';
    for (;;) {
        // query: 'P' + 4 x 0xFF + sql + NUL
        $q = read_n($s, 5);
        $sql = '';
        while (($ch = read_n($s, 1)) !== "\0") $sql .= $ch;
        // session bootstrap (#1024: CLIENT_VERSION, nz_encoding, DateStyle):
        // every SET statement gets a bare ReadyForQuery
        if (stripos($sql, 'set ') === 0) { fwrite($s, $z); continue; }
        // external-table LOAD frame: 'l' marker, pad, name NUL, host version, format, block size
        fwrite($s, 'l' . "\0\0\0\0" . "\0\0\0\0" . $path . "\0"
                   . pack('N', 1) . pack('N', 0) . pack('N', 16384));
        read_n($s, 4);                            // client version
        for (;;) {
            $t = unpack('N', read_n($s, 4))[1];
            if ($t === 1) {                       // EXTAB_DATA
                $n = unpack('N', read_n($s, 4))[1];
                $uploaded .= read_n($s, $n);
            } else {
                break;                            // DONE or ERROR
            }
        }
        fwrite($s, $z);
        break;
    }
    file_put_contents($log, $uploaded);
    while (!feof($s) && fread($s, 4096) !== '') {}
    exit(0);
}

/* Returns [query exception message or null, bytes the server received]. */
function attempt(string $lib, string $path, ?string $dir, string $base): array
{
    $srv = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
    if (!$srv) throw new RuntimeException($errstr);
    $port = (int) substr(strrchr(stream_socket_get_name($srv, false), ':'), 1);
    $log = "$base/server.log";
    @unlink($log);
    $pid = pcntl_fork();
    if ($pid === 0) {
        fake_server($srv, $path, $log);
    }
    fclose($srv);
    $err = null;
    try {
        $nz = SmartWire::connect('127.0.0.1', 'DB', 'u48', 'dummy', $port, 0, $lib, $dir);
        try {
            $nz->query("INSERT INTO t SELECT * FROM EXTERNAL '$path' USING (REMOTESOURCE 'odbc')");
        } catch (SmartWireException $e) {
            $err = $e->getMessage();
        }
        $nz->close();
    } catch (SmartWireException $e) {
        $err = 'connect: ' . $e->getMessage();
    }
    pcntl_waitpid($pid, $status);
    return [$err, is_file($log) ? file_get_contents($log) : null];
}

try {
    // control: no containment -> the file is uploaded
    [$err, $got] = attempt($lib, $secret, null, $base);
    check($err === null && $got === "DUMMY-SECRET-123\n",
          'control: without localDataDir the server-named file is uploaded');

    // containment on: refused, nothing uploaded
    [$err, $got] = attempt($lib, $secret, "$base/allowed", $base);
    check($err !== null && str_contains($err, 'containment'),
          "localDataDir refuses a path outside it ($err)");
    check($got === '', 'no file bytes reached the server');

    // containment on, path inside: allowed
    $inside = "$base/allowed/ok.dat";
    file_put_contents($inside, "INSIDE\n");
    [$err, $got] = attempt($lib, $inside, "$base/allowed", $base);
    check($err === null && $got === "INSIDE\n", 'localDataDir allows a path inside it');

    // NUL in localDataDir is refused before any C call
    try {
        SmartWire::connect('127.0.0.1', 'DB', 'u', 'p', 1, 0, $lib, "$base/allowed\0/x");
        check(false, 'NUL in localDataDir is refused');
    } catch (SmartWireException $e) {
        check(str_contains($e->getMessage(), 'NUL'), 'NUL in localDataDir is refused');
    }
} finally {
    foreach (["$base/allowed/ok.dat", $secret, "$base/server.log"] as $f) @unlink($f);
    @rmdir("$base/allowed"); @rmdir("$base/outside"); @rmdir($base);
}
echo "ALL OK\n";
