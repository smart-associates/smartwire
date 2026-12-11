<?php
/*
 * (#985) Offline test of the transaction API of SmartWire:
 * beginTransaction(), commit(), rollBack(), inTransaction() and
 * transaction(callable). They call smartwire_begin(), smartwire_commit() and
 * smartwire_rollback(), so the refusals of libsmartwire hold: a nested
 * BEGIN (25001) and a COMMIT with no transaction (25P01) send nothing; a
 * COMMIT of a failed transaction sends ROLLBACK and throws 40000. A client
 * decode error (22021) does not fail the transaction.
 * Run: php -d ffi.enable=1 smartwire-php/test/transaction_985_test.php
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
        case 'INSERT INTO I985_T VALUES (1)': return fr_cmd('INSERT 0 1');
        case 'SELECT 1/0': return fr_err('Divide by 0');
        // invalid UTF-8 in an NVARCHAR column: a client decode error
        case 'SELECT BADNV': return fr_select([['S', 2530]], [["a\xFFb"]]);
    }
    return fr_z();
});

/** Run $f and return the exception it throws, or null. */
function thrown(callable $f): ?Throwable
{
    try { $f(); } catch (Throwable $e) { return $e; }
    return null;
}

try {
    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u985', 'pw', $port, 0, $lib);

    check($nz->inTransaction() === false, 'a new connection is not in a transaction');
    $nz->beginTransaction();
    check($nz->inTransaction() === true && $nz->transactionStatus() === SmartWire::TX_ACTIVE,
          'beginTransaction() opens a transaction');
    check(fake_sql($log) === ['BEGIN'], 'beginTransaction() sent BEGIN');

    $e = thrown(fn() => $nz->beginTransaction());
    check($e instanceof SmartWireException && $e->getSqlState() === '25001',
          'a nested beginTransaction() throws 25001 (' . ($e ? $e->getMessage() : 'none') . ')');
    check(count(fake_sql($log)) === 1, 'the nested beginTransaction() sent nothing');

    $nz->execute('INSERT INTO I985_T VALUES (1)');
    $nz->commit();
    check($nz->inTransaction() === false, 'commit() ends the transaction');
    check(array_slice(fake_sql($log), 1) === ['INSERT INTO I985_T VALUES (1)', 'COMMIT'], 'commit() sent COMMIT');

    $n = count(fake_sql($log));
    $e = thrown(fn() => $nz->commit());
    check($e instanceof SmartWireException && $e->getSqlState() === '25P01',
          'commit() with no transaction throws 25P01 (' . ($e ? $e->getMessage() : 'none') . ')');
    check(count(fake_sql($log)) === $n, 'commit() with no transaction sent nothing');

    $nz->rollBack();
    check(array_slice(fake_sql($log), $n) === ['ROLLBACK'],
          'rollBack() with no transaction sends ROLLBACK and does not throw (safe in a clean-up path)');

    // A server error fails the transaction; commit() rolls back and throws 40000.
    $nz->beginTransaction();
    $e = thrown(fn() => $nz->query('SELECT 1/0'));
    check($e instanceof SmartWireException && $nz->transactionStatus() === SmartWire::TX_FAILED,
          'a server error in the transaction makes it TX_FAILED');
    $n = count(fake_sql($log));
    $e = thrown(fn() => $nz->commit());
    check($e instanceof SmartWireException && $e->getSqlState() === '40000',
          'commit() of a failed transaction throws 40000 (' . ($e ? $e->getMessage() : 'none') . ')');
    check(array_slice(fake_sql($log), $n) === ['ROLLBACK'], 'commit() of a failed transaction sent ROLLBACK, not COMMIT');
    check($nz->inTransaction() === false, 'no transaction is open after that');

    // A client decode error (22021) does not fail the transaction.
    $nz->beginTransaction();
    $e = thrown(fn() => $nz->query('SELECT BADNV'));
    check($e instanceof SmartWireException && $e->getSqlState() === '22021',
          'invalid UTF-8 in NVARCHAR throws 22021 (' . ($e ? $e->getMessage() : 'none') . ')');
    check($nz->transactionStatus() === SmartWire::TX_ACTIVE, 'the decode error leaves the transaction TX_ACTIVE');
    $nz->commit();
    $sent = fake_sql($log);
    check(end($sent) === 'COMMIT', 'the transaction commits after the decode error');

    // transaction(): commit on success, with the value of the callable.
    $n = count(fake_sql($log));
    $got = $nz->transaction(function (SmartWire $c) {
        $c->execute('INSERT INTO I985_T VALUES (1)');
        return 5;
    });
    check($got === 5, 'transaction() returns the value of the callable');
    check(array_slice(fake_sql($log), $n) === ['BEGIN', 'INSERT INTO I985_T VALUES (1)', 'COMMIT'],
          'transaction() sent BEGIN, the statement and COMMIT');

    // transaction(): roll back and throw the SAME exception on a failure.
    $n = count(fake_sql($log));
    $boom = new RuntimeException('boom');
    $e = thrown(fn() => $nz->transaction(function (SmartWire $c) use ($boom) {
        $c->execute('INSERT INTO I985_T VALUES (1)');
        throw $boom;
    }));
    check($e === $boom, 'transaction() throws the exception of the callable');
    check(array_slice(fake_sql($log), $n) === ['BEGIN', 'INSERT INTO I985_T VALUES (1)', 'ROLLBACK'],
          'transaction() rolled back, it did not commit');
    check($nz->inTransaction() === false, 'no transaction is open after the roll-back');

    // transaction() inside an open transaction: 25001, the callable never runs.
    $nz->beginTransaction();
    $ran = false;
    $e = thrown(fn() => $nz->transaction(function () use (&$ran) { $ran = true; }));
    check($e instanceof SmartWireException && $e->getSqlState() === '25001' && !$ran,
          'transaction() inside a transaction throws 25001 and does not run the callable');
    $nz->rollBack();

    $nz->close();
    check($nz->inTransaction() === false, 'a closed connection is not in a transaction');
    $e = thrown(fn() => $nz->beginTransaction());
    check($e instanceof SmartWireException && $e->getMessage() === 'connection closed',
          'beginTransaction() after close() throws "connection closed"');
} finally {
    fake_stop($pid, $log);
}
fake_done();
