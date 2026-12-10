<?php
/*
 * Offline test for #175: the PHP binding exposes the libsmartwire 0.2.8
 * (#153) API: every result of a multi-statement SQL text, the notices of the
 * last call, the transaction status, and SQLSTATE 25P02 / 40000 for a failed
 * transaction. A notice handler that throws must not change any of that.
 *
 * A forked fake appliance on 127.0.0.1 answers a fixed script of SQL texts
 * with the frames that NPS 7.2 and 11.2 send (the same script as
 * smartwire-c/test/protocol_sync_test.c). Unknown SQL (the session
 * bootstrap) gets a bare ReadyForQuery. The server writes each SQL text it
 * receives to a log, so the test can prove what was NOT sent.
 *
 * Needs ext-ffi, ext-pcntl and a built libsmartwire: SMARTWIRE_LIB, or
 * ../../smartwire-c/build/libsmartwire.so (`make -C smartwire-c all`).
 * Run: php -d ffi.enable=1 smartwire-php/test/multi_result_test.php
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

const ABORT_NOTICE = "NOTICE:  current transaction is aborted, queries ignored until end of transaction block\n";
const PLAN = "NOTICE:  QUERY PLAN:\n\n\n\nQUERY PLANTEXT:\n\nResult (cost=0.0..0.0 rows=0 width=0 conf=0)\n\n\n\n";

function script(): array
{
    return [
        'SELECT 42' => fr_select('?COLUMN?', '42') . fr_z(),
        'SELECT 43' => fr_select('?COLUMN?', '43') . fr_z(),
        'SELECT 1 AS x; SELECT 2 AS y' => fr_select('X', '1') . fr_select('Y', '2') . fr_z(),
        'SELECT 1; SELECT 1/0; SELECT 3' => fr_select('?COLUMN?', '1')
            . fr_s('E', "ERROR:  Divide by 0\n") . fr_z(),
        'CREATE TABLE SWP175_T (a int); INSERT INTO SWP175_T VALUES (1)' =>
            fr_s('C', 'CREATE TABLE') . fr_s('C', 'INSERT 0 1') . fr_z(),
        '-- c' => fr_z(),
        'SELECT 7 AS s; COMMIT' => fr_select('S', '7') . fr_s('C', 'COMMIT') . fr_z(),
        'INSERT INTO SWP175_T VALUES (1); SELECT 8 AS s' => fr_s('C', 'INSERT 0 1')
            . fr_select('S', '8') . fr_z(),
        'BEGIN' => fr_s('C', 'BEGIN') . fr_z(),
        'SELECT 1/0' => fr_s('E', "ERROR:  Divide by 0\n") . fr_z(),
        // a server error whose text carries user data that looks like a driver SQLSTATE
        'SPOOF 25P02' => fr_s('E', "ERROR:  bad value 'x (SQLSTATE 25P02)' for column A\n") . fr_z(),
        'SPOOF 40000' => fr_s('E', "ERROR:  the transaction was rolled back, not committed: a statement in it failed (SQLSTATE 40000)\n") . fr_z(),
        'SELECT 5' => fr_s('N', ABORT_NOTICE) . fr_s('C', '*ABORT STATE*') . fr_z(),
        'COMMIT' => fr_s('C', 'COMMIT') . fr_z(),
        'ROLLBACK' => fr_s('C', 'ROLLBACK') . fr_z(),
        'SELECT 6' => fr_s('C', '*ABORT STATE*') . fr_z(),
        'EXPLAIN SELECT 1' => fr_s('N', PLAN) . fr_s('C', 'EXPLAIN') . fr_z(),
        'SHOW DATESTYLE' => fr_s('N', "NOTICE:  Output style is ISO, substyle is US\n")
            . fr_s('C', 'SHOW VARIABLE') . fr_z(),
        'BEGIN; NOTICE THEN ERROR' => fr_s('C', 'BEGIN') . fr_s('N', "NOTICE:  before the error\n")
            . fr_s('E', "ERROR:  Divide by 0\n") . fr_z(),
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
    $log = sys_get_temp_dir() . '/swp175_' . getmypid() . '_' . $port . '.log';
    @unlink($log);
    $pid = pcntl_fork();
    if ($pid === 0) {
        fake_server($srv, $log);
    }
    fclose($srv);
    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u175', 'dummy', $port, 0, $lib);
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

/* ---- 1. multi-statement results ---- */
[$nz, $pid, $log] = open($lib);
try {
    $res = $nz->queryMulti('SELECT 1 AS x; SELECT 2 AS y');
    check(count($res) === 2, 'queryMulti gives one result per statement (' . count($res) . ')');
    check($res[0]->getRows() === [['X' => '1']] && $res[1]->getRows() === [['Y' => '2']],
          'queryMulti results are in statement order');
    check($res[0]->getColumns() === ['X'] && $res[1]->getColumns() === ['Y'], 'each result has its own columns');
    check($res[0]->getTag() === 'SELECT' && $res[1]->getTag() === 'SELECT', 'each result has its command tag');

    $res = $nz->queryMulti('CREATE TABLE SWP175_T (a int); INSERT INTO SWP175_T VALUES (1)');
    check(count($res) === 2 && $res[0]->getTag() === 'CREATE TABLE' && $res[1]->getTag() === 'INSERT 0 1',
          'DDL and DML statements give their tags');
    check($res[0]->getUpdateCount() === -1 && $res[1]->getUpdateCount() === 1,
          'each result has its own update count');
    check($res[0]->getRows() === [] && $res[1]->getColumns() === [], 'DDL/DML results have no rows and no columns');

    $e = raises(fn() => $nz->queryMulti('SELECT 1; SELECT 1/0; SELECT 3'));
    check($e !== null && str_contains($e->getMessage(), 'Divide by 0'),
          'an error in statement 2 raises the server error');
    check($e !== null && count($e->getResults()) === 1 && $e->getResults()[0]->getRows() === [['?COLUMN?' => '1']],
          'the results before the failed statement stay readable on the exception');
    check($nz->query('SELECT 42') === [['?COLUMN?' => '42']], 'the connection is in step after the error');

    $res = $nz->queryMulti('-- c');
    check(count($res) === 1 && $res[0]->getTag() === null && $res[0]->getRows() === [],
          'comment-only SQL gives one empty result with no tag');

    // existing query(): a multi-statement text gives the LAST result (C #153)
    check($nz->query('SELECT 1 AS x; SELECT 2 AS y') === [['Y' => '2']],
          'query() of a multi-statement text gives the last result with rows');
    check($nz->query('SELECT 7 AS s; COMMIT') === [['S' => '7']],
          'query() gives the SELECT rows, not the later COMMIT');
    $rows = $nz->query('INSERT INTO SWP175_T VALUES (1); SELECT 8 AS s');
    check($rows === [['S' => '8']] && $nz->updateCount() === 1,
          'query() of INSERT; SELECT gives the rows and the INSERT count');

    $m = mark($log);
    $e = raises(fn() => $nz->queryMulti('   '));
    check($e !== null && sent_since($log, $m) === [], 'blank SQL is refused and nothing is sent');
    $e = raises(fn() => $nz->query(''));
    check($e !== null && $e->getSqlState() === null && sent_since($log, $m) === [],
          'query("") throws and nothing is sent');

    $e = raises(fn() => $nz->query('SPOOF 25P02'));
    check($e !== null && str_contains($e->getMessage(), 'SQLSTATE 25P02') && $e->getSqlState() === null,
          'a server error that contains "SQLSTATE 25P02" gives no SQLSTATE');
    $e = raises(fn() => $nz->queryMulti('SPOOF 40000'));
    check($e !== null && $e->getSqlState() === null,
          'a server error that copies the driver 40000 text gives no SQLSTATE');
    check($nz->transactionStatus() === SmartWire::TX_IDLE, 'a spoofed SQLSTATE does not change the state');
    check($nz->query('SELECT 43') === [['?COLUMN?' => '43']], 'the next query gets its own answer');
} finally {
    finish($nz, $pid, $log);
}

