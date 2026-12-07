<?php
/*
 * Live test for #188 through the PHP binding: setQueryTimeout() cancels a
 * running statement and the connection stays usable. Light on purpose: an
 * NZPLSQL WHILE loop of about 5 s (no table data) is cancelled after 1 s.
 * The procedure SW188_P_SPIN is dropped at the end. The password is never
 * printed.
 *
 *   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
 *   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... \
 *   php -d ffi.enable=1 smartwire-php/test/cancel_e2e.php
 */
require_once __DIR__ . '/../src/SmartWire.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;

$lib = getenv('SMARTWIRE_LIB') ?: null;
$user = (string) getenv('SMARTWIRE_TEST_USER');
$pass = (string) getenv('SMARTWIRE_TEST_PASSWORD');
$db = (string) getenv('SMARTWIRE_TEST_DB');
$hosts = array_filter(explode(',', (string) getenv('SMARTWIRE_TEST_HOSTS')));
if (!$hosts || $user === '' || $pass === '' || $db === '') {
    echo "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB\n";
    exit(2);
}

const CREATE = <<<'SQL'
CREATE OR REPLACE PROCEDURE SW188_P_SPIN() RETURNS INTEGER LANGUAGE NZPLSQL AS
BEGIN_PROC
DECLARE
  t0 TIMESTAMP;
  n INTEGER := 0;
BEGIN
  t0 := timeofday()::timestamp;
  WHILE timeofday()::timestamp < t0 + interval '5 seconds' AND n < 50000000 LOOP
    n := n + 1;
  END LOOP;
  RETURN n;
END;
END_PROC;
SQL;

$fail = false;
function check(string $host, bool $ok, string $what): void
{
    global $fail;
    echo "[$host] " . ($ok ? 'ok   ' : 'FAIL ') . "$what\n";
    if (!$ok) $fail = true;
}

foreach ($hosts as $host) {
    try {
        $nz = SmartWire::connect($host, $db, $user, $pass, 5480, 0, $lib);
    } catch (SmartWireException $e) {
        check($host, false, 'connect: ' . $e->getMessage());
        continue;
    }
    $nz->query(CREATE);
    $nz->setQueryTimeout(1000);
    $t0 = microtime(true);
    $err = '';
    try {
        $nz->query('CALL SW188_P_SPIN()');
    } catch (SmartWireException $e) {
        $err = $e->getMessage();
    }
    $dt = (int) ((microtime(true) - $t0) * 1000);
    check($host, str_contains($err, 'timed out after 1000 ms') && $dt < 4500
                 && (str_contains($err, 'Query was cancelled')
                     || str_contains($err, 'Current transaction block is aborted')),
          "timeout: cancelled after $dt ms: $err");
    $nz->setQueryTimeout(0);
    check($host, $nz->query('SELECT 42 AS v') === [['V' => '42']], 'after the timeout, SELECT 42 = 42');
    $nz->query('DROP PROCEDURE SW188_P_SPIN()');
    $left = $nz->query("SELECT COUNT(*) AS n FROM _v_object_data WHERE objname LIKE 'SW188_P%'");
    check($host, $left === [['N' => '0']], 'no SW188_P objects remain');
    $nz->close();
}
echo $fail ? "cancel_e2e: FAILED\n" : "cancel_e2e: all ok\n";
exit($fail ? 1 : 0);
