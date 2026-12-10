<?php
/*
 * Live proof of #816 and #817 on one lab appliance (PHP). Opt-in: needs
 * SMARTWIRE_TEST_HOSTS (one host), _USER, _PASSWORD, _DB, and a built
 * libsmartwire (SMARTWIRE_LIB). Run with the default memory_limit=128M:
 *   php -d ffi.enable=1 -d memory_limit=128M test/live_816_e2e.php early
 *   ... stream | whole   (1,000,000 one-column rows; NPS 11.2 only)
 * Objects: t816c_* in the test database, dropped at the end.
 */
require_once __DIR__ . '/../src/SmartWire.php';
use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;

$mode = $argv[1] ?? 'early';
$failed = 0;
function check(bool $ok, string $what): void { global $failed; echo ($ok ? 'ok   ' : 'FAIL ') . "$what\n"; if (!$ok) $failed++; }
function hwm(): string { preg_match('/VmHWM:\s+(\d+)/', file_get_contents('/proc/self/status'), $m); return $m[1] . ' kB'; }

$nz = SmartWire::connect(getenv('SMARTWIRE_TEST_HOSTS'), getenv('SMARTWIRE_TEST_DB'), getenv('SMARTWIRE_TEST_USER'),
                         getenv('SMARTWIRE_TEST_PASSWORD'), 5480, 0, getenv('SMARTWIRE_LIB') ?: null);
echo 'memory_limit ' . ini_get('memory_limit') . ', start VmHWM ' . hwm() . "\n";
if ($mode === 'early') {
    $nz->execute('drop table t816c_psmall if exists');
    $nz->execute('create table t816c_psmall as select 1 as x');
    for ($i = 0; $i < 4; $i++) $nz->execute('insert into t816c_psmall select x + (select max(x) from t816c_psmall) from t816c_psmall');
    $n = 0;
    foreach ($nz->stream('select x from t816c_psmall order by x') as $row) { if (++$n === 10) break; }
    $c = $nz->query('select count(*) as n from t816c_psmall');
    check($n === 10 && $c[0]['N'] === '16', "break after 10 of 16 rows: the connection is in step (count {$c[0]['N']})");
    $sum = 0;
    foreach ($nz->stream('select x from t816c_psmall') as $row) $sum += (int) $row['X'];
    check($sum === 136, "full stream: sum 136 ($sum)");
    try { $nz->query('select * from t816c_no_such_tab'); check(false, 'missing table throws'); }
    catch (SmartWireException $e) { check($e->getSqlState() === '42P01', 'getSqlState() 42P01: ' . $e->getMessage()); }
    try { $nz->query('select 1/0'); check(false, 'divide throws'); }
    catch (SmartWireException $e) { check($e->getSqlState() === '22012', 'getSqlState() 22012: ' . $e->getMessage()); }
    $nz->execute('drop table t816c_psmall');
} else {
    $nz->execute('drop table t816c_pn if exists');
    $nz->execute('drop table t816c_pd if exists');
    $nz->execute('create table t816c_pd (x int)');
    for ($i = 0; $i < 10; $i++) $nz->execute("insert into t816c_pd values ($i)");
    $nz->execute('create table t816c_pn as select a.x*100+b.x*10+d.x as x from t816c_pd a, t816c_pd b, t816c_pd d');
    $sql = 'select a.x*1000+b.x as v from t816c_pn a cross join t816c_pn b';
    $t = microtime(true);
    register_shutdown_function(function () { echo 'at exit: PHP peak ' . memory_get_peak_usage(true) . ' B, VmHWM ' . hwm() . "\n"; });
    $n = 0;
    if ($mode === 'whole') { foreach ($nz->query($sql) as $row) $n++; }
    else { foreach ($nz->stream($sql) as $row) $n++; }
    printf("%s: %d rows in %.1f s\n", $mode, $n, microtime(true) - $t);
    check($n === 1000000, "$mode: 1,000,000 rows");
    $nz->execute('drop table t816c_pn');
    $nz->execute('drop table t816c_pd');
}
$nz->close();
echo $failed ? "live_816_e2e.php: $failed FAILED\n" : "live_816_e2e.php: all passed\n";
exit($failed ? 1 : 0);
