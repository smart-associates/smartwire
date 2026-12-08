<?php
/*
 * Live E2E for #235 through the PHP binding: a call after close() throws,
 * SQL with a NUL byte is refused, duplicate column names lose no value,
 * false binds into a BOOLEAN and an INTEGER column, an array parameter is
 * refused. Creates only SW235_* objects and drops them; the last check
 * proves that none remain.
 *
 * Hosts and the login come from the environment, so no lab address or
 * password is committed:
 *   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
 *   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... \
 *   php -d ffi.enable=1 smartwire-php/test/issue235_e2e.php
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

foreach ($hosts as $host) {
    try {
        $nz = SmartWire::connect($host, $db, $user, $pass, 5480, 0, $lib);
        try { $nz->execute('DROP TABLE SW235_T'); } catch (SmartWireException $e) {}

        // 2. NUL in the SQL text: refused, and the connection stays usable
        $e = raises(fn() => $nz->query("select 1 as a\0, 2 as b"));
        check($host, $e !== null && str_contains($e->getMessage(), 'NUL byte'), 'query() refuses a NUL byte');
        $e = raises(fn() => $nz->queryMulti("select 1 as a\0; select 2 as b"));
        check($host, $e !== null && str_contains($e->getMessage(), 'NUL byte'), 'queryMulti() refuses a NUL byte');
        check($host, $nz->query('select 1 as a, 2 as b') === [['A' => '1', 'B' => '2']],
              'the connection answers after the refusal');

        // 3. duplicate column names
        $e = raises(fn() => $nz->query('select 1 as a, 2 as a'));
        check($host, $e !== null && str_contains($e->getMessage(), '"A"'), 'query() refuses duplicate names');
        $r = $nz->queryResult('select 1 as a, 2 as a');
        check($host, $r->getColumns() === ['A', 'A'] && $r->getValues() === [['1', '2']],
              'queryResult() keeps both values');
        $m = $nz->queryMulti('select 1 as a, 2 as a');
        check($host, $m[0]->getValues() === [['1', '2']], 'queryMulti() keeps both values');

        // 4. false and true into BOOLEAN and INTEGER columns; arrays refused
        $nz->execute('CREATE TABLE SW235_T (id int, b boolean, i int)');
        $nz->queryParams('INSERT INTO SW235_T VALUES (?, ?, ?)', [1, false, false]);
        $nz->queryParams('INSERT INTO SW235_T VALUES (?, ?, ?)', [2, true, true]);
        $rows = $nz->query('SELECT id, b, i FROM SW235_T ORDER BY id');
        echo "[$host] stored: " . json_encode($rows) . "\n";
        check($host, count($rows) === 2 && in_array($rows[0]['B'], ['f', 'false', '0'], true)
              && $rows[0]['I'] === '0', 'false is stored as a false boolean and integer 0');
        check($host, in_array($rows[1]['B'], ['t', 'true', '1'], true) && $rows[1]['I'] === '1',
              'true is stored as a true boolean and integer 1');
        check($host, $nz->queryParams('SELECT COUNT(*) AS n FROM SW235_T WHERE b = ?', [false]) === [['N' => '1']],
              'false works in a WHERE clause');
        $e = raises(fn() => $nz->queryParams('INSERT INTO SW235_T VALUES (?, ?, ?)', [3, [1], 0]));
        check($host, $e !== null && str_contains($e->getMessage(), 'parameter 2'), 'an array parameter is refused');
        check($host, $nz->query('SELECT COUNT(*) AS n FROM SW235_T') === [['N' => '2']], 'no row from the refused insert');

        $nz->execute('DROP TABLE SW235_T');
        check($host, $nz->query("SELECT COUNT(*) AS n FROM _v_table WHERE tablename LIKE 'SW235%'") === [['N' => '0']],
              'no SW235_* object remains');

        // 1. every call after close() throws "connection closed"
        $nz->close();
        foreach (['query' => fn() => $nz->query('select 1'),
                  'queryMulti' => fn() => $nz->queryMulti('select 1'),
                  'queryParams' => fn() => $nz->queryParams('select ?', [1]),
                  'queryResult' => fn() => $nz->queryResult('select 1'),
                  'execute' => fn() => $nz->execute('select 1'),
                  'updateCount' => fn() => $nz->updateCount()] as $name => $fn) {
            $e = raises($fn);
            check($host, $e !== null && $e->getMessage() === 'connection closed', "$name after close() throws");
        }
    } catch (\Throwable $e) {
        check($host, false, 'unexpected ' . get_class($e) . ': ' . $e->getMessage());
    }
}
echo "passed $pass_n, failed $fail_n\n";
exit($fail_n ? 1 : 0);
