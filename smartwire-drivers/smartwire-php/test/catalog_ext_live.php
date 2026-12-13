<?php
/*
 * Live check of the catalog extension (CATALOG-AND-LOAD.md sections 3 to 5):
 * each new catalog method once, the DDL of an external table (render, drop,
 * run, compare the catalog rows), and exportDdl() of a test schema.
 * The test objects are ICX_PHP_*, in their own schema. They are dropped at
 * the end. Small catalog queries only (NPS 7.2).
 *
 * Environment: SMARTWIRE_TEST_HOSTS (comma separated), SMARTWIRE_TEST_DB,
 * SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD, SMARTWIRE_LIB.
 * Run: php -d ffi.enable=1 smartwire-php/test/catalog_ext_live.php
 */
require_once __DIR__ . '/../src/SmartWire.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;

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
// The test user may not create a schema: the objects go to its current schema.
function drops(string $s): array
{
    return ["DROP VIEW $s.ICX_PHP_V", "DROP TABLE $s.ICX_PHP_E", "DROP TABLE $s.ICX_PHP_T", "DROP SEQUENCE $s.ICX_PHP_Q"];
}
function drop_all(SmartWire $nz, string $s): void
{
    foreach (drops($s) as $q) {
        try { $nz->execute($q); } catch (SmartWireException $e) { /* not there: nothing to drop */ }
    }
}
const VOLATILE = ['objid' => 1];

