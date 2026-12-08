<?php
/*
 * Offline test for #235: the PHP binding must never crash, truncate or drop
 * data in silence.
 *
 *  1. A call on a closed connection throws "connection closed". Before the
 *     fix, query() passed a NULL handle to libsmartwire and PHP died with a
 *     segmentation fault. Each call runs in a forked child, so a crash is a
 *     failed check and not the end of the test.
 *
 * A forked fake appliance on 127.0.0.1 answers a fixed script of SQL texts
 * (the same frames as multi_result_test.php). It writes each SQL text it
 * receives to a log, so the test can prove what was NOT sent.
 *
 * Needs ext-ffi, ext-pcntl and a built libsmartwire: SMARTWIRE_LIB, or
 * ../../smartwire-c/build/libsmartwire.so (`make -C smartwire-c all`).
 * Run: php -d ffi.enable=1 smartwire-php/test/issue235_test.php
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
/* One SELECT statement with INT4 columns $cols and one row $vals. */
function fr_select(array $cols, array $vals): string
{
    $t = pack('n', count($cols));
    foreach ($cols as $col) {
        $t .= $col . "\0" . "\0\0\0\x17" . str_repeat("\0", 7);
    }
    $bits = 0;
    $d = '';
    foreach ($vals as $i => $val) {
        $bits |= 0x80 >> $i;
        $d .= pack('N', strlen($val) + 4) . $val;
    }
    return fr_s('P', 'blank') . fr('T', $t) . fr('D', chr($bits) . $d) . fr_s('C', 'SELECT');
}

