<?php
/*
 * Offline test of the small API items of batch B1 (CATALOG-AND-LOAD.md
 * section 6, where the concept exists in the PHP driver):
 *   - transaction(): refuses a nested call, an open or failed transaction,
 *     and commit(), rollBack(), beginTransaction() and COMMIT or ROLLBACK in
 *     the SQL text inside the block; a failed transaction at the end throws;
 *     a failed ROLLBACK after an exception is a WARNING and the exception of
 *     the block stays.
 *   - connect(..., onConnect): runs after the login; a throw closes the
 *     connection and reaches the caller; an open transaction is refused; a
 *     value that is not callable fails before any network I/O.
 *   - statusMessage(): the command tag of the last statement.
 * PHP has no cursor object, no pool and no DB-API: callproc, rownumber and
 * pool stats have no place in this driver.
 *
 *     php -d ffi.enable=1 test/api_b1_test.php
 */
require_once __DIR__ . '/fake_nps_985.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;

$lib = fake_lib();
[$port, $pid, $log] = fake_start(function (string $sql) {
    switch ($sql) {
        case 'BEGIN': return fr_cmd('BEGIN');
        case 'COMMIT': return fr_cmd('COMMIT');
        case 'ROLLBACK': return fr_cmd('ROLLBACK');
        case 'INSERT INTO I1_T VALUES (1)': return fr_cmd('INSERT 0 5');
        case 'SELECT 1/0': return fr_err('Divide by 0');
        case 'SET I1_X = 1': return fr_cmd('SET');
    }
    if (str_starts_with($sql, 'SELECT')) return fr_select([['A', 1043]], [['x']]);
    return fr_z();
});

function last(array $a)
{
    return end($a);
}

function thrown(callable $f): ?Throwable
{
    try { $f(); } catch (Throwable $e) { return $e; }
    return null;
}