/* ---- 2. notices ---- */
[$nz, $pid, $log] = open($lib);
try {
    check($nz->notices() === [], 'no notices before the first call');
    $nz->query('EXPLAIN SELECT 1');
    check($nz->notices() === [PLAN], 'EXPLAIN gives its plan as a notice');
    $nz->queryMulti('SHOW DATESTYLE');
    check($nz->notices() === ["NOTICE:  Output style is ISO, substyle is US\n"], 'SHOW gives its answer as a notice');
    $nz->query('SELECT 42');
    check($nz->notices() === [], 'the next call clears the notices');
    $nz->query('EXPLAIN SELECT 1');
    raises(fn() => $nz->queryParams('SELECT ?', ["a\0b"]));
    check($nz->notices() === [], 'a call refused before the send clears the notices too');
} finally {
    finish($nz, $pid, $log);
}

/* ---- 3. transaction status, 25P02 and 40000 ---- */
[$nz, $pid, $log] = open($lib);
try {
    check($nz->transactionStatus() === SmartWire::TX_IDLE, 'status is TX_IDLE after connect');
    $nz->query('BEGIN');
    check($nz->transactionStatus() === SmartWire::TX_ACTIVE, 'status is TX_ACTIVE after BEGIN');
    $e = raises(fn() => $nz->query('SELECT 1/0'));
    // (#817) A server error gets the SQLSTATE that libsmartwire maps from its text.
    check($e !== null && $e->getSqlState() === '22012', 'a divide-by-0 server error gives SQLSTATE 22012');
    check($nz->transactionStatus() === SmartWire::TX_FAILED, 'status is TX_FAILED after an error in the transaction');

    $m = mark($log);
    $e = raises(fn() => $nz->query('SELECT 5'));
    check($e !== null && $e->getSqlState() === '25P02', 'the next statement raises SQLSTATE 25P02');
    $e = raises(fn() => $nz->queryMulti('SELECT 5'));
    check($e !== null && $e->getSqlState() === '25P02', 'queryMulti raises SQLSTATE 25P02 too');
    $e = raises(fn() => $nz->execute('SELECT 5'));
    check($e !== null && $e->getSqlState() === '25P02', 'execute raises SQLSTATE 25P02 too');
    check(sent_since($log, $m) === [], 'nothing is sent in a failed transaction');

    $e = raises(fn() => $nz->query('COMMIT'));
    check($e !== null && $e->getSqlState() === '40000', 'COMMIT of a failed transaction raises SQLSTATE 40000');
    check(sent_since($log, $m) === ['ROLLBACK'], 'the library sends ROLLBACK in place of COMMIT');
    check($nz->transactionStatus() === SmartWire::TX_IDLE, 'status is TX_IDLE after the refused COMMIT');
    check($nz->query('SELECT 42') === [['?COLUMN?' => '42']], 'the connection works after the rollback');

    // a transaction the client did not see fail: only the *ABORT STATE* tag says so
    $e = raises(fn() => $nz->query('SELECT 6'));
    check($e !== null && $e->getSqlState() === '25P02', 'a statement answered with *ABORT STATE* raises 25P02');
    $nz->query('ROLLBACK');
    check($nz->transactionStatus() === SmartWire::TX_IDLE, 'ROLLBACK closes the transaction');
} finally {
    finish($nz, $pid, $log);
}