function script(): array
{
    return [
        'SELECT 42' => fr_select(['?COLUMN?'], ['42']) . fr_z(),
        'SELECT 1 AS A' => fr_select(['A'], ['1']) . fr_z(),
        'SELECT 1 AS A, 2 AS A' => fr_select(['A', 'A'], ['1', '2']) . fr_z(),
        'SELECT 1 AS A, 2 AS A WHERE 1 = \'1\'' => fr_select(['A', 'A'], ['1', '2']) . fr_z(),
        'SELECT 1 AS A, 2 AS B' => fr_select(['A', 'B'], ['1', '2']) . fr_z(),
        'SELECT 1 AS A; SELECT 2 AS B' => fr_select(['A'], ['1']) . fr_select(['B'], ['2']) . fr_z(),
        'INSERT INTO SW235_T VALUES (\'0\')' => fr_s('C', 'INSERT 0 1') . fr_z(),
        'INSERT INTO SW235_T VALUES (\'1\')' => fr_s('C', 'INSERT 0 1') . fr_z(),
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
    $log = sys_get_temp_dir() . '/swp235_' . getmypid() . '_' . $port . '.log';
    @unlink($log);
    $pid = pcntl_fork();
    if ($pid === 0) {
        fake_server($srv, $log);
    }
    fclose($srv);
    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u235', 'dummy', $port, 0, $lib);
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

/*
 * Run $fn in a forked child. The child exits 0 only when $fn throws a
 * SmartWireException with the text $want. Return the child's outcome as
 * text: "ok", "exit N" or "signal N" (a crash).
 */
function in_child(callable $fn, string $want): string
{
    $pid = pcntl_fork();
    if ($pid === 0) {
        try {
            $fn();
            $code = 3;                            // no exception: a silent result
        } catch (SmartWireException $e) {
            $code = $e->getMessage() === $want ? 0 : 4;
        } catch (\Throwable $e) {
            $code = 5;
        }
        exit($code);
    }
    pcntl_waitpid($pid, $status);
    if (pcntl_wifsignaled($status)) {
        return 'signal ' . pcntl_wtermsig($status);
    }
    $code = pcntl_wexitstatus($status);
    return $code === 0 ? 'ok' : "exit $code";
}

/* ---- 1. every call on a closed connection throws "connection closed" ---- */
[$nz, $pid, $log] = open($lib);
check($nz->query('SELECT 42') === [['?COLUMN?' => '42']], 'the open connection answers');
finish($nz, $pid, $log);
$calls = [
    'query' => fn() => $nz->query('SELECT 42'),
    'queryMulti' => fn() => $nz->queryMulti('SELECT 42'),
    'queryParams' => fn() => $nz->queryParams('SELECT ?', ['42']),
    'queryParams with no params' => fn() => $nz->queryParams('SELECT 42', []),
    'execute' => fn() => $nz->execute('SELECT 42'),
    'updateCount' => fn() => $nz->updateCount(),
    'setQueryTimeout' => fn() => $nz->setQueryTimeout(10),
];
foreach ($calls as $name => $fn) {
    $out = in_child($fn, 'connection closed');
    check($out === 'ok', "$name on a closed connection throws 'connection closed' ($out)");
}
check($nz->transactionStatus() === SmartWire::TX_IDLE, 'a closed connection reports TX_IDLE');
check($nz->tlsInfo() === null, 'a closed connection has no TLS info');
$nz->close();
check(true, 'a second close() is safe');

/* ---- 2. a NUL byte in the SQL text is refused before the send ---- */
[$nz, $pid, $log] = open($lib);
try {
    $cases = [
        'query' => fn() => $nz->query("SELECT 1 AS A\0, 2 AS B"),
        'queryMulti' => fn() => $nz->queryMulti("SELECT 1 AS A\0; SELECT 2 AS B"),
        'queryParams' => fn() => $nz->queryParams("SELECT 1 AS A\0, ? AS B", ['2']),
        'queryParams with no params' => fn() => $nz->queryParams("SELECT 1 AS A\0, 2 AS B", []),
        'execute' => fn() => $nz->execute("SELECT 1 AS A\0, 2 AS B"),
    ];
    foreach ($cases as $name => $fn) {
        $m = mark($log);
        $e = raises($fn);
        check($e !== null && str_contains($e->getMessage(), 'NUL byte'),
              "$name refuses a NUL byte in the SQL text (" . ($e ? $e->getMessage() : 'no error') . ')');
        check(sent_since($log, $m) === [], "$name sends nothing for SQL with a NUL byte");
    }
    // The connection stays usable after a refusal.
    check($nz->query('SELECT 1 AS A, 2 AS B') === [['A' => '1', 'B' => '2']],
          'the connection answers after a NUL refusal');
} finally {
    finish($nz, $pid, $log);
}

/* ---- 3. duplicate column names never lose a value in silence ---- */
[$nz, $pid, $log] = open($lib);
try {
    $e = raises(fn() => $nz->query('SELECT 1 AS A, 2 AS A'));
    check($e !== null && str_contains($e->getMessage(), '"A"') && str_contains($e->getMessage(), 'getValues'),
          'query() refuses rows keyed by a duplicate column name (' . ($e ? $e->getMessage() : 'no error') . ')');
    $e = raises(fn() => $nz->queryParams('SELECT 1 AS A, 2 AS A WHERE 1 = ?', ['1']));
    check($e !== null && str_contains($e->getMessage(), '"A"'),
          'queryParams() refuses rows keyed by a duplicate column name');

    // queryResult() keeps every column: values by position, names in order.
    $r = $nz->queryResult('SELECT 1 AS A, 2 AS A');
    check($r->getColumns() === ['A', 'A'], 'queryResult() lists both columns');
    check($r->getValues() === [['1', '2']], 'getValues() keeps both values by position');
    check($r->getTag() === 'SELECT', 'queryResult() gives the command tag');
    $r = $nz->queryResult('SELECT 1 AS A, 2 AS A WHERE 1 = ?', ['1']);
    check($r->getValues() === [['1', '2']], 'queryResult() with params keeps both values');
    $r = $nz->queryResult('SELECT 1 AS A, 2 AS B');
    check($r->getRows() === [['A' => '1', 'B' => '2']] && $r->getValues() === [['1', '2']],
          'getRows() and getValues() agree for unique names');

    // queryMulti() still returns: only getRows() of the duplicate result throws.
    $res = $nz->queryMulti('SELECT 1 AS A, 2 AS A');
    check(count($res) === 1 && $res[0]->getValues() === [['1', '2']],
          'queryMulti() keeps both values of duplicate columns');
    check(raises(fn() => $res[0]->getRows()) !== null, 'getRows() of a duplicate result throws');

    // execute() discards the rows, so duplicate names are no error there.
    $e = raises(fn() => $nz->execute('SELECT 1 AS A, 2 AS A'));
    check($e === null, 'execute() accepts a statement with duplicate column names');
} finally {
    finish($nz, $pid, $log);
}

/* ---- 4. false binds as '0'; an array, object or resource is refused ---- */
class Sw235Name { public function __toString(): string { return '1'; } }
[$nz, $pid, $log] = open($lib);
set_error_handler(function (int $no, string $msg): bool {
    throw new \ErrorException($msg, 0, $no);      // a PHP warning is a failure here
});
try {
    $m = mark($log);
    $e = raises(fn() => $nz->queryParams('INSERT INTO SW235_T VALUES (?)', [false]));
    check($e === null && $nz->updateCount() === 1, 'false binds without an error');
    check(sent_since($log, $m) === ["INSERT INTO SW235_T VALUES ('0')"], "false is sent as '0'");
    $m = mark($log);
    $nz->queryParams('INSERT INTO SW235_T VALUES (?)', [true]);
    check(sent_since($log, $m) === ["INSERT INTO SW235_T VALUES ('1')"], "true is sent as '1'");
    $m = mark($log);
    $nz->queryParams('INSERT INTO SW235_T VALUES (?)', [new Sw235Name()]);
    check(sent_since($log, $m) === ["INSERT INTO SW235_T VALUES ('1')"],
          'an object with __toString() is sent as its string');

    $fh = fopen('php://memory', 'r');
    $bad = [
        'an array' => [[1, 2]],
        'an object without __toString()' => [new \stdClass()],
        'a resource' => [$fh],
    ];
    foreach ($bad as $what => $params) {
        $m = mark($log);
        $e = null;
        try {
            $nz->queryParams('INSERT INTO SW235_T VALUES (?)', $params);
        } catch (\Throwable $t) {
            $e = $t;
        }
        check($e instanceof SmartWireException && str_contains($e->getMessage(), 'parameter 1'),
              "$what as a parameter is refused (" . ($e ? get_class($e) . ': ' . $e->getMessage() : 'no error') . ')');
        check(sent_since($log, $m) === [], "$what as a parameter sends nothing");
    }
    fclose($fh);

    // The params array must be a list: a key that is not 0..n-1 was read as
    // a missing value and sent as NULL.
    $m = mark($log);
    $e = null;
    try {
        $nz->queryParams('INSERT INTO SW235_T VALUES (?)', ['x' => '1']);
    } catch (\Throwable $t) {
        $e = $t;
    }
    check($e instanceof SmartWireException && str_contains($e->getMessage(), 'list'),
          'a params array with string keys is refused (' . ($e ? $e->getMessage() : 'no error') . ')');
    check(sent_since($log, $m) === [], 'a params array with string keys sends nothing');
    $m = mark($log);
    $e = null;
    try {
        $nz->queryParams('INSERT INTO SW235_T VALUES (?)', [1 => '1']);
    } catch (\Throwable $t) {
        $e = $t;
    }
    check($e instanceof SmartWireException, 'a params array that does not start at key 0 is refused');
    check(sent_since($log, $m) === [], 'a params array that does not start at key 0 sends nothing');
} finally {
    restore_error_handler();
    finish($nz, $pid, $log);
}

if ($failed) {
    fwrite(STDERR, "$failed check(s) FAILED\n");
    exit(1);
}
echo "ALL OK\n";