try {
    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u', 'pw', $port, 0, $lib);

    /* ---- statusMessage ---- */
    check($nz->statusMessage() === null, 'statusMessage() is null before the first statement');
    $nz->execute('INSERT INTO I1_T VALUES (1)');
    check($nz->statusMessage() === 'INSERT 0 5', 'statusMessage() gives the tag of an INSERT: ' . var_export($nz->statusMessage(), true));
    $nz->query('SELECT 1');
    check($nz->statusMessage() === 'SELECT', 'statusMessage() gives SELECT after a query');
    thrown(fn() => $nz->query('SELECT 1/0'));
    check($nz->statusMessage() === null, 'statusMessage() is null after a statement that failed, never the tag of the one before');
    $nz->execute('INSERT INTO I1_T VALUES (1)');
    foreach ($nz->stream('SELECT 1') as $row) { }
    check($nz->statusMessage() === null, 'statusMessage() is null after a stream');
    $r = $nz->queryResult('INSERT INTO I1_T VALUES (1)');
    check($nz->statusMessage() === $r->getTag(), 'statusMessage() equals getTag() of the result');
    $nz->close();
    check(thrown(fn() => $nz->statusMessage()) instanceof SmartWireException, 'statusMessage() on a closed connection throws');

    /* ---- transaction() ---- */
    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u', 'pw', $port, 0, $lib);
    $sent = fn() => fake_sql($log);
    $n = count($sent());
    $got = $nz->transaction(fn(SmartWire $c) => $c->execute('INSERT INTO I1_T VALUES (1)'));
    check($got === 5 && array_slice($sent(), $n) === ['BEGIN', 'INSERT INTO I1_T VALUES (1)', 'COMMIT'], 'transaction() commits and returns the value');

    // Nested: refused, nothing sent for the inner call, and the outer block still commits.
    $n = count($sent());
    $e = thrown(fn() => $nz->transaction(fn(SmartWire $c) => $c->transaction(fn() => 1)));
    check($e instanceof SmartWireException && $e->getSqlState() === '25001' && str_contains($e->getMessage(), 'transaction() inside transaction()'),
          'a nested transaction() throws 25001: ' . ($e ? $e->getMessage() : 'none'));
    check(array_slice($sent(), $n) === ['BEGIN', 'ROLLBACK'], 'the nested call sent nothing; the outer block rolled back for the exception');
    check($nz->inTransaction() === false, 'no transaction is open after that');

    // A transaction that is open before the block: refused, nothing sent, the caller's transaction stays.
    $nz->beginTransaction();
    $n = count($sent());
    $ran = false;
    $e = thrown(function () use ($nz, &$ran) { $nz->transaction(function () use (&$ran) { $ran = true; }); });
    check($e instanceof SmartWireException && $e->getSqlState() === '25001' && !$ran && count($sent()) === $n && $nz->inTransaction(),
          'transaction() with a transaction already open throws 25001, runs nothing and sends nothing');
    $nz->rollBack();
    // A failed transaction before the block: the same.
    $nz->beginTransaction();
    thrown(fn() => $nz->query('SELECT 1/0'));
    $e = thrown(fn() => $nz->transaction(fn() => 1));
    check($e instanceof SmartWireException && $e->getSqlState() === '25001', 'transaction() with a failed transaction open throws 25001');
    $nz->rollBack();

    // commit(), rollBack(), beginTransaction() inside the block.
    foreach (['commit' => 'commit()', 'rollBack' => 'rollBack()', 'beginTransaction' => 'beginTransaction()'] as $m => $label) {
        $n = count($sent());
        $e = thrown(fn() => $nz->transaction(function (SmartWire $c) use ($m) { $c->$m(); }));
        check($e instanceof SmartWireException && str_contains($e->getMessage(), "$label inside transaction()")
              && array_slice($sent(), $n) === ['BEGIN', 'ROLLBACK'],
              "$label inside transaction() is refused, nothing of it is sent, and the block rolls back");
    }
    check($nz->inTransaction() === false, 'the block is over: commit() works again after it');
    $nz->beginTransaction();
    $nz->commit();

    // COMMIT or ROLLBACK in the SQL text inside the block: every entry point.
    $bad = ['COMMIT', 'commit work', 'END', 'ROLLBACK', 'ABORT', "SELECT 1; COMMIT", "SELECT 1 --x\r; COMMIT",
            "/* a */ COMMIT", "SELECT 1 /* a /* b */ */; ROLLBACK"];
    foreach ($bad as $sql) {
        foreach (['query' => fn(SmartWire $c) => $c->query($sql), 'execute' => fn(SmartWire $c) => $c->execute($sql),
                  'queryMulti' => fn(SmartWire $c) => $c->queryMulti($sql), 'queryParams' => fn(SmartWire $c) => $c->queryParams($sql, []),
                  'stream' => function (SmartWire $c) use ($sql) { foreach ($c->stream($sql) as $r) { } },
                  'prepare' => fn(SmartWire $c) => $c->prepare($sql)->execute([]),
                  'executeBatch' => fn(SmartWire $c) => $c->executeBatch($sql, [[]])] as $how => $call) {
            $n = count($sent());
            $e = thrown(fn() => $nz->transaction($call));
            check($e instanceof SmartWireException && str_contains($e->getMessage(), 'COMMIT or ROLLBACK in the SQL text')
                  && array_slice($sent(), $n) === ['BEGIN', 'ROLLBACK'],
                  "$how(" . json_encode($sql) . ') inside transaction() is refused and never sent');
        }
    }
    // A statement prepared before the block is refused at its execute() inside the block.
    $st = $nz->prepare('COMMIT');
    $n = count($sent());
    $e = thrown(fn() => $nz->transaction(fn() => $st->execute([])));
    check($e instanceof SmartWireException && array_slice($sent(), $n) === ['BEGIN', 'ROLLBACK'], 'a statement prepared outside the block is refused inside it');
    $st->close();
    // Text that only holds the words is allowed.
    foreach (["SELECT 'COMMIT'", "SELECT 1 -- COMMIT", 'SELECT "END"'] as $ok) {
        $n = count($sent());
        $nz->transaction(fn(SmartWire $c) => $c->query($ok));
        check(array_slice($sent(), $n) === ['BEGIN', $ok, 'COMMIT'], 'the words in a literal, a name or a comment are no statement: ' . json_encode($ok));
    }
    // A nested block comment hides the words. (libsmartwire refuses a nested comment, so the text is
    // checked with the scanner itself, not sent.)
    $ends = new ReflectionMethod(SmartWire::class, 'endsTransaction');
    $ends->setAccessible(true);
    check($ends->invoke(null, 'SELECT 1 /* a /* b */ ; COMMIT */') === false && $ends->invoke(null, 'SELECT 1 /* a /* b */ */ ; COMMIT') === true
          && $ends->invoke(null, "SELECT 1 --x\r; COMMIT") === true && $ends->invoke(null, "SELECT 1 --x; COMMIT") === false
          && $ends->invoke(null, "SELECT 'a; ROLLBACK") === true,
          'the COMMIT scanner counts the depth of /* */, ends a -- comment at CR, and errs toward refusing a text that does not end');
    // Outside the block, COMMIT in SQL text is not refused by this layer.
    $nz->beginTransaction();
    $nz->execute('COMMIT');
    check(!$nz->inTransaction(), 'COMMIT as SQL text outside transaction() runs as before');

    // A failed statement that the callable caught: the end of the block throws 40000 and rolls back.
    $n = count($sent());
    $e = thrown(fn() => $nz->transaction(function (SmartWire $c) { thrown(fn() => $c->query('SELECT 1/0')); }));
    check($e instanceof SmartWireException && $e->getSqlState() === '40000' && last(array_slice($sent(), $n)) === 'ROLLBACK'
          && !in_array('COMMIT', array_slice($sent(), $n), true) && !$nz->inTransaction(),
          'a failed statement that the block caught: the end throws 40000 and sends ROLLBACK, never COMMIT');

    // The exception of the block is the one the caller gets.
    $mine = new RuntimeException('mine');
    check(thrown(fn() => $nz->transaction(function () use ($mine) { throw $mine; })) === $mine, 'the exception of the block is rethrown as it is');

    // A failed ROLLBACK after an exception is a WARNING; the exception of the block stays.
    $errLog = sys_get_temp_dir() . '/php_b1_err_' . getmypid();
    $old = ini_set('error_log', $errLog);
    @unlink($errLog);
    // The fake server forked before this line: use a statement text that makes it refuse ROLLBACK.
    $nz->close();
    fake_stop($pid, $log);
    [$port, $pid, $log] = fake_start(function (string $sql) {
        switch ($sql) {
            case 'BEGIN': return fr_cmd('BEGIN');
            case 'ROLLBACK': return fr_err('rollback refused');
        }
        return fr_z();
    });
    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u', 'pw', $port, 0, $lib);
    $e = thrown(fn() => $nz->transaction(function () use ($mine) { throw $mine; }));
    check($e === $mine, 'a failed ROLLBACK does not replace the exception of the block');
    check(is_file($errLog) && str_contains((string) file_get_contents($errLog), 'WARNING: the roll-back after a failed transaction() failed'),
          'a failed ROLLBACK is logged as a WARNING');
    ini_set('error_log', $old === false ? '' : $old);
    @unlink($errLog);
    $nz->close();

    // A block that closes the connection: the exception stays, no ROLLBACK is tried on a closed connection.
    [$p2, $pid2, $log2] = fake_start(fn(string $sql) => $sql === 'BEGIN' ? fr_cmd('BEGIN') : fr_z());
    $n2 = SmartWire::connect('127.0.0.1', 'DB', 'u', 'pw', $p2, 0, $lib);
    $e = thrown(function () use ($n2, $mine) { $n2->transaction(function (SmartWire $c) use ($mine) { $c->close(); throw $mine; }); });
    check($e === $mine, 'a block that closed the connection: its exception still reaches the caller');
    fake_stop($pid2, $log2);

    /* ---- on_connect ---- */
    fake_stop($pid, $log);
    [$port, $pid, $log] = fake_start(function (string $sql) {
        switch ($sql) {
            case 'BEGIN': return fr_cmd('BEGIN');
            case 'COMMIT': return fr_cmd('COMMIT');
            case 'SET I1_X = 1': return fr_cmd('SET');
        }
        return str_starts_with($sql, 'SELECT') ? fr_select([['A', 1043]], [['x']]) : fr_z();
    });
    $seen = null;
    $c = SmartWire::connect('127.0.0.1', 'DB', 'u', 'pw', $port, 0, $lib, null, null, null, false, 60000, null, [], null,
        function (SmartWire $conn) use (&$seen) { $seen = $conn; $conn->execute('SET I1_X = 1'); });
    check($seen === $c && fake_sql($log) === ['SET I1_X = 1'] && $c->query('SELECT 1') !== [],
          'onConnect gets the connection after the login, runs a statement, and connect() returns that connection');

    $captured = null;
    $e = thrown(function () use ($port, $lib, &$captured, $mine) {
        SmartWire::connect('127.0.0.1', 'DB', 'u', 'pw', $port, 0, $lib, null, null, null, false, 60000, null, [], null,
            function (SmartWire $conn) use (&$captured, $mine) { $captured = $conn; throw $mine; });
    });
    check($e === $mine, 'a throw in onConnect reaches the caller as it is');
    $e2 = thrown(fn() => $captured->query('SELECT 1'));
    check($e2 instanceof SmartWireException && str_contains($e2->getMessage(), 'closed'), 'a throw in onConnect closes the connection');

    $captured = null;
    $e = thrown(function () use ($port, $lib, &$captured) {
        SmartWire::connect('127.0.0.1', 'DB', 'u', 'pw', $port, 0, $lib, null, null, null, false, 60000, null, [], null,
            function (SmartWire $conn) use (&$captured) { $captured = $conn; $conn->beginTransaction(); });
    });
    check($e instanceof SmartWireException && $e->getSqlState() === '25001' && str_contains($e->getMessage(), 'on_connect left a transaction open'),
          'a transaction that onConnect left open is refused (25001)');
    check(thrown(fn() => $captured->query('SELECT 1')) instanceof SmartWireException, 'the connection of that refusal is closed');
    $c2 = SmartWire::connect('127.0.0.1', 'DB', 'u', 'pw', $port, 0, $lib, null, null, null, false, 60000, null, [], null,
        function (SmartWire $conn) { $conn->beginTransaction(); $conn->commit(); });
    check($c2->inTransaction() === false, 'onConnect may open and commit a transaction');

    // A wrong onConnect fails before any network I/O: a closed port would give a connect error instead.
    $dead = stream_socket_server('tcp://127.0.0.1:0');
    $deadPort = (int) substr(strrchr(stream_socket_get_name($dead, false), ':'), 1);
    fclose($dead);
    foreach (['connect' => fn() => SmartWire::connect('127.0.0.1', 'DB', 'u', 'pw', $deadPort, 0, $lib, null, null, null, false, 60000, null, [], null, 'no_such_function_b1'),
              'connectKerberos' => fn() => SmartWire::connectKerberos('127.0.0.1', 'DB', 'u', $deadPort, 0, $lib, null, null, null, false, 60000, null, [], null, 'no_such_function_b1')] as $how => $call) {
        $e = thrown($call);
        check($e instanceof TypeError && str_contains($e->getMessage(), 'callable'), "$how() with an onConnect that is not callable throws TypeError before any I/O");
    }
} finally {
    fake_stop($pid, $log);
}
fake_done();
