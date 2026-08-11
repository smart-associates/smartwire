<?php
// Live E2E for the PHP driver over smartwire: connect+auth, typed real-table
// decode, NULL, injection-safe params, external tables. Both generations.
require __DIR__ . '/../src/SmartWire.php';
use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;

$fail = false;
// Hosts come from the environment so no lab address is committed.
//   SMARTWIRE_TEST_HOSTS="hostA,hostB" php live_e2e.php
$hosts = array_filter(explode(',', (string) getenv('SMARTWIRE_TEST_HOSTS')));
if (!$hosts) {
    echo "set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances\n";
    exit(2);
}
foreach ($hosts as $host) {
    try {
        $nz = SmartWire::connect($host, 'DEVELOPMENT', 'admin', 'password');
        try { $nz->execute('DROP TABLE php_e2e_t'); } catch (SmartWireException $e) {}
        $nz->execute(
            'CREATE TABLE php_e2e_t (i1 byteint, i8 bigint, f8 double precision, '
          . 'num numeric(12,3), big numeric(30,5), b bool, d date, t time, '
          . 'ts timestamp, ch char(6), vc varchar(20), nvc nvarchar(20), nul int)');
        $n = $nz->execute(
            "INSERT INTO php_e2e_t VALUES (7, 9000000000, 2.25, 1234.567, "
          . "1234567890123456789.98765, true, '2026-07-22', '13:45:06', "
          . "'2026-07-22 13:45:06.5', 'ab', 'café €', '数据 €', NULL)");
        if ($n !== 1) throw new Exception("insert count $n");

        $rows = $nz->query('SELECT * FROM php_e2e_t');
        $r = $rows[0];
        $want = ['I1'=>'7','I8'=>'9000000000','F8'=>'2.25','NUM'=>'1234.567',
                 'BIG'=>'1234567890123456789.98765','B'=>'true','D'=>'2026-07-22',
                 'T'=>'13:45:06','TS'=>'2026-07-22 13:45:06.5','CH'=>'ab    ',
                 'VC'=>'café €','NVC'=>'数据 €'];
        foreach ($want as $col => $w) {
            $got = $r[$col] ?? '<null>';
            if ($got !== $w) throw new Exception("$col: want [$w] got [$got]");
        }
        if ($r['NUL'] !== null) throw new Exception('NUL expected null');

        $p = $nz->queryParams('SELECT ?::varchar(40) AS a, ?::int AS b',
                              ["o'brien; DROP TABLE x--", 2026]);
        if ($p[0]['A'] !== "o'brien; DROP TABLE x--") throw new Exception('param str: '.$p[0]['A']);
        if ($p[0]['B'] !== '2026') throw new Exception('param int');

        // GH #4 -- a NUL in a parameter must be REFUSED. A PHP string may hold
        // one, but the C API it crosses is NUL-terminated, so accepting it would
        // send a SILENTLY TRUNCATED literal. The exception is the pass condition.
        $refused = false;
        try {
            $nz->queryParams('SELECT ?::varchar(40) AS a', ["a\0b"]);
        } catch (SmartWireException $e) {
            $refused = strpos($e->getMessage(), 'NUL byte') !== false;
            if (!$refused) throw new Exception('GH #4: rejected with the wrong error: '.$e->getMessage());
        }
        if (!$refused) throw new Exception('GH #4: a NUL parameter was ACCEPTED; it must be rejected');
        // ...and the connection stays usable (refused client-side, nothing sent).
        $after = $nz->query('SELECT 1 AS one');
        if ($after[0]['ONE'] !== '1') throw new Exception('GH #4: connection unusable after a rejected NUL');

        $f = "/tmp/php_exttab_" . str_replace('.', '_', $host) . ".dat";
        @unlink($f);
        $nz->execute("CREATE EXTERNAL TABLE '$f' USING (REMOTESOURCE 'odbc' "
          . "DELIMITER '|' ENCODING 'internal') AS SELECT i8, nvc FROM php_e2e_t");
        try { $nz->execute('DROP TABLE php_e2e_dst'); } catch (SmartWireException $e) {}
        $nz->execute('CREATE TABLE php_e2e_dst (i8 bigint, nvc nvarchar(20))');
        $nz->execute("INSERT INTO php_e2e_dst SELECT * FROM EXTERNAL '$f' "
          . "(i8 bigint, nvc nvarchar(20)) USING (REMOTESOURCE 'odbc' DELIMITER '|' ENCODING 'internal')");
        $back = $nz->query('SELECT i8, nvc FROM php_e2e_dst');
        if ($back[0]['I8'] !== '9000000000' || $back[0]['NVC'] !== '数据 €')
            throw new Exception('exttab: ' . json_encode($back[0]));
        @unlink($f);

        $nz->execute('DROP TABLE php_e2e_t');
        $nz->execute('DROP TABLE php_e2e_dst');
        $nz->close();
        echo "[$host] [OK]\n";
    } catch (Throwable $e) {
        echo "[$host] [FAIL] " . $e->getMessage() . "\n";
        $fail = true;
    }
}
exit($fail ? 1 : 0);
