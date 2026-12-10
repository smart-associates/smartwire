<?php
/*
 * Offline test for #817: getSqlState() gives the SQLSTATE of a server error
 * from the libsmartwire rules (error-rules.json): 42P01 for a missing table,
 * 22012 for divide by 0, null when no rule matches. The server text in the
 * message is unchanged. The driver codes (#175, #286) keep working.
 * A forked fake appliance on 127.0.0.1 answers each SQL text with NPS frames.
 *
 * Needs ext-ffi, ext-pcntl and a built libsmartwire: SMARTWIRE_LIB, or
 * ../../smartwire-c/build/libsmartwire.so (`make -C smartwire-c all`).
 * Run: php -d ffi.enable=1 smartwire-php/test/sqlstate_817_test.php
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

const BREAK_OFF = "\0BREAK";
function script(): array
{
    return [
        'MISSING' => fr_s('E', "ERROR:  relation does not exist SWTEST.ADMIN.NO_SUCH_TAB_XYZ\n") . fr_z(),
        'DIV' => fr_s('E', "ERROR:  Divide by 0\n") . fr_z(),
        'UNKNOWN' => fr_s('E', "ERROR:  something no rule knows\n") . fr_z(),
        'BEGIN' => fr_s('C', 'BEGIN') . fr_z(),
        'ROLLBACK' => fr_s('C', 'ROLLBACK') . fr_z(),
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
            fwrite($s, $answer);
        }
    } catch (RuntimeException $e) {
        exit(0);                                  // client closed
    }
}

function open(string $lib): array
{
    $srv = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
    if (!$srv) throw new RuntimeException($errstr);
    $port = (int) substr(strrchr(stream_socket_get_name($srv, false), ':'), 1);
    $pid = pcntl_fork();
    if ($pid === 0) {
        fake_server($srv);
    }
    fclose($srv);
    return [SmartWire::connect('127.0.0.1', 'DB', 'u816', 'dummy', $port, 0, $lib), $pid];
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
try {
    $e = raises(fn() => $nz->query('MISSING'));
    check($e !== null && $e->getSqlState() === '42P01', 'missing table: 42P01 (' . msg($e) . ')');
    check($e !== null && str_starts_with($e->getMessage(),
          'ERROR:  relation does not exist SWTEST.ADMIN.NO_SUCH_TAB_XYZ'), 'missing table: the text is unchanged');
    $e = raises(fn() => $nz->queryMulti('DIV'));
    check($e !== null && $e->getSqlState() === '22012', 'queryMulti divide by 0: 22012 (' . msg($e) . ')');
    $e = raises(fn() => $nz->queryParams('DIV', []));
    check($e !== null && $e->getSqlState() === '22012', 'queryParams divide by 0: 22012 (' . msg($e) . ')');
    $e = raises(fn() => $nz->query('UNKNOWN'));
    check($e !== null && $e->getSqlState() === null, 'no rule matches: null, never a guess (' . msg($e) . ')');
    $nz->query('BEGIN');
    raises(fn() => $nz->query('DIV'));
    $e = raises(fn() => $nz->query('SELECT 2'));
    check($e !== null && $e->getSqlState() === '25P02', 'driver code 25P02 still works (' . msg($e) . ')');
    $nz->query('ROLLBACK');
} finally {
    finish($nz, $pid);
}

if ($failed) {
    fwrite(STDERR, "sqlstate_817_test.php: $failed FAILED\n");
    exit(1);
}
echo "sqlstate_817_test.php: all passed\n";
