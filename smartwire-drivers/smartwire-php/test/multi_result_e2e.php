<?php
/*
 * Live E2E for #175: multi-statement results, notices, transaction status and
 * the SQLSTATE 25P02 / 40000 errors of a failed transaction, through the PHP
 * binding and libsmartwire 0.2.8. Creates only SWP175_* objects and drops
 * them; the last check proves that none remain.
 *
 * Hosts and the login come from the environment, so no lab address or
 * password is committed:
 *   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
 *   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... \
 *   php -d ffi.enable=1 smartwire-php/test/multi_result_e2e.php
 * SMARTWIRE_LIB selects the library (default: the locally built one).
 */
require __DIR__ . '/../src/SmartWire.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;

$hosts = array_filter(explode(',', (string) getenv('SMARTWIRE_TEST_HOSTS')));
$user = (string) getenv('SMARTWIRE_TEST_USER');
$pass = (string) getenv('SMARTWIRE_TEST_PASSWORD');
$db = getenv('SMARTWIRE_TEST_DB') ?: 'SWTEST';
if (!$hosts || $user === '' || $pass === '') {
    echo "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n";
    exit(2);
}
$lib = getenv('SMARTWIRE_LIB') ?: __DIR__ . '/../../smartwire-c/build/libsmartwire.so';

$pass_n = 0;
$fail_n = 0;
function check(string $host, bool $ok, string $what): void
{
    global $pass_n, $fail_n;
    if ($ok) { $pass_n++; echo "[$host] ok $what\n"; }
    else { $fail_n++; echo "[$host] FAIL $what\n"; }
}
function raises(callable $fn): ?SmartWireException
{
    try { $fn(); } catch (SmartWireException $e) { return $e; }
    return null;
}
function count_rows(SmartWire $nz): int
{
    return (int) $nz->query('SELECT COUNT(*) AS n FROM SWP175_T')[0]['N'];
}

