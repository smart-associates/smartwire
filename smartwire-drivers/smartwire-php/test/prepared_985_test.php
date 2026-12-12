<?php
/*
 * (#985) Offline test of prepared statements, batches, streams with
 * parameters and typed values in the PHP driver.
 * - prepare() checks the SQL once (smartwire_prepare()); execute() binds
 *   the values client-side (quotes doubled, NULL as NULL).
 * - executeBatch() runs one INSERT/UPDATE/DELETE for each parameter set
 *   (smartwire_execute_batch()): BEGIN, the sets, COMMIT. A set with the
 *   wrong number of values is refused before anything is sent: C cannot
 *   see where one set ends.
 * - stream($sql, $params) binds parameters (smartwire_stream_open_params()).
 * - setTypedFetch(true) gives int, float, bool and DateTimeImmutable; a
 *   value that does not convert throws, never a zero.
 * Run: php -d ffi.enable=1 smartwire-php/test/prepared_985_test.php
 */
require_once __DIR__ . '/fake_nps_985.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;
use SmartAssociates\SmartWire\SmartWireStatement;

$lib = fake_lib();
const TYPED_COLS = [['I4', 23], ['I8', 20], ['BI', 2500], ['B', 16], ['F8', 701], ['F4', 700],
                    ['N', 1700], ['D', 1082], ['TS', 1184], ['T', 1083], ['V', 1043], ['NUL', 23], ['TS0', 1114]];
[$port, $pid, $log] = fake_start(function (string $sql) {
    if ($sql === 'BEGIN' || $sql === 'COMMIT' || $sql === 'ROLLBACK') {
        return fr_cmd($sql);
    }
    if (preg_match("/^SELECT '([^']*(?:''[^']*)*)' AS A, (NULL|'[^']*(?:''[^']*)*') AS B$/", $sql)) {
        return fr_select([['A', 1043], ['B', 1043]], [['a', 'b']]);
    }
    if (str_starts_with($sql, 'SELECT N FROM I985_T WHERE N > ')) {
        return fr_select([['N', 23]], [['6'], ['7']]);
    }
    if ($sql === 'SELECT TYPED') {
        return fr_select(TYPED_COLS, [['-7', '9007199254740993', '5', 'true', '0.1', '1.5', '-12.50',
                                       '2026-12-11', '2026-12-11 10:20:30.123456', '10:20:30', "O'B", null,
                                       '2026-12-11 01:02:03'],
                                      ['0', '0', '0', 'false', '-1e+300', '-0', '0', '0044-03-15 BC',
                                       '1999-12-31 23:59:59', '00:00:00', '', null, '2000-01-01 00:00:00']]);
    }
    if ($sql === 'SELECT BADINT') {
        return fr_select([['I', 23]], [['1.5']]);
    }
    if (str_starts_with($sql, 'INSERT INTO I985_T VALUES')) {
        // One answer per set in the message; a set with 'FAIL' fails.
        $out = '';
        foreach (explode(';', rtrim($sql, ';')) as $one) {
            if (str_contains($one, "'FAIL'")) {
                return $out . fr_err('Bad value FAIL');
            }
            $out .= fr_s('C', 'INSERT 0 1');
        }
        return $out . fr_z();
    }
    return fr_z();
});

function thrown(callable $f): ?Throwable
{
    try { $f(); } catch (Throwable $e) { return $e; }
    return null;
}

