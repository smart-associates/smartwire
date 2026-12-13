<?php
/*
 * Live check of batch B1 (names, render hardening, transaction(), onConnect,
 * statusMessage). The test objects are ICX_PHP_B1_*, in the current schema
 * of the test user. They are dropped at the end, and the test checks that
 * none is left. Queries are tiny (NPS 7.2 restarts when a client closes its
 * socket during a running query).
 *
 * Environment: SMARTWIRE_TEST_HOSTS (comma separated), SMARTWIRE_TEST_DB,
 * SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD, SMARTWIRE_LIB.
 * Run: php -d ffi.enable=1 smartwire-php/test/b1_live.php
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
function thrown(callable $f): ?SmartWireException
{
    try { $f(); } catch (SmartWireException $e) { return $e; }
    return null;
}
$STRASSE = "ICX_PHP_B1_STRA\u{DF}E";      // NPS stores the plain name icx_php_b1_straße as ICX_PHP_B1_STRAßE

foreach (array_filter(explode(',', getenv('SMARTWIRE_TEST_HOSTS'))) as $i => $host) {
    $label = 'appliance ' . ($i + 1);
    $connect = fn(?callable $on = null) => SmartWire::connect($host, getenv('SMARTWIRE_TEST_DB'), getenv('SMARTWIRE_TEST_USER'),
        getenv('SMARTWIRE_TEST_PASSWORD'), 5480, 1, getenv('SMARTWIRE_LIB') ?: null, null, null, null, false, 60000, null, [], null, $on);
    $seen = null;
    $nz = $connect(function (SmartWire $c) use (&$seen) { $seen = $c->query('SELECT CURRENT_SCHEMA AS S')[0]['S']; });
    check($seen !== null && $seen !== '', 'onConnect ran a query after the login (schema ' . $seen . ')');
    $S = $seen;
    $drop = function () use ($nz, $S, $STRASSE) {
        foreach (["DROP VIEW $S.ICX_PHP_B1_V", "DROP VIEW $S.ICX_PHP_B1_VC", "DROP TABLE $S.ICX_PHP_B1_T", "DROP TABLE $S.\"$STRASSE\"",
                  "DROP TABLE $S.\"icx_php_b1_q\""] as $q) {
            try { $nz->execute($q); } catch (SmartWireException $e) { /* not there */ }
        }
    };
    $drop();
    try {
        $nz->execute("CREATE TABLE $S.ICX_PHP_B1_T (ID INTEGER NOT NULL, TXT VARCHAR(40) DEFAULT 'it''s ; x') DISTRIBUTE ON (ID)");
        $nz->execute("CREATE TABLE $S.icx_php_b1_stra\u{DF}e (ID INTEGER) DISTRIBUTE ON (ID)");
        $nz->execute("CREATE TABLE $S.\"icx_php_b1_q\" (ID INTEGER) DISTRIBUTE ON (ID)");
        $nz->execute("CREATE VIEW $S.ICX_PHP_B1_V AS SELECT ID FROM $S.ICX_PHP_B1_T");

        // Names (contract 5.1).
        check($nz->identifierCase() === 'UPPERCASE', 'identifierCase() is UPPERCASE');
        check(count($nz->columns(strtolower($S), 'icx_php_b1_t')) === 2, 'a plain lower-case schema and table name finds the upper-case table');
        check(count($nz->columns($S, 'icx_php_b1_stra' . "\u{DF}" . 'e')) === 1,
              'the plain name icx_php_b1_stra' . "\u{DF}" . 'e finds the table stored as ICX_PHP_B1_STRA' . "\u{DF}" . 'E');
        check(thrown(fn() => $nz->columns($S, '"icx_php_b1_t"'))?->getSqlState() === '42704', 'a quoted lower-case name of an upper-case table is not found (42704)');
        check(count($nz->columns($S, '"icx_php_b1_q"')) === 1, 'a quoted name keeps its case and finds the lower-case table');
        check(count($nz->tables(strtolower($S), 'icx\\_php\\_b1\\_%')) === 2 && count($nz->tables(strtolower($S), '"icx\\_php\\_b1\\_%"')) === 1,
              'a plain LIKE pattern folds (2 upper-case tables); a quoted pattern keeps its case (1 lower-case table)');
        check(count($nz->keys(strtolower($S), 'icx_php_b1_t')) === 4, 'keys() with plain lower-case names');
        check(thrown(fn() => $nz->keys($S, 'icx_php_b1_none'))?->getSqlState() === '42704', 'keys() of a table that does not exist throws 42704');
        $ddl = $nz->ddl('table', strtolower($S), 'icx_php_b1_t');
        check(str_contains($ddl, "DEFAULT 'it''s ; x'"), "ddl() with plain names; a default with a quote and a ; stays data");
        $exp = $nz->exportDdl(strtolower($S));
        $mine = array_values(array_filter($exp, fn($x) => str_contains(strtok($x, "\n"), 'ICX_PHP_B1_') || str_contains(strtok($x, "\n"), 'icx_php_b1_')));
        check(count($mine) >= 4, 'exportDdl(lower-case schema) exports the schema: ' . count($mine) . ' statements are ours');
        check(thrown(fn() => $nz->exportDdl('"' . strtolower($S) . '"'))?->getSqlState() === '42704', 'exportDdl() of the quoted lower-case schema finds no schema (42704)');

        // Render hardening: a view definition that ends in a -- comment is refused.
        $nz->execute("CREATE VIEW $S.ICX_PHP_B1_VC AS SELECT ID FROM $S.ICX_PHP_B1_T -- trailing");
        $def = $nz->catalogQuery('view', ['schema' => $S, 'view' => 'ICX_PHP_B1_VC']);
        echo "[$label] stored definition: " . json_encode($def[0]['definition'] ?? null) . "\n";
        $e = thrown(fn() => $nz->ddl('view', $S, 'ICX_PHP_B1_VC'));
        $stored = (string) ($def[0]['definition'] ?? '');
        if (str_contains($stored, '--')) {
            check($e !== null && str_contains($e->getMessage(), "'--' comment"), 'a view definition with a trailing -- comment is refused: ' . ($e?->getMessage() ?? 'no error'));
        } else {
            check($e === null, 'NPS dropped the comment from the stored definition, so there is nothing to refuse');
        }

        // Render hardening on a live row: the owner of a view writes a comment with a ';'. The shipped rule
        // puts it into a quoted literal, so it stays data. A site rule that puts the raw text into the SQL is refused.
        $nz->execute("COMMENT ON VIEW $S.ICX_PHP_B1_V IS 'x; DROP TABLE ICX_PHP_B1_T'");
        check(str_contains($nz->ddl('view', $S, 'ICX_PHP_B1_V'), "IS 'x; DROP TABLE ICX_PHP_B1_T';"), 'a ; in a view comment stays data in the shipped rule (a literal)');
        $site = json_decode(file_get_contents(__DIR__ . '/../../catalog-queries.json'), true);
        foreach ($site['ddl']['objects'] as &$o) {
            if ($o['object'] === 'view') {
                $o['clauses']['comment']['template'] = 'COMMENT ON VIEW {schema:ident}.{view:ident} IS {description}';
            }
        }
        unset($o);
        $nz->setCatalog(json_encode($site));
        $e = thrown(fn() => $nz->ddl('view', $S, 'ICX_PHP_B1_V'));
        check($e !== null && str_contains($e->getMessage(), "holds a ';' outside a literal"),
              "a site rule with the raw comment: the ';' is refused: " . ($e?->getMessage() ?? 'no error'));
        $nz->setCatalog(null);
        check(count($nz->columns($S, 'ICX_PHP_B1_T')) === 2, 'the table is still there: nothing was run');

        // transaction(): commit, rollback, refusals, statusMessage.
        $nz->transaction(fn(SmartWire $c) => $c->execute("INSERT INTO $S.ICX_PHP_B1_T (ID) VALUES (1)"));
        check($nz->query("SELECT COUNT(*) AS N FROM $S.ICX_PHP_B1_T")[0]['N'] === '1', 'transaction() committed the row');
        check($nz->statusMessage() === 'SELECT', 'statusMessage() is SELECT after a query');
        $nz->execute("INSERT INTO $S.ICX_PHP_B1_T (ID) VALUES (2)");
        check($nz->statusMessage() === 'INSERT 0 1', 'statusMessage() is INSERT 0 1 after an INSERT: ' . var_export($nz->statusMessage(), true));
        $mine1 = new RuntimeException('b1');
        $got = null;
        try { $nz->transaction(function (SmartWire $c) use ($S, $mine1) { $c->execute("INSERT INTO $S.ICX_PHP_B1_T (ID) VALUES (3)"); throw $mine1; }); } catch (RuntimeException $e) { $got = $e; }
        check($got === $mine1 && $nz->query("SELECT COUNT(*) AS N FROM $S.ICX_PHP_B1_T")[0]['N'] === '2', 'transaction() rolled the row back and rethrew the exception');
        $e = thrown(fn() => $nz->transaction(function (SmartWire $c) use ($S) { $c->execute("INSERT INTO $S.ICX_PHP_B1_T (ID) VALUES (4)"); $c->execute('COMMIT'); }));
        check($e !== null && str_contains($e->getMessage(), 'COMMIT or ROLLBACK in the SQL text')
              && $nz->query("SELECT COUNT(*) AS N FROM $S.ICX_PHP_B1_T")[0]['N'] === '2' && !$nz->inTransaction(),
              'COMMIT in SQL text inside transaction() is refused; the INSERT before it was rolled back');
        $e = thrown(fn() => $nz->transaction(function (SmartWire $c) use ($S) { $c->execute("INSERT INTO $S.ICX_PHP_B1_T (ID) VALUES (5)"); $c->commit(); }));
        check($e !== null && !$nz->inTransaction() && $nz->query("SELECT COUNT(*) AS N FROM $S.ICX_PHP_B1_T")[0]['N'] === '2',
              'commit() inside transaction() is refused; the block rolled back');
        $e = thrown(fn() => $nz->transaction(function (SmartWire $c) { try { $c->query('SELECT 1/0'); } catch (SmartWireException $x) { } }));
        check($e !== null && $e->getSqlState() === '40000' && !$nz->inTransaction(), 'a failed statement that the block caught: the end throws 40000');
    } finally {
        $drop();
        $left = array_merge($nz->objects($S, 'ICX\\_PHP\\_B1%'), $nz->objects($S, '"icx\\_php\\_b1%"'));
        check($left === [], 'no test object is left' . ($left === [] ? '' : ': ' . json_encode(array_column($left, 'tablename'))));
        $nz->close();
    }
}
echo $failed === 0 ? "ALL OK\n" : "$failed FAILED\n";
exit($failed === 0 ? 0 : 1);
