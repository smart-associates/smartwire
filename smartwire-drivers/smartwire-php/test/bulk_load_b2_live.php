<?php
/*
 * Live proof of the bulk load of batch B2 (CATALOG-AND-LOAD.md 7.4) on one
 * appliance per run. The test objects are ICX_PHP_B2_*, in the current
 * schema of the test user; they are dropped at the end, and the test checks
 * that none is left. The files are tiny (NPS 7.2 restarts when a client
 * closes its socket during a running query).
 *
 * The case "one bad row with max_errors 0" makes the server send a parser
 * abort ('x'). libsmartwire 0.2.12 closes the socket in that answer (see
 * load_c_gaps_b2_test.php), so the case runs only with
 * SMARTWIRE_TEST_PARSER_ABORT=1, and never on NPS 7.2.
 *
 * Environment: SMARTWIRE_TEST_HOSTS (one host or a comma list),
 * SMARTWIRE_TEST_DB, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
 * SMARTWIRE_LIB, SMARTWIRE_TEST_PARSER_ABORT.
 * Run: php -d ffi.enable=1 smartwire-php/test/bulk_load_b2_live.php
 */
require_once __DIR__ . '/../src/SmartWire.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireBadRowsException;
use SmartAssociates\SmartWire\SmartWireException;
use SmartAssociates\SmartWire\SmartWireLoad;
use SmartAssociates\SmartWire\SmartWireValue;

$failed = 0;
$label = '';
function check(bool $ok, string $what, string $detail = ''): void
{
    global $failed, $label;
    if ($ok) { echo "[$label] ok $what\n"; } else { fwrite(STDERR, "[$label] FAIL: $what $detail\n"); $failed++; }
}
foreach (['SMARTWIRE_TEST_HOSTS', 'SMARTWIRE_TEST_DB', 'SMARTWIRE_TEST_USER', 'SMARTWIRE_TEST_PASSWORD'] as $k) {
    if ((string) getenv($k) === '') { fwrite(STDERR, "FAIL: set $k\n"); exit(1); }
}
function thrown(callable $f): ?Throwable
{
    try { $f(); } catch (Throwable $e) { return $e; }
    return null;
}
$STRASSE = "ICX_PHP_B2_STRA\u{DF}E";      // NPS stores the plain name icx_php_b2_straße as ICX_PHP_B2_STRAßE
$tmp = sys_get_temp_dir() . '/swp_b2_live_' . getmypid();
@mkdir($tmp, 0700);