$totals = [];
foreach ($hosts as $host) {
    [$p0, $f0] = [$pass_n, $fail_n];
    try {
        $nz = SmartWire::connect($host, $db, $user, $pass, 5480, 0, $lib);
        try { $nz->execute('DROP TABLE SWP175_T'); } catch (SmartWireException $e) {}

        // 1. every result of a multi-statement text, in order
        $r = $nz->queryMulti('SELECT 1 AS A; SELECT 2 AS B, 3 AS C');
        check($host, count($r) === 2, 'two SELECTs give two results');
        check($host, $r[0]->getRows() === [['A' => '1']] && $r[1]->getRows() === [['B' => '2', 'C' => '3']],
              'the results are in statement order');
        check($host, $r[0]->getTag() === 'SELECT' && $r[1]->getColumns() === ['B', 'C'], 'tags and columns');

        $r = $nz->queryMulti('CREATE TABLE SWP175_T (a int) DISTRIBUTE ON RANDOM; '
                           . 'INSERT INTO SWP175_T VALUES (1); INSERT INTO SWP175_T SELECT a + 1 FROM SWP175_T; '
                           . 'SELECT a FROM SWP175_T ORDER BY a');
        check($host, count($r) === 4, 'DDL, two INSERTs and a SELECT give four results');
        check($host, $r[0]->getTag() === 'CREATE TABLE' && $r[1]->getUpdateCount() === 1
                     && $r[2]->getUpdateCount() === 1 && $r[3]->getRows() === [['A' => '1'], ['A' => '2']],
              'tags, update counts and rows per statement');

        // query() of a multi-statement text: the last result with rows, the last row count
        $rows = $nz->query('INSERT INTO SWP175_T SELECT a FROM SWP175_T WHERE a < 0; SELECT 7 AS S');
        check($host, $rows === [['S' => '7']] && $nz->updateCount() === 0,
              'query() of INSERT; SELECT gives the SELECT rows and the INSERT count');
        check($host, $nz->query('SELECT 8 AS S; SELECT a FROM SWP175_T WHERE a < 0') === [],
              'query() gives the last SELECT, also with 0 rows');

        $e = raises(fn() => $nz->queryMulti('SELECT 1 AS A; SELECT 1/0; SELECT 3'));
        check($host, $e !== null && count($e->getResults()) === 1
                     && $e->getResults()[0]->getRows() === [['A' => '1']],
              'an error in statement 2 raises, the result of statement 1 stays readable');
        check($host, $nz->query('SELECT 42 AS X') === [['X' => '42']], 'the connection is in step after the error');

        // 2. notices
        $nz->query('EXPLAIN SELECT a FROM SWP175_T');
        $n = $nz->notices();
        check($host, count($n) >= 1 && str_contains(implode('', $n), 'QUERY PLAN'), 'EXPLAIN gives its plan');
        $nz->query('SHOW DATESTYLE');
        check($host, str_contains(implode('', $nz->notices()), 'Output style'), 'SHOW gives its answer');
        $nz->query('SELECT 1');
        check($host, $nz->notices() === [], 'the next call clears the notices');

        // 3. transaction status, a committed transaction
        check($host, $nz->transactionStatus() === SmartWire::TX_IDLE, 'TX_IDLE outside a transaction');
        $nz->query('BEGIN');
        check($host, $nz->transactionStatus() === SmartWire::TX_ACTIVE, 'TX_ACTIVE after BEGIN');
        $nz->query('BEGIN');
        check($host, str_contains(implode('', $nz->notices()), 'already a transaction in progress'),
              'a nested BEGIN gives its notice');
        $nz->execute('INSERT INTO SWP175_T VALUES (10)');
        $nz->query('COMMIT');
        check($host, $nz->transactionStatus() === SmartWire::TX_IDLE && count_rows($nz) === 3,
              'COMMIT commits and closes the transaction');

        // 4. a failed transaction: 25P02, then 40000 on COMMIT, nothing committed
        foreach ([false, true] as $throwing) {
            $label = $throwing ? ' (throwing notice handler)' : '';
            $nz->setNoticeHandler($throwing ? function (string $t) { throw new LogicException('on purpose'); } : null);
            $before = count_rows($nz);
            $nz->query('BEGIN');
            $nz->query('BEGIN');                 // a notice, so a throwing handler runs here
            $nz->execute('INSERT INTO SWP175_T VALUES (20)');
            $e = raises(fn() => $nz->query('SELECT 1/0'));
            check($host, $e !== null && $nz->transactionStatus() === SmartWire::TX_FAILED,
                  "an error in the transaction gives TX_FAILED$label");
            $e = raises(fn() => $nz->execute('INSERT INTO SWP175_T VALUES (30)'));
            check($host, $e !== null && $e->getSqlState() === '25P02', "the next statement raises 25P02$label");
            $e = raises(fn() => $nz->queryMulti('SELECT 1'));
            check($host, $e !== null && $e->getSqlState() === '25P02', "queryMulti raises 25P02$label");
            $e = raises(fn() => $nz->query('COMMIT'));
            check($host, $e !== null && $e->getSqlState() === '40000', "COMMIT raises 40000$label");
            $nz->setNoticeHandler(null);
            check($host, $nz->transactionStatus() === SmartWire::TX_IDLE && count_rows($nz) === $before,
                  "the failed transaction is rolled back, not committed$label");
        }

        // 5. a failed transaction closed by ROLLBACK
        $nz->query('BEGIN');
        raises(fn() => $nz->query('SELECT 1/0'));
        $nz->query('ROLLBACK');
        check($host, $nz->transactionStatus() === SmartWire::TX_IDLE, 'ROLLBACK closes a failed transaction');

        $nz->execute('DROP TABLE SWP175_T');
        $left = $nz->query("SELECT objname FROM _v_object_data WHERE objname LIKE 'SWP175%'");
        check($host, $left === [], 'no SWP175_ object remains');
        $nz->close();
    } catch (Throwable $e) {
        $fail_n++;
        echo "[$host] FAIL " . get_class($e) . ': ' . $e->getMessage() . "\n";
    }
    $totals[$host] = [$pass_n - $p0, $fail_n - $f0];
}
foreach ($totals as $host => [$p, $f]) {
    echo "[$host] passed $p, failed $f\n";
}
exit($fail_n ? 1 : 0);