foreach (array_filter(explode(',', getenv('SMARTWIRE_TEST_HOSTS'))) as $i => $host) {
    $label = 'appliance ' . ($i + 1);
    $nz = SmartWire::connect($host, getenv('SMARTWIRE_TEST_DB'), getenv('SMARTWIRE_TEST_USER'),
        getenv('SMARTWIRE_TEST_PASSWORD'), 5480, 1, getenv('SMARTWIRE_LIB') ?: null);
    $db = getenv('SMARTWIRE_TEST_DB');
    $S = $nz->query('SELECT CURRENT_SCHEMA AS S')[0]['S'];
    drop_all($nz, $S);
    try {
        foreach ([
            "CREATE TABLE $S.ICX_PHP_T (ID INTEGER NOT NULL, NAME VARCHAR(20)) DISTRIBUTE ON (ID)",
            "CREATE EXTERNAL TABLE $S.ICX_PHP_E (ID INTEGER, NAME VARCHAR(20)) USING (DATAOBJECT('/tmp/icx_php_e.dat')"
                . " DELIMITER ',' NULLVALUE '' MAXERRORS 3 SKIPROWS 1 DATESTYLE 'YMD' INCLUDEHEADER TRUE)",
            "CREATE VIEW $S.ICX_PHP_V AS SELECT ID FROM $S.ICX_PHP_T",
            "CREATE SEQUENCE $S.ICX_PHP_Q AS BIGINT START WITH 5",
        ] as $q) { $nz->execute($q); }

        // Each new method once. The password user has no ADMIN: a short list is valid.
        $calls = [
            'tableSizes' => fn() => $nz->tableSizes($S, 'ICX\\_PHP\\_%'),
            'sessions' => fn() => $nz->sessions(),
            'runningQueries' => fn() => $nz->runningQueries(),
            'queryHistory' => fn() => $nz->queryHistory(),
            'users' => fn() => $nz->users(),
            'groups' => fn() => $nz->groups(),
            'groupMembers' => fn() => $nz->groupMembers(),
            'functions' => fn() => $nz->functions($S, 'ICX\\_PHP\\_%'),
            'aggregates' => fn() => $nz->aggregates($S, 'ICX\\_PHP\\_%'),
            'objects' => fn() => $nz->objects($S, 'ICX\\_PHP\\_%'),
            'plainViews' => fn() => $nz->plainViews($S, 'ICX\\_PHP\\_%'),
            'externalTable' => fn() => $nz->externalTable($S, 'ICX_PHP_E'),
        ];
        $counts = [];
        foreach ($calls as $name => $call) {
            $rows = $call();
            $counts[$name] = count($rows);
            check(is_array($rows), "$name() returned a list", '');
        }
        echo "[$label] row counts: " . json_encode($counts) . "\n";
        check($counts['objects'] === 4 && $counts['plainViews'] === 1 && $counts['tableSizes'] === 2 && $counts['externalTable'] === 1,
              'objects() lists 4 objects, plainViews() 1 view, tableSizes() 2 tables, externalTable() 1 row');
        check($counts['functions'] === 0 && $counts['aggregates'] === 0, 'no user function or aggregate in the test schema');

        // External table DDL: render, drop, run, compare.
        $before = $nz->externalTable($S, 'ICX_PHP_E');
        $ddl = $nz->ddlStatements('external_table', ['database' => $db, 'schema' => $S, 'relation' => 'ICX_PHP_E']);
        echo "[$label] external table DDL:\n" . implode("\n", $ddl) . "\n";
        check(str_contains($ddl[0], "DATAOBJECT ('/tmp/icx_php_e.dat')") && str_contains($ddl[0], 'SKIPROWS 1')
              && str_contains($ddl[0], 'INCLUDEHEADER TRUE'), 'the external table DDL holds the options that were set');
        $nz->execute("DROP TABLE $S.ICX_PHP_E");
        foreach ($ddl as $st) { $nz->execute(rtrim($st, ';')); }
        $after = $nz->externalTable($S, 'ICX_PHP_E');
        $strip = fn(array $rows) => array_map(fn($r) => array_diff_key($r, VOLATILE), $rows);
        check($strip($before) === $strip($after), 'the catalog row of the external table is the same after DDL, drop and re-create');
        check($nz->ddl('external_table', $S, 'ICX_PHP_E', $db) === implode("\n", $ddl), 'ddl() of an external table equals ddlStatements() joined');

        // Export of the test schema.
        $all = $nz->exportDdl($S, $db);
        // The schema may hold other objects: look at the ICX_PHP_* statements only.
        $mine = fn(array $st) => array_values(array_filter($st, fn($x) => str_contains(strtok($x, "\n"), 'ICX_PHP_')));
        $exp = $mine($all);
        echo "[$label] export of $S (" . count($all) . " statements, " . count($exp) . " are ours):\n" . implode("\n", $exp) . "\n";
        $heads = array_map(fn($t) => strtok($t, "\n("), $exp);
        check(count(array_filter($exp, fn($t) => str_starts_with($t, 'CREATE SEQUENCE'))) === 1
              && count(array_filter($exp, fn($t) => str_starts_with($t, 'CREATE TABLE'))) === 1
              && count(array_filter($exp, fn($t) => str_starts_with($t, 'CREATE EXTERNAL TABLE'))) === 1
              && count(array_filter($exp, fn($t) => str_starts_with($t, 'CREATE OR REPLACE VIEW'))) === 1,
              'the export holds the sequence, the table, the external table and the view');
        $pos = fn(string $n) => array_keys(array_filter($exp, fn($t) => str_starts_with($t, $n)))[0] ?? -1;
        check($pos('CREATE SEQUENCE') < $pos('CREATE TABLE') && $pos('CREATE TABLE') < $pos('CREATE EXTERNAL TABLE')
              && $pos('CREATE EXTERNAL TABLE') < $pos('CREATE OR REPLACE VIEW'), 'the export order is sequence, table, external table, view');
        $only = $mine($nz->exportDdl($S, $db, ['VIEW']));
        check(count($only) === 1 && str_starts_with($only[0], 'CREATE OR REPLACE VIEW'), 'a filtered export (objects = [VIEW]) gives the view only');
        $msg = null;
        // A plain lower-case name folds to the schema (names rule); the same name in double quotes is the exact name.
        try { $nz->exportDdl('"' . strtolower($S) . '"', $db); } catch (SmartWireException $e) { $msg = $e->getSqlState(); }
        check($msg === '42704', 'a quoted schema name in the wrong case is not found (42704)');
        $msg = null;
        try { $nz->exportDdl($S, $db, []); } catch (SmartWireException $e) { $msg = $e->getMessage(); }
        check($msg !== null && str_contains($msg, 'objects is empty'), 'an empty objects list is an error');

        // Run the exported DDL in a copy: drop the objects, run the statements, export again, compare.
        foreach (drops($S) as $q) { $nz->execute($q); }
        foreach ($exp as $st) { $nz->execute(rtrim($st, ';')); }
        check($mine($nz->exportDdl($S, $db)) === $exp, 'the export, run on the emptied schema, gives the same export again');
    } finally {
        drop_all($nz, $S);
        $left = $nz->objects($S, 'ICX\\_PHP\\_%');
        check($left === [], 'no test object is left');
        $nz->close();
    }
}
echo $failed === 0 ? "ALL OK\n" : "$failed FAILED\n";
exit($failed === 0 ? 0 : 1);