try {
    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u985', 'pw', $port, 0, $lib);

    /* ---- prepare and execute ---- */
    $st = $nz->prepare('SELECT ? AS A, ? AS B');
    check($st instanceof SmartWireStatement && $st->paramCount() === 2, 'prepare() finds 2 placeholders');
    $r = $st->execute(['x', "O'B"]);
    check($r->getValues() === [['a', 'b']], 'execute() gives the result');
    $sent = fake_sql($log);
    check(end($sent) === "SELECT 'x' AS A, 'O''B' AS B", 'execute() bound the values, the quote doubled (' . end($sent) . ')');
    $st->query(['y', null]);
    $sent = fake_sql($log);
    check(end($sent) === "SELECT 'y' AS A, NULL AS B", 'null binds as NULL (' . end($sent) . ')');

    $n = count(fake_sql($log));
    $e = thrown(fn() => $st->execute(['only one']));
    check($e instanceof SmartWireException, 'execute() with too few values throws (' . ($e ? $e->getMessage() : 'none') . ')');
    $e = thrown(fn() => $nz->prepare("SELECT 'open"));
    check($e instanceof SmartWireException && str_contains($e->getMessage(), 'unterminated'),
          'prepare() of an unterminated literal throws (' . ($e ? $e->getMessage() : 'none') . ')');
    $e = thrown(fn() => $st->execute(["a\0b", 'c']));
    check($e instanceof SmartWireException && str_contains($e->getMessage(), 'NUL'), 'a NUL byte in a value is refused');
    check(count(fake_sql($log)) === $n, 'the refused calls sent nothing');

    /* ---- streams with parameters ---- */
    $rows = iterator_to_array($nz->stream('SELECT N FROM I985_T WHERE N > ?', [5]), false);
    $sent = fake_sql($log);
    check(end($sent) === "SELECT N FROM I985_T WHERE N > '5'" && $rows === [['N' => '6'], ['N' => '7']],
          'stream() binds parameters (' . end($sent) . ')');
    $q = $nz->prepare('SELECT N FROM I985_T WHERE N > ?');
    $rows = iterator_to_array($q->stream([6]), false);
    $sent = fake_sql($log);
    check(end($sent) === "SELECT N FROM I985_T WHERE N > '6'" && count($rows) === 2, 'a prepared statement streams');

    /* ---- batches ---- */
    $n = count(fake_sql($log));
    $counts = $nz->executeBatch('INSERT INTO I985_T VALUES (?, ?)', [[1, 'a'], [2, "b'c"], [3, null]]);
    check($counts === [1, 1, 1], 'executeBatch() gives one count per set (' . json_encode($counts) . ')');
    $sent = array_slice(fake_sql($log), $n);
    check(($sent[0] ?? '') === 'BEGIN' && end($sent) === 'COMMIT' && count($sent) === 3,
          'the batch ran in its own transaction, in one message (' . implode(' | ', $sent) . ')');
    check(str_contains($sent[1] ?? '', "VALUES ('2', 'b''c')") && str_contains($sent[1] ?? '', "VALUES ('3', NULL)"),
          'the sets were bound, the quote doubled');
    check($nz->updateCount() === 3, 'updateCount() is the total of the sets');

    $n = count(fake_sql($log));
    $e = thrown(fn() => $nz->executeBatch('INSERT INTO I985_T VALUES (?, ?)', [[1, 'a'], [2]]));
    check($e instanceof SmartWireException && str_contains($e->getMessage(), 'set 2'),
          'a set with too few values is refused (' . ($e ? $e->getMessage() : 'none') . ')');
    $e = thrown(fn() => $nz->executeBatch('INSERT INTO I985_T VALUES (?, ?)', [[1, 'a'], [2, 'b', 'c']]));
    check($e instanceof SmartWireException && str_contains($e->getMessage(), 'set 2'), 'a set with too many values is refused');
    $e = thrown(fn() => $nz->executeBatch('INSERT INTO I985_T VALUES (?, ?)', [[1, 'a'], 'x']));
    check($e instanceof SmartWireException, 'a set that is not a list is refused');
    $e = thrown(fn() => $nz->executeBatch('INSERT INTO I985_T VALUES (?, ?)', ['k' => [1, 'a']]));
    check($e instanceof SmartWireException, 'sets with keys that are not a list are refused');
    check(count(fake_sql($log)) === $n, 'the refused batches sent nothing');
    check($nz->executeBatch('INSERT INTO I985_T VALUES (?, ?)', []) === [], 'an empty batch gives [] and sends nothing');
    check(count(fake_sql($log)) === $n, 'the empty batch sent nothing');

    $e = thrown(fn() => $nz->executeBatch('INSERT INTO I985_T VALUES (?, ?)', [[1, 'a'], [2, 'FAIL'], [3, 'c']]));
    check($e instanceof SmartWireException && $e->getFailedSet() === 2,
          'a failed set throws with getFailedSet() = 2 (' . ($e ? $e->getMessage() : 'none') . ')');
    $sent = fake_sql($log);
    check(end($sent) === 'ROLLBACK' && !$nz->inTransaction(), 'the failed batch rolled back its transaction');

    /* ---- typed values ---- */
    check($nz->query('SELECT TYPED')[0]['I4'] === '-7', 'without setTypedFetch() the values are strings');
    $nz->setTypedFetch(true);
    check($nz->typedFetch() === true, 'typedFetch() reports the mode');
    [$a, $b] = $nz->query('SELECT TYPED');
    check($a['I4'] === -7 && $a['I8'] === 9007199254740993 && $a['BI'] === 5, 'integer types give int (exact for BIGINT)');
    check($a['B'] === true && $b['B'] === false, 'BOOLEAN gives bool');
    check($a['F8'] === 0.1 && $a['F4'] === 1.5 && $b['F8'] === -1e300 && is_float($b['F4']) && fdiv(1, $b['F4']) < 0,
          'DOUBLE and REAL give float (also -0.0)');
    check($a['N'] === '-12.50', 'NUMERIC stays exact decimal text');
    check($a['D'] instanceof DateTimeImmutable && $a['D']->format('Y-m-d H:i:s') === '2026-12-11 00:00:00',
          'DATE gives DateTimeImmutable');
    check($a['TS'] instanceof DateTimeImmutable && $a['TS']->format('Y-m-d H:i:s.u') === '2026-12-11 10:20:30.123456'
          && $a['TS']->getTimezone()->getName() === 'UTC',
          'TIMESTAMP (OID 1184, as NPS sends it) gives DateTimeImmutable in UTC with microseconds');
    check($a['TS0'] instanceof DateTimeImmutable && $a['TS0']->format('Y-m-d H:i:s') === '2026-12-11 01:02:03',
          'OID 1114 gives DateTimeImmutable too');
    check($b['D'] instanceof DateTimeImmutable && (int) $b['D']->format('Y') === -43 && $b['D']->format('m-d') === '03-15',
          '44 BC is the astronomical year -43 (' . ($b['D'] instanceof DateTimeImmutable ? $b['D']->format('Y-m-d') : var_export($b['D'], true)) . ')');
    check($a['T'] === '10:20:30' && $a['V'] === "O'B" && $b['V'] === '', 'TIME and VARCHAR stay strings');
    check($a['NUL'] === null, 'SQL NULL is null');
    $rows = iterator_to_array($nz->stream('SELECT TYPED'), false);
    check($rows[0]['I8'] === 9007199254740993 && $rows[1]['B'] === false, 'stream() gives typed values too');
    $res = $nz->queryMulti('SELECT TYPED');
    check($res[0]->getValues()[0][0] === -7, 'queryMulti() gives typed values too');
    $e = thrown(fn() => $nz->query('SELECT BADINT'));
    check($e instanceof SmartWireException && str_contains($e->getMessage(), '1.5'),
          'an INTEGER text that does not convert throws, never a zero (' . ($e ? $e->getMessage() : 'none') . ')');
    $nz->setTypedFetch(false);
    check($nz->query('SELECT TYPED')[0]['I8'] === '9007199254740993', 'setTypedFetch(false) gives strings again');

    $st->close();
    $e = thrown(fn() => $st->execute(['a', 'b']));
    check($e instanceof SmartWireException, 'execute() after close() of the statement throws');
    $nz->close();
    $e = thrown(fn() => $q->execute([1]));
    check($e instanceof SmartWireException && $e->getMessage() === 'connection closed',
          'execute() after close() of the connection throws "connection closed"');
} finally {
    fake_stop($pid, $log);
}
fake_done();
