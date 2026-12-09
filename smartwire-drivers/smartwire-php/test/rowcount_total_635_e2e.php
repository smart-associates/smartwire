<?php
// Live #635: execute() of a multi-statement text gives the total.
// SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
// SMARTWIRE_TEST_DB (default SWTEST). It creates SW635_PHP_T and drops it.
require __DIR__ . '/../src/SmartWire.php';
use SmartAssociates\SmartWire\SmartWire;

$hosts = array_filter(explode(',', (string) getenv('SMARTWIRE_TEST_HOSTS')));
if (!$hosts) { echo "set SMARTWIRE_TEST_HOSTS\n"; exit(2); }
$fail = false;
foreach ($hosts as $i => $host) {
    $nz = SmartWire::connect($host, getenv('SMARTWIRE_TEST_DB') ?: 'SWTEST',
                             (string) getenv('SMARTWIRE_TEST_USER'), (string) getenv('SMARTWIRE_TEST_PASSWORD'));
    $nz->execute('DROP TABLE SW635_PHP_T IF EXISTS');
    $nz->execute('CREATE TABLE SW635_PHP_T (id INT, v INT) DISTRIBUTE ON (id)');
    $n = $nz->execute('INSERT INTO SW635_PHP_T SELECT 1,0 UNION ALL SELECT 2,0 UNION ALL SELECT 3,0; '
                    . 'UPDATE SW635_PHP_T SET v=9 WHERE id<3; SELECT 1');
    $ok = $n === 5;
    $fail = $fail || !$ok;
    echo ($ok ? 'ok   ' : 'FAIL ') . 'host' . ($i + 1) . ": execute() gave $n (want 5)\n";
    $nz->execute('DROP TABLE SW635_PHP_T IF EXISTS');
    $nz->close();
}
exit($fail ? 1 : 0);
