<?php
/*
 * Live E2E for #280 through the PHP binding: a bound float is stored as
 * exactly the same DOUBLE PRECISION value, whatever the 'precision' ini
 * setting is, and NAN, INF and -INF are refused before the send.
 *
 * Each value goes in through queryParams(). The check compares the stored
 * value on the server with a literal that holds all 17 significant digits,
 * written into the SQL text by hand (not through the driver's float
 * rendering). Before the fix, 1.2345678901234567 was stored as
 * 1.2345678901235 and the comparison failed.
 *
 * Creates only SW280_T and drops it; the last check proves that it is gone.
 * Hosts and the login come from the environment:
 *   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
 *   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... \
 *   php -d ffi.enable=1 smartwire-php/test/float_param_280_e2e.php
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

// The default 14 digits: the setting that lost digits before the fix.
ini_set('precision', '14');

// [value, the exact text of the value with 17 significant digits]
$values = [
    [1.2345678901234567, '1.2345678901234567'],
    [0.30000000000000004, '0.30000000000000004'],
    [0.1, '0.10000000000000001'],
    [-2.5, '-2.5'],
    [3.0, '3'],
    [123456789012345.67, '123456789012345.67'],
    [1e15, '1E+15'],
    [1.5e300, '1.5E+300'],
    [PHP_FLOAT_MAX, '1.7976931348623157E+308'],
    [-PHP_FLOAT_MIN, '-2.2250738585072014E-308'],
    [1e-300, '1.0000000000000001E-300'],
];

foreach ($hosts as $host) {
    try {
        $nz = SmartWire::connect($host, $db, $user, $pass, 5480, 0, $lib);
        try { $nz->execute('DROP TABLE SW280_T'); } catch (SmartWireException $e) {}
        $nz->execute('CREATE TABLE SW280_T (ID INTEGER, F DOUBLE PRECISION, N INTEGER) DISTRIBUTE ON RANDOM');
        try {
            foreach ($values as $k => [$v, $exact]) {
                $nz->queryParams('INSERT INTO SW280_T (ID, F) VALUES (?, ?)', [$k, $v]);
                $r = $nz->query("SELECT COUNT(*) AS N FROM SW280_T WHERE ID = $k AND F = CAST('$exact' AS DOUBLE PRECISION)");
                check($host, $r === [['N' => '1']], sprintf('%.17e is stored exactly (%s)', $v, json_encode($r)));
            }
            // The same float read back through the driver as text.
            $r = $nz->query('SELECT F FROM SW280_T WHERE ID = 0');
            echo "[$host] info: NPS returns 1.2345678901234567 as " . json_encode($r[0]['F'] ?? null) . "\n";

            // 3.0 renders as '3', so an INTEGER column accepts it.
            $nz->queryParams('INSERT INTO SW280_T (ID, N) VALUES (?, ?)', [100, 3.0]);
            $r = $nz->query('SELECT N FROM SW280_T WHERE ID = 100');
            check($host, $r === [['N' => '3']], 'float 3.0 goes into an INTEGER column as 3');

            // What NPS itself does with a quoted non-finite text (information).
            foreach (['NaN', 'Infinity', '-Infinity'] as $word) {
                try {
                    $r = $nz->query("SELECT CAST('$word' AS DOUBLE PRECISION) AS X");
                    echo "[$host] info: CAST('$word' AS DOUBLE PRECISION) = " . json_encode($r) . "\n";
                } catch (SmartWireException $e) {
                    echo "[$host] info: CAST('$word' AS DOUBLE PRECISION) fails: " . $e->getMessage() . "\n";
                }
            }
            // The driver refuses them before the send.
            foreach (['NAN' => NAN, 'INF' => INF, '-INF' => -INF] as $name => $v) {
                $e = null;
                try {
                    $nz->queryParams('INSERT INTO SW280_T (ID, F) VALUES (?, ?)', [200, $v]);
                } catch (SmartWireException $t) {
                    $e = $t;
                }
                check($host, $e !== null && str_contains($e->getMessage(), 'finite'), "$name is refused");
            }
            $r = $nz->query('SELECT COUNT(*) AS N FROM SW280_T WHERE ID = 200');
            check($host, $r === [['N' => '0']], 'no row of a refused value is stored');
        } finally {
            $nz->execute('DROP TABLE SW280_T');
        }
        $r = $nz->query("SELECT COUNT(*) AS N FROM _V_TABLE WHERE TABLENAME = 'SW280_T'");
        check($host, $r === [['N' => '0']], 'SW280_T is dropped');
        $nz->close();
    } catch (\Throwable $e) {
        check($host, false, 'run: ' . $e->getMessage());
    }
}
echo "passed $pass_n, failed $fail_n\n";
exit($fail_n ? 1 : 0);