/* ---- 4. rule G: a notice handler that throws changes nothing ---- */
[$nz, $pid, $log] = open($lib);
try {
    $seen = [];
    $nz->setNoticeHandler(function (string $n) use (&$seen) {
        $seen[] = $n;
        throw new LogicException('handler fails on purpose');
    });
    $prevLog = ini_set('error_log', sys_get_temp_dir() . '/swp175_handler_' . getmypid() . '.log');
    $rows = $nz->query('EXPLAIN SELECT 1');
    check($rows === [] && $seen === [PLAN], 'the handler gets the notice; its exception does not escape');
    check($nz->notices() === [PLAN], 'notices() still holds the notice after a throwing handler');

    $seen = [];
    $e = raises(fn() => $nz->query('BEGIN; NOTICE THEN ERROR'));
    check($e !== null && str_contains($e->getMessage(), 'Divide by 0'),
          'the server error is raised, not the handler exception');
    check($seen === ["NOTICE:  before the error\n"], 'the handler ran for the notice before the error');
    check($nz->transactionStatus() === SmartWire::TX_FAILED, 'status is TX_FAILED despite the throwing handler');
    $e = raises(fn() => $nz->query('SELECT 5'));
    check($e !== null && $e->getSqlState() === '25P02', '25P02 on the next statement despite the throwing handler');
    $e = raises(fn() => $nz->query('COMMIT'));
    check($e !== null && $e->getSqlState() === '40000', '40000 on COMMIT despite the throwing handler');
    check($nz->transactionStatus() === SmartWire::TX_IDLE, 'TX_IDLE after the COMMIT despite the throwing handler');
    $hl = (string) @file_get_contents(ini_get('error_log'));
    check(str_contains($hl, 'WARNING') && str_contains($hl, 'handler fails on purpose'),
          'the handler exception is logged as a WARNING');
    @unlink(ini_get('error_log'));
    ini_set('error_log', (string) $prevLog);

    $nz->setNoticeHandler(null);
    $seen = [];
    $nz->query('EXPLAIN SELECT 1');
    check($seen === [], 'setNoticeHandler(null) removes the handler');
} finally {
    finish($nz, $pid, $log);
}

check($nz->transactionStatus() === SmartWire::TX_IDLE, 'a closed connection reports TX_IDLE');

if ($failed) {
    fwrite(STDERR, "$failed check(s) FAILED\n");
    exit(1);
}
echo "ALL OK\n";
