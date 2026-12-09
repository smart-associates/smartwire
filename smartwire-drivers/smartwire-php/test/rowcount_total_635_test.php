<?php
/*
 * Offline test for #635: execute() of a text with several statements gives
 * the TOTAL of its INSERT, UPDATE and DELETE counts (owner rule, as the Go
 * driver); a text with none of them gives the count of the last statement.
 * Before, execute() gave the count of the last statement that had one. The
 * count comes from libsmartwire (smartwire_update_count): this test fails
 * with a libsmartwire from before the #635 fix.
 *
 * A forked fake appliance answers fixed SQL texts with the frames that NPS
 * 7.2 and 11.2 send. Needs ext-ffi, ext-pcntl and a built libsmartwire:
 * SMARTWIRE_LIB, or ../../smartwire-c/build/libsmartwire.so.
 * Run: php -d ffi.enable=1 smartwire-php/test/rowcount_total_635_test.php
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
/* One SELECT statement: P, T with one INT4 column, D with one value, C. */
function fr_select(string $col, string $val): string
{
    $t = "\0\1" . $col . "\0" . "\0\0\0\x17" . str_repeat("\0", 7);
    $d = "\x80" . pack('N', strlen($val) + 4) . $val;
    return fr_s('P', 'blank') . fr('T', $t) . fr('D', $d) . fr_s('C', 'SELECT');
}

function script(): array
{
    return [
        'INSERT 3; UPDATE 2; SELECT 1' => fr_s('C', 'INSERT 0 3') . fr_s('C', 'UPDATE 2')
            . fr_select('A', '1') . fr_z(),
        'DELETE 4; INSERT 1' => fr_s('C', 'DELETE 4') . fr_s('C', 'INSERT 0 1') . fr_z(),
        'CREATE; SELECT' => fr_s('C', 'CREATE TABLE') . fr_select('A', '5') . fr_z(),
        'UPDATE 2' => fr_s('C', 'UPDATE 2') . fr_z(),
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

/* Fake appliance for one connection; appends each SQL text it receives to $log. */
function fake_server($srv, string $log): void
{
    $s = stream_socket_accept($srv, 10);
    if (!$s) exit(2);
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
            file_put_contents($log, $sql . "\n", FILE_APPEND);
            fwrite($s, $script[$sql] ?? fr_z());
        }
    } catch (RuntimeException $e) {
        exit(0);                                  // client closed
    }
}

/* Connect to a fresh fake server. Returns [SmartWire, pid, log path]. */
function open(string $lib): array
{
    $srv = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
    if (!$srv) throw new RuntimeException($errstr);
    $port = (int) substr(strrchr(stream_socket_get_name($srv, false), ':'), 1);
    $log = sys_get_temp_dir() . '/swp635_' . getmypid() . '_' . $port . '.log';
    @unlink($log);
    $pid = pcntl_fork();
    if ($pid === 0) {
        fake_server($srv, $log);
    }
    fclose($srv);
    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u635', 'dummy', $port, 0, $lib);
    return [$nz, $pid, $log];
}
function finish(SmartWire $nz, int $pid, string $log): void
{
    $nz->close();
    pcntl_waitpid($pid, $status);
    @unlink($log);
}
/* The SQL texts the server received since the call to mark(). */
function sent_since(string $log, int $mark): array
{
    $lines = is_file($log) ? explode("\n", rtrim(file_get_contents($log), "\n")) : [];
    return array_slice($lines, $mark);
}
function mark(string $log): int
{
    return is_file($log) ? count(explode("\n", rtrim(file_get_contents($log), "\n"))) : 0;
}
/* Run $fn; return the SmartWireException it throws, or null. */
function raises(callable $fn): ?SmartWireException
{
    try {
        $fn();
    } catch (SmartWireException $e) {
        return $e;
    }
    return null;
}


[$nz, $pid, $log] = open($lib);
try {
    check($nz->execute('INSERT 3; UPDATE 2; SELECT 1') === 5, 'insert 3 + update 2 + select: execute() gives 5');
    check($nz->updateCount() === 5, 'updateCount() gives the total 5');
    check($nz->execute('DELETE 4; INSERT 1') === 5, 'delete 4 + insert 1: execute() gives 5');
    check($nz->execute('CREATE; SELECT') === 0, 'no DML: the last statement count (none) gives 0');
    check($nz->execute('UPDATE 2') === 2, 'one UPDATE keeps its count');
} finally {
    finish($nz, $pid, $log);
}
exit($failed > 0 ? 1 : 0);
