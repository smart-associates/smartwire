<?php
/*
 * Live check for #664 (not part of CI): no-FROM BOOLEAN and VARBINARY equal
 * the table path. Env: SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER,
 * SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB. Creates SW664_P and drops it.
 * Run: php -d ffi.enable=1 smartwire-php/test/text_row_types_664_live.php
 */
require_once __DIR__ . '/../src/SmartWire.php';

use SmartAssociates\SmartWire\SmartWire;

$lib = getenv('SMARTWIRE_LIB') ?: __DIR__ . '/../../smartwire-c/build/libsmartwire.so';
$fail = 0;
foreach (explode(',', (string) getenv('SMARTWIRE_TEST_HOSTS')) as $i => $h) {
    $nz = SmartWire::connect($h, getenv('SMARTWIRE_TEST_DB'), getenv('SMARTWIRE_TEST_USER'),
        getenv('SMARTWIRE_TEST_PASSWORD'), 5480, 0, $lib);
    $nz->query('DROP TABLE SW664_P IF EXISTS');
    $nz->query('CREATE TABLE SW664_P (b boolean, vb varbinary(8)) DISTRIBUTE ON RANDOM');
    $nz->query("INSERT INTO SW664_P VALUES (true, hex_to_binary('00ff')::varbinary(8))");
    $t = $nz->query('SELECT b, vb FROM SW664_P')[0];
    $n = $nz->query("SELECT true AS b, hex_to_binary('00ff')::varbinary(8) AS vb")[0];
    $nz->query('DROP TABLE SW664_P IF EXISTS');
    $ok = ($t['B'] ?? 1) === ($n['B'] ?? 2) && ($t['VB'] ?? 1) === ($n['VB'] ?? 2) && bin2hex($n['VB']) === '00ff';
    echo ($ok ? 'ok   ' : 'FAIL ') . 'host' . ($i + 1) . ' table=' . json_encode([$t['B'], bin2hex($t['VB'])])
        . ' nofrom=' . json_encode([$n['B'], bin2hex($n['VB'])]) . "\n";
    $fail += !$ok;
    $nz->close();
}
exit($fail ? 1 : 0);