foreach (array_filter(explode(',', getenv('SMARTWIRE_TEST_HOSTS'))) as $i => $host) {
    $connect = fn() => SmartWire::connect($host, getenv('SMARTWIRE_TEST_DB'), getenv('SMARTWIRE_TEST_USER'),
        getenv('SMARTWIRE_TEST_PASSWORD'), 5480, 1, getenv('SMARTWIRE_LIB') ?: null);
    $nz = $connect();
    $ver = implode('.', $nz->npsVersion());
    $label = 'NPS ' . $ver;
    $S = $nz->query('SELECT CURRENT_SCHEMA AS S')[0]['S'];
    $names = ['ICX_PHP_B2_NEW', 'ICX_PHP_B2_EX', 'ICX_PHP_B2_CSV', 'ICX_PHP_B2_BAD', 'ICX_PHP_B2_RB', 'ICX_PHP_B2_ABORT', $STRASSE];
    $drop = function () use (&$nz, $S, $names) {
        foreach ($names as $t) {
            try { $nz->execute('DROP TABLE "' . $S . '"."' . $t . '"'); } catch (SmartWireException $e) { /* not there */ }
        }
    };
    $drop();
    try {
        /* 1. Three rows of every kind into a new table. */
        $ts = new DateTimeImmutable('2024-02-29 13:45:01.5', new DateTimeZone('UTC'));
        $r = $nz->loadRows('icx_php_b2_new', [
            [1, 1.5, true, 'plain', $ts, SmartWireValue::decimal('12.50'), SmartWireValue::date('2024-02-29'), SmartWireValue::time('08:00:00.25'), SmartWireValue::bytes("\x01|\\\xff")],
            [2, 1e-07, false, "x\\N|\r\n\u{20AC}\u{4E2D}", null, SmartWireValue::decimal('-0.125'), null, null, null],
            [3, null, null, '', null, null, null, null, SmartWireValue::bytes("\n")],
        ], ['id', 'f', 'b', 't', 'ts', 'dec', 'd', 'tm', 'by']);
        check($r->getInserted() === 3 && $r->getRejected() === 0 && $r->isCreated(), 'new table: 3 rows of every kind inserted (tag)');
        $cols = array_column($nz->columns($S, 'ICX_PHP_B2_NEW'), 'format_type', 'attname');
        check(($cols['ID'] ?? '') === 'BIGINT' && ($cols['F'] ?? '') === 'DOUBLE PRECISION' && ($cols['B'] ?? '') === 'BOOLEAN'
              && str_starts_with($cols['T'] ?? '', 'NATIONAL CHARACTER VARYING') && ($cols['TS'] ?? '') === 'TIMESTAMP'
              && ($cols['DEC'] ?? '') === 'NUMERIC(5,3)' && ($cols['D'] ?? '') === 'DATE' && ($cols['TM'] ?? '') === 'TIME'
              && str_starts_with($cols['BY'] ?? '', 'BINARY VARYING'), 'new table: the types of bulk-load.json', json_encode($cols));
        $rows = $nz->query('SELECT "ID", "F", "B", "T", "TS", "DEC", "D", "TM" FROM "' . $S . '".ICX_PHP_B2_NEW ORDER BY "ID"');
        check(count($rows) === 3 && $rows[1]['T'] === "x\\N|\r\n\u{20AC}\u{4E2D}" && $rows[2]['T'] === '' && $rows[1]['TS'] === null
              && $rows[0]['T'] === 'plain' && (float) $rows[1]['F'] === 1e-07 && $rows[0]['DEC'] === '12.500' && $rows[1]['DEC'] === '-0.125'
              && str_starts_with((string) $rows[0]['TS'], '2024-02-29 13:45:01.5') && $rows[0]['D'] === '2024-02-29'
              && str_starts_with((string) $rows[0]['TM'], '08:00:00.25') && $rows[2]['F'] === null,
              'new table: the values load back exactly (NULL, empty, backslash, delimiter, CR, LF, the text \N, euro, CJK)', json_encode($rows));
        $by = $nz->queryResult('SELECT "BY" FROM "' . $S . '".ICX_PHP_B2_NEW ORDER BY "ID"')->getValues();
        check(in_array($by[0][0], ["\x01|\\\xff", "X'017C5CFF'"], true) && in_array($by[2][0], ["\n", "X'0A'"], true) && $by[1][0] === null,
              'new table: bytes load back exactly', json_encode(array_map(fn($r) => $r[0] === null ? null : bin2hex($r[0]), $by)));

        /* 2. An existing table with VARCHAR and NVARCHAR. */
        $nz->execute('CREATE TABLE "' . $S . '".ICX_PHP_B2_EX (ID INTEGER, V VARCHAR(40), N NVARCHAR(40)) DISTRIBUTE ON RANDOM');
        $vals = [[1, null, null], [2, '', ''], [3, "a\\b|c\rd\ne", "a\\b|c\rd\ne"], [4, '\\N', '\\N'], [5, "\u{20AC}\u{160}", "\u{20AC}\u{4E2D}"], [6, 'NULL', ' a ']];
        $r = $nz->loadRows('icx_php_b2_ex', $vals);
        check($r->getInserted() === 6 && !$r->isCreated(), 'existing table: 6 rows inserted, no CREATE');
        $back = $nz->queryResult('SELECT ID, V, N FROM "' . $S . '".ICX_PHP_B2_EX ORDER BY ID')->getValues();
        check($back === array_map(fn($r) => [(string) $r[0], $r[1], $r[2]], $vals),
              'existing table: NULL, empty, backslash, delimiter, CR, LF, the text \N, NULL as text, LATIN9 and UTF-8 load back exactly', json_encode($back));

        /* 3. A CSV file with a header. */
        file_put_contents("$tmp/in.csv", "id,amount,stamp,note\r\n1,2.50,2024-01-02 03:04:05,\"a, \"\"b\"\"\"\r\n\r\n2,-0.5,2024-12-31 23:59:59,\"two\nlines\"\r\n3,,,\"\"\r\n");
        $r = $nz->loadCsv('icx_php_b2_csv', "$tmp/in.csv");
        $cols = array_column($nz->columns($S, 'ICX_PHP_B2_CSV'), 'format_type', 'attname');
        $back = $nz->queryResult('SELECT ID, AMOUNT, STAMP, NOTE FROM "' . $S . '".ICX_PHP_B2_CSV ORDER BY ID')->getValues();
        check($r->getInserted() === 3 && ($cols['AMOUNT'] ?? '') === 'NUMERIC(3,2)' && $back[0][3] === 'a, "b"' && $back[1][3] === "two\nlines"
              && $back[2][1] === null && $back[2][3] === '', 'CSV with a header: types from the text rules, quoted values, NULL and empty', json_encode([$cols, $back]));

        /* 4. One bad row: counted with max_errors 1. */
        $nz->execute('CREATE TABLE "' . $S . '".ICX_PHP_B2_BAD (ID INTEGER, D DATE) DISTRIBUTE ON RANDOM');
        $r = $nz->loadRows('icx_php_b2_bad', [[1, '2024-01-01'], [2, '2024-13-45'], [3, '2024-01-03']], null, null, 'never', 1);
        $b = $r->getBadRows();
        check($r->getInserted() === 2 && $r->getRejected() === 1 && count($b) === 1 && $b[0]['row'] === 2 && $b[0]['column'] === 'D',
              'max_errors 1: the bad row is left out, counted and named (row 2, column D)', json_encode($b));
        check((int) $nz->query('SELECT COUNT(*) AS N FROM "' . $S . '".ICX_PHP_B2_BAD')[0]['N'] === 2, 'max_errors 1: 2 rows are in the table');

        /* 5. One bad row fails the load with max_errors 0 (parser abort): opt-in, never on 7.2. */
        if (getenv('SMARTWIRE_TEST_PARSER_ABORT') === '1' && $nz->npsVersion()[0] >= 11) {
            $e = thrown(fn() => $nz->loadRows('icx_php_b2_abort', [[1, '2024-01-01'], [2, '2024-13-45']], ['id', ['d', 'DATE']]));
            check($e instanceof SmartWireBadRowsException, 'max_errors 0: one bad row fails the load', $e ? get_class($e) . ': ' . $e->getMessage() : 'no error');
            $alive = thrown(fn() => $nz->query('SELECT 1 AS ONE'));
            check($alive === null, 'max_errors 0: the connection still works after the parser abort', $alive ? $alive->getMessage() : '');
            if ($alive !== null) {
                $nz = $connect();
            }
            check(thrown(fn() => $nz->columns($S, 'ICX_PHP_B2_ABORT')) !== null, 'max_errors 0: the table that the load created does not stay');
        } else {
            echo "[$label] skipped: max_errors 0 with a bad row (parser abort; libsmartwire closes the socket, see load_c_gaps_b2_test.php)\n";
        }

        /* 6. The rollback case. */
        $nz->beginTransaction();
        $r = $nz->loadRows('icx_php_b2_rb', [[1, 'a']], ['id', 'v']);
        check($r->getInserted() === 1 && $nz->inTransaction(), 'in the caller\'s transaction: the load does not commit');
        $nz->rollBack();
        check(thrown(fn() => $nz->columns($S, 'ICX_PHP_B2_RB')) !== null, 'after rollBack() the table and its rows are gone');
        $nz->beginTransaction();
        $r = $nz->loadRows('icx_php_b2_ex', [[7, 'rolled', 'back']]);
        $nz->rollBack();
        check((int) $nz->query('SELECT COUNT(*) AS N FROM "' . $S . '".ICX_PHP_B2_EX WHERE ID = 7')[0]['N'] === 0,
              'rollBack() removes the rows that the load inserted into an existing table');

        /* 6b. A load that fails a check of the driver AFTER the server
         * inserted rows, in the caller's transaction: the hook removes the
         * last record from the file, so the server inserts 2 of 3 rows with
         * no error. commit() must roll back, and no row may stay. */
        SmartWireLoad::$beforeInsertHook = function (string $work): void {
            foreach (glob($work . '/*') as $f) {
                if (is_file($f)) {
                    $lines = explode("\n", rtrim((string) file_get_contents($f), "\n"));
                    array_pop($lines);
                    file_put_contents($f, implode("\n", $lines) . "\n");
                }
            }
        };
        $nz->beginTransaction();
        $e = thrown(fn() => $nz->loadRows('icx_php_b2_ex', [[81, 'a', 'b'], [82, 'c', 'd'], [83, 'e', 'f']]));
        SmartWireLoad::$beforeInsertHook = null;
        check($e instanceof SmartWireBadRowsException && str_contains($e->getMessage(), 'inserted 2 of 3'),
              'the server dropped a row with no error: the load fails', $e ? $e->getMessage() : 'no error');
        check($nz->transactionStatus() === SmartWire::TX_FAILED, 'the driver marked the caller\'s transaction failed');
        $c = thrown(fn() => $nz->commit());
        check($c instanceof SmartWireException && $c->getSqlState() === '40000', 'commit() rolls back and throws 40000');
        check((int) $nz->query('SELECT COUNT(*) AS N FROM "' . $S . '".ICX_PHP_B2_EX WHERE ID BETWEEN 81 AND 83')[0]['N'] === 0,
              'no row of the failed load was committed');

        /* 7. A plain lower-case name with ß loads into the upper-case table. */
        $r = $nz->loadRows("icx_php_b2_stra\u{DF}e", [[1]], ['id']);
        check($r->getTable() === '"' . $S . '"."' . $STRASSE . '"' && $r->isCreated(), 'a plain name with ß folds to ' . $STRASSE, $r->getTable());
        $r = $nz->loadRows("icx_php_b2_stra\u{DF}e", [[2]], ['id']);
        check(!$r->isCreated() && (int) $nz->query('SELECT COUNT(*) AS N FROM "' . $S . '"."' . $STRASSE . '"')[0]['N'] === 2,
              'a second load with the plain lower-case name finds the upper-case table');

        /* 8. The line-end rule (5.1 rule 9) through libsmartwire: the server ends "--" at CR. */
        $two = $nz->queryResult("SELECT 1 AS A --x\r, 2 AS B");
        check($two->getColumns() === ['A', 'B'], 'a -- comment ends at CR: two columns', json_encode($two->getColumns()));
        $bound = $nz->queryResult("SELECT 1 AS A --c\r, ? AS B", ['b2']);
        check($bound->getValues() === [['1', 'b2']], 'a ? after --c<CR> is bound', json_encode($bound->getValues()));
        $inj = thrown(fn() => $nz->queryParams("SELECT 1 --'\r, '\n ?", ["x' AS Y --"]));
        check($inj instanceof SmartWireException && str_contains($inj->getMessage(), 'no value was bound'), 'the injection text is refused before the send');
        foreach (["SET \"DATESTYLE\" TO 'SQL'", "SET \"datestyle\" TO 'SQL'"] as $q) {
            $e = thrown(fn() => $nz->execute($q));
            check($e instanceof SmartWireException && str_contains($e->getMessage(), 'SET DATESTYLE is refused'), 'refused: ' . $q);
        }
        $d = $nz->queryResult("SELECT DATE '2024-02-29' AS D")->getValues();
        check($d === [['2024-02-29']], 'dates still read in the ISO style', json_encode($d));

        /* 9. The refusals send nothing and the connection works. */
        check(thrown(fn() => $nz->loadRows('sales.orders', [[1]], ['id'])) instanceof InvalidArgumentException, 'a dotted plain name is refused');
        check($nz->query('SELECT 1 AS ONE')[0]['ONE'] === '1', 'the connection works at the end');
    } finally {
        $drop();
        $left = $nz->query("SELECT tablename FROM _v_table WHERE schema = '" . $S . "' AND tablename LIKE 'ICX\\_PHP\\_B2\\_%'");
        check($left === [], 'no ICX_PHP_B2_* object is left', json_encode($left));
        $nz->close();
    }
}
exec('rm -rf ' . escapeshellarg($tmp));
if ($failed) { fwrite(STDERR, "$failed FAILED\n"); exit(1); }
echo "ALL OK\n";
