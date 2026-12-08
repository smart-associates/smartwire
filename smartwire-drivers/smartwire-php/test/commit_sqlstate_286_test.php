<?php
/*
 * Offline test for #286: getSqlState() names the SQLSTATE of every
 * transaction error text that libsmartwire writes.
 *
 * libsmartwire 0.2.9 (#251, #282) writes three new COMMIT texts:
 *  - "the transaction was rolled back, not committed: the server answered
 *    COMMIT with ROLLBACK (SQLSTATE 40000)" (a fixed text)
 *  - "the transaction was rolled back, not committed: the server ignored
 *    COMMIT (SQLSTATE 40000): <the NPS notice>" (a variable tail)
 *  - "commit outcome unknown: the answer to COMMIT broke off
 *    (SQLSTATE 08007): <the cause>" (a variable tail)
 * Before the fix, DRIVER_SQLSTATES matched whole fixed texts only, so the
 * two texts with a tail gave getSqlState() null: a caller could not tell
 * "rolled back" from "outcome unknown".
 *
 * A forked fake appliance on 127.0.0.1 answers each SQL text with the frames
 * that NPS sends. A server error that copies a driver text must still give
 * null: NPS errors start with "ERROR:".
 *
 * Needs ext-ffi, ext-pcntl and a built libsmartwire: SMARTWIRE_LIB, or
 * ../../smartwire-c/build/libsmartwire.so (`make -C smartwire-c all`).
 * Run: php -d ffi.enable=1 smartwire-php/test/commit_sqlstate_286_test.php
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

// The notice that NPS 7.2 and 11.2 send with the tag COMMIT when the server
// rolled the transaction back (#282).
const IGNORED = "NOTICE:  transaction is aborted, COMMIT ignored; now accepting queries\n";
// A marker for a broken answer: the server sends half a frame and closes.
const BREAK_OFF = "\0BREAK";

function script(): array
{
    return [
        'BEGIN' => fr_s('C', 'BEGIN') . fr_z(),
        'SELECT 1/0' => fr_s('E', "ERROR:  Divide by 0\n") . fr_z(),
        'ROLLBACK' => fr_s('C', 'ROLLBACK') . fr_z(),
        // #251: the server answers COMMIT with ROLLBACK
        'COMMIT' => fr_s('C', 'ROLLBACK') . fr_z(),
        // #282: the server answers COMMIT with COMMIT and the "ignored" notice
        'COMMIT WORK' => fr_s('N', IGNORED) . fr_s('C', 'COMMIT') . fr_z(),
        // #251: the answer to COMMIT breaks off
        'END' => BREAK_OFF,
        // server errors that copy a driver text: no SQLSTATE
        'SPOOF 40000' => fr_s('E', "ERROR:  the transaction was rolled back, not committed: the server ignored COMMIT (SQLSTATE 40000): x\n") . fr_z(),
        'SPOOF 08007' => fr_s('E', "ERROR:  commit outcome unknown: the answer to COMMIT broke off (SQLSTATE 08007): x\n") . fr_z(),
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
    return [SmartWire::connect('127.0.0.1', 'DB', 'u286', 'dummy', $port, 0, $lib), $pid];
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
    /* ---- 1. 40000: the server answered COMMIT with ROLLBACK (fixed text) ---- */
    $nz->query('BEGIN');
    $e = raises(fn() => $nz->query('COMMIT'));
    check($e !== null && str_contains($e->getMessage(), 'answered COMMIT with ROLLBACK')
          && $e->getSqlState() === '40000',
          'COMMIT answered with ROLLBACK gives SQLSTATE 40000 (' . msg($e) . ')');

    /* ---- 2. 40000: the server ignored COMMIT (notice in the tail) ---- */
    $nz->query('BEGIN');
    $e = raises(fn() => $nz->query('COMMIT WORK'));
    check($e !== null && str_contains($e->getMessage(), 'COMMIT ignored')
          && $e->getSqlState() === '40000',
          'COMMIT ignored by the server gives SQLSTATE 40000 (' . msg($e) . ')');

    /* ---- 3. 25P02: a statement in a failed transaction (unchanged) ---- */
    $nz->query('BEGIN');
    raises(fn() => $nz->query('SELECT 1/0'));
    $e = raises(fn() => $nz->query('SELECT 42'));
    check($e !== null && $e->getSqlState() === '25P02', 'a statement in a failed transaction gives 25P02 (' . msg($e) . ')');
    $e = raises(fn() => $nz->query('COMMIT'));
    check($e !== null && $e->getSqlState() === '40000', 'COMMIT of a failed transaction gives 40000 (' . msg($e) . ')');

    /* ---- 4. a server error that copies a driver text gives no SQLSTATE ---- */
    foreach (['SPOOF 40000', 'SPOOF 08007'] as $sql) {
        $e = raises(fn() => $nz->query($sql));
        check($e !== null && $e->getSqlState() === null, "$sql: a server error gives no SQLSTATE (" . msg($e) . ')');
    }

    /* ---- 5. 08007: the answer to COMMIT broke off (cause in the tail) ---- */
    $nz->query('BEGIN');
    $e = raises(fn() => $nz->query('END'));
    check($e !== null && str_starts_with($e->getMessage(), 'commit outcome unknown')
          && $e->getSqlState() === '08007',
          'a broken answer to COMMIT gives SQLSTATE 08007 (' . msg($e) . ')');
} finally {
    finish($nz, $pid);
}

if ($failed) {
    fwrite(STDERR, "$failed check(s) FAILED\n");
    exit(1);
}
echo "ALL OK\n";
