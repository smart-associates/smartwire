<?php
/*
 * Offline test for #656: through the PHP binding, an unload must not replace
 * an existing client file unless setUnloadOverwrite(true) is called.
 * A forked fake appliance answers the query with an external-table UNLOAD
 * ('u') frame that names the target file, sends one data block, and ends.
 *
 * Needs ext-ffi, ext-pcntl and a built libsmartwire (make -C smartwire-c all).
 * Run: php -d ffi.enable=1 smartwire-php/test/unload_overwrite_656_test.php
 */
require_once __DIR__ . '/../src/SmartWire.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;

function check(bool $ok, string $what): void
{
    if (!$ok) { fwrite(STDERR, "FAIL: $what\n"); exit(1); }
    echo "ok $what\n";
}

$lib = getenv('SMARTWIRE_LIB') ?: __DIR__ . '/../../smartwire-c/build/libsmartwire.so';
if (!is_file($lib)) { fwrite(STDERR, "FAIL: libsmartwire not found at $lib\n"); exit(1); }

function read_n($s, int $n): string
{
    $out = '';
    while (strlen($out) < $n) {
        $chunk = fread($s, $n - strlen($out));
        if ($chunk === false || $chunk === '') throw new RuntimeException('client closed');
        $out .= $chunk;
    }
    return $out;
}

function fake_server($srv, string $path): void
{
    $s = stream_socket_accept($srv, 10);
    if (!$s) exit(2);
    $z = 'Z' . str_repeat("\0", 8);
    for (;;) {
        $len = unpack('N', read_n($s, 4))[1];
        $p = read_n($s, $len - 4);
        if (unpack('n', substr($p, 0, 2))[1] === 1000) break;
        fwrite($s, 'N');
    }
    fwrite($s, "R\0\0\0\0" . $z);
    for (;;) {
        read_n($s, 5);
        $sql = '';
        while (($ch = read_n($s, 1)) !== "\0") $sql .= $ch;
        // session bootstrap (#1024: CLIENT_VERSION, nz_encoding, DateStyle):
        // every SET statement gets a bare ReadyForQuery
        if (stripos($sql, 'set ') === 0) { fwrite($s, $z); continue; }
        // 'u' marker, 4-byte header, 26 skipped bytes, int32 len, path; then 'U' data
        fwrite($s, 'u' . "\0\0\0\0" . str_repeat("\0", 26) . pack('N', strlen($path)) . $path);
        read_n($s, 4);                                   // client ack
        fwrite($s, 'U' . "\0\0\0\0" . "\0\0\0\0" . pack('N', 1) . pack('N', 4) . "NEW\n" . pack('N', 3));
        fwrite($s, $z);
        break;
    }
    while (!feof($s) && fread($s, 4096) !== '') {}
    exit(0);
}

function attempt(string $lib, string $path, bool $overwrite, bool $timestamp = false): ?string
{
    $srv = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
    $port = (int) substr(strrchr(stream_socket_get_name($srv, false), ':'), 1);
    $pid = pcntl_fork();
    if ($pid === 0) fake_server($srv, $path);
    fclose($srv);
    $err = null;
    try {
        $nz = SmartWire::connect('127.0.0.1', 'DB', 'u656', 'dummy', $port, 0, $lib);
        if ($overwrite) $nz->setUnloadOverwrite(true);
        if ($timestamp) $nz->setUnloadTimestamp(true);
        try {
            $nz->query("CREATE EXTERNAL TABLE '$path' USING (REMOTESOURCE 'odbc') AS SELECT 1");
        } catch (SmartWireException $e) {
            $err = $e->getMessage();
        }
        $nz->close();
    } catch (SmartWireException $e) {
        $err = 'connect: ' . $e->getMessage();
    }
    pcntl_waitpid($pid, $status);
    return $err;
}

$dir = sys_get_temp_dir() . '/sw656php_' . getmypid();
@mkdir($dir, 0700);
$target = "$dir/keep.txt";
try {
    file_put_contents($target, "PRECIOUS\n");
    $err = attempt($lib, $target, false);
    check($err !== null && str_contains($err, $target) && str_contains($err, 'setUnloadOverwrite(true)')
          && !str_contains($err, 'smartwire_set_unload_overwrite'),
          "existing file refused by default ($err)");
    check(file_get_contents($target) === "PRECIOUS\n", 'the existing file keeps its content');

    $err = attempt($lib, $target, true);
    check($err === null && file_get_contents($target) === "NEW\n",
          'setUnloadOverwrite(true) replaces the file');

    // With setUnloadOverwrite(true), a symlink is still refused.
    file_put_contents($target, "BEHIND\n");
    symlink($target, "$dir/lnk");
    $err = attempt($lib, "$dir/lnk", true);
    check($err !== null && file_get_contents($target) === "BEHIND\n",
          "setUnloadOverwrite(true) refuses a symlink ($err)");

    // setUnloadTimestamp(true): a taken name goes to NAME.YYYYMMDD-HHMMSS.
    file_put_contents($target, "OLD\n");
    $err = attempt($lib, $target, false, true);
    $stamped = glob("$target.*");
    check($err === null && file_get_contents($target) === "OLD\n" && count($stamped) === 1
          && preg_match('/\.\d{8}-\d{6}$/', $stamped[0]) && file_get_contents($stamped[0]) === "NEW\n",
          'setUnloadTimestamp(true) writes NAME.YYYYMMDD-HHMMSS (' . ($err ?? 'ok') . ')');
    foreach ($stamped as $f) unlink($f);

    $fresh = "$dir/new.txt";
    $err = attempt($lib, $fresh, false);
    check($err === null && file_get_contents($fresh) === "NEW\n", 'a new file is created');
} finally {
    foreach (glob("$dir/*") as $f) @unlink($f);
    @rmdir($dir);
}
echo "ALL OK\n";
