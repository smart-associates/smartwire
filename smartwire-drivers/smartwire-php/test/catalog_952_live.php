<?php
/*
 * Live check for #952 part 4: the catalog API and the DDL reconstruction
 * against real appliances.
 *
 * 1. Make the test objects I952C_*: tables with keys, DISTRIBUTE ON,
 *    ORGANIZE ON, NOT NULL, DEFAULT and comments, a RANDOM table, quoted
 *    names (mixed case, a reserved word, a space and a hyphen), two views, a
 *    procedure, a sequence and a synonym.
 * 2. Call each catalog method and check its rows against the objects.
 * 3. Render the DDL of each object. When python3 is there, render it also
 *    with the reference reader packaging/catalog_queries.py through the
 *    Python driver of this repository, and compare the texts.
 * 4. Drop the objects, run the DDL, and compare the catalog rows before and
 *    after.
 * 5. Drop every test object and check that none is left.
 * Small catalog queries only (NPS 7.2).
 *
 * Environment: SMARTWIRE_TEST_HOSTS (host list, comma separated),
 * SMARTWIRE_TEST_DB, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
 * SMARTWIRE_LIB.
 * Run: php -d ffi.enable=1 smartwire-php/test/catalog_952_live.php
 */
require_once __DIR__ . '/../src/SmartWire.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;

$failed = 0;
$label = '';
function check(bool $ok, string $what, string $detail = ''): void
{
    global $failed, $label;
    if ($ok) {
        echo "[$label] ok $what\n";
    } else {
        fwrite(STDERR, "[$label] FAIL: $what $detail\n");
        $failed++;
    }
}

foreach (['SMARTWIRE_TEST_HOSTS', 'SMARTWIRE_TEST_DB', 'SMARTWIRE_TEST_USER', 'SMARTWIRE_TEST_PASSWORD'] as $k) {
    if ((string) getenv($k) === '') {
        fwrite(STDERR, "FAIL: set $k\n");
        exit(1);
    }
}

const SETUP = [
    "CREATE TABLE I952C_PARENT (ID INTEGER NOT NULL, CODE VARCHAR(10) NOT NULL,"
    . " CONSTRAINT I952C_PARENT_PK PRIMARY KEY (ID), CONSTRAINT I952C_PARENT_UQ UNIQUE (CODE)) DISTRIBUTE ON (ID)",
    "CREATE TABLE I952C_T (ID INTEGER NOT NULL, CUST VARCHAR(20) NOT NULL DEFAULT 'x',"
    . " AMT NUMERIC(12,3) DEFAULT 0, CREATED TIMESTAMP DEFAULT NOW(), PID INTEGER,"
    . " NOTE NATIONAL CHARACTER VARYING(30), CONSTRAINT I952C_T_PK PRIMARY KEY (ID, CUST),"
    . " CONSTRAINT I952C_T_UQ UNIQUE (AMT, CREATED), CONSTRAINT I952C_T_FK FOREIGN KEY (PID)"
    . " REFERENCES I952C_PARENT (ID) ON DELETE CASCADE) DISTRIBUTE ON (CUST, ID) ORGANIZE ON (CREATED, AMT)",
    "CREATE TABLE I952C_R (X INTEGER) DISTRIBUTE ON RANDOM",
    'CREATE TABLE "I952C_Mixed" ("select" INTEGER NOT NULL, "Col Q-x" VARCHAR(20) NOT NULL, "lower_c" INTEGER,'
    . ' CONSTRAINT "i952c_mixed_fk" FOREIGN KEY ("select", "Col Q-x") REFERENCES I952C_T (ID, CUST))'
    . ' DISTRIBUTE ON ("Col Q-x") ORGANIZE ON ("lower_c")',
    'CREATE TABLE "I952C Q-T" ("A b" INTEGER) DISTRIBUTE ON RANDOM',
    'CREATE VIEW "I952C_vMixed" AS SELECT "select", "Col Q-x" FROM "I952C_Mixed"',
    "CREATE SYNONYM I952C_S FOR I952C_T",
    "COMMENT ON TABLE I952C_T IS 'issue 952 table'",
    "COMMENT ON COLUMN I952C_T.CUST IS 'customer''s name'",
    "CREATE VIEW I952C_V AS SELECT ID, CUST FROM I952C_T WHERE AMT > 0",
    "COMMENT ON VIEW I952C_V IS 'issue 952 view'",
    "CREATE SEQUENCE I952C_SEQ AS BIGINT START WITH 5 INCREMENT BY 3 MINVALUE 1 MAXVALUE 1000 CYCLE",
    "CREATE OR REPLACE PROCEDURE I952C_P(INTEGER, VARCHAR(20)) RETURNS INTEGER EXECUTE AS CALLER"
    . " LANGUAGE NZPLSQL AS\nBEGIN_PROC\nDECLARE\n  n ALIAS FOR \$1;\nBEGIN\n  RETURN n + 1;\nEND;\nEND_PROC",
    "COMMENT ON PROCEDURE I952C_P(INTEGER, VARCHAR(20)) IS 'issue 952 procedure'",
];
// Dependants first.
const DROPS = ["DROP SYNONYM I952C_S", "DROP VIEW I952C_V", 'DROP VIEW "I952C_vMixed"',
    "DROP PROCEDURE I952C_P(INTEGER, VARCHAR(20))", "DROP SEQUENCE I952C_SEQ", 'DROP TABLE "I952C_Mixed"',
    'DROP TABLE "I952C Q-T"', "DROP TABLE I952C_T", "DROP TABLE I952C_PARENT", "DROP TABLE I952C_R"];
const TABLES = ['I952C_PARENT', 'I952C_R', 'I952C_T', 'I952C_Mixed', 'I952C Q-T'];
const ARGS = '(INTEGER, CHARACTER VARYING(20))';
// A re-create changes the object ids. PROCEDURESIGNATURE keeps the name as
// the CREATE wrote it: the rendered DDL quotes it.
const VOLATILE = ['objid' => 1, 'createdate' => 1, 'schemaid' => 1, 'proceduresignature' => 1];

function drop_all(SmartWire $nz): void
{
    foreach (DROPS as $q) {
        try {
            $nz->execute($q);
        } catch (SmartWireException $e) {
            // The object is not there: nothing to drop. Another error shows
            // in the "none is left" check at the end.
        }
    }
}

/** The DDL plan: [kind, parameters] for each test object. */
function plan(string $db, string $schema): array
{
    $base = ['database' => $db, 'schema' => $schema];
    $plan = [];
    foreach (TABLES as $t) $plan[] = ['table', $base + ['relation' => $t]];
    $plan[] = ['view', $base + ['view' => 'I952C_V']];
    $plan[] = ['view', $base + ['view' => 'I952C_vMixed']];
    $plan[] = ['procedure', $base + ['procedure' => 'I952C_P', 'arguments' => ARGS]];
    $plan[] = ['sequence', $base + ['sequence' => 'I952C_SEQ']];
    $plan[] = ['synonym', $base + ['synonym' => 'I952C_S']];
    return $plan;
}

/** The catalog rows of every test object, without the values that a re-create changes. */
function snapshot(SmartWire $nz, string $db, string $schema): array
{
    $calls = [];
    foreach (TABLES as $t) {
        foreach (['table', 'columns', 'distribution_columns', 'organize_columns', 'primary_key', 'unique_keys',
                  'foreign_keys', 'referencing_keys'] as $key) {
            $calls[] = [$key, ['relation' => $t]];
        }
    }
    foreach (['I952C_V', 'I952C_vMixed'] as $v) {
        $calls[] = ['columns', ['relation' => $v]];
        $calls[] = ['view', ['view' => $v]];
    }
    $calls[] = ['synonym', ['synonym' => 'I952C_S']];
    $calls[] = ['procedure_definition', ['procedure' => 'I952C_P', 'arguments' => ARGS]];
    $calls[] = ['sequence_attributes', ['sequence' => 'I952C_SEQ']];
    $out = [];
    foreach ($calls as [$key, $p]) {
        $rows = $nz->catalogQuery($key, ['database' => $db, 'schema' => $schema] + $p);
        $out[$key . ' ' . end($p)] = array_map(fn($r) => array_diff_key($r, VOLATILE), $rows);
    }
    return $out;
}

/** The DDL of the plan from the reference reader, or null when python3 is not there. */
function reference_ddl(string $host, string $db, string $schema): ?array
{
    $py = trim((string) @shell_exec('command -v python3 2>/dev/null'));
    $root = __DIR__ . '/../../..';
    if ($py === '' || !is_file("$root/packaging/catalog_queries.py")) {
        return null;
    }
    $prog = <<<'PY'
import json, os, sys
root = sys.argv[1]
sys.path.insert(0, os.path.join(root, "packaging"))
sys.path.insert(0, os.path.join(root, "smartwire-drivers", "smartwire-python", "driver-src"))
import catalog_queries as cq
import smartwire
inp = json.load(sys.stdin)
conn = smartwire.connect(host=inp["host"], port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")), database=inp["db"],
                         user=os.environ["SMARTWIRE_TEST_USER"], password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40)
conn.autocommit = True
cur = conn.cursor()
doc = cq.load()
cur.execute("SELECT version()")
version = cq.parse_version(cur.fetchall()[0][0])
def fetch(key, params):
    sql, values = cq.build(cq.query(doc, key, version), params)
    cur.execute(sql, tuple(values)) if values else cur.execute(sql)
    names = [d[0].lower() for d in cur.description]
    return [dict(zip(names, r)) for r in cur.fetchall()]
out = [cq.render_ddl(doc, kind, version, params, fetch) for kind, params in inp["plan"]]
conn.close()
json.dump(out, sys.stdout)
PY;
    $proc = proc_open([$py, '-c', $prog, $root], [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $pipes);
    fwrite($pipes[0], json_encode(['host' => $host, 'db' => $db, 'plan' => plan($db, $schema)]));
    fclose($pipes[0]);
    $out = json_decode(stream_get_contents($pipes[1]), true);
    $err = trim(stream_get_contents($pipes[2]));
    $rc = proc_close($proc);
    check($rc === 0 && is_array($out), 'the reference reader rendered the DDL', substr($err, -300));
    return is_array($out) ? $out : [];
}

function run(string $host, string $db): void
{
    global $label;
    $nz = SmartWire::connect($host, $db, getenv('SMARTWIRE_TEST_USER'), getenv('SMARTWIRE_TEST_PASSWORD'),
                             (int) (getenv('SMARTWIRE_TEST_PORT') ?: 5480), 0, getenv('SMARTWIRE_LIB') ?: null);
    $label .= ' ' . implode('.', array_slice($nz->npsVersion(), 0, 2));
    try {
        drop_all($nz);
        foreach (SETUP as $q) $nz->execute($q);
        $schema = $nz->queryResult('SELECT current_schema')->getValues()[0][0];
        $dbName = $nz->queryResult('SELECT current_catalog')->getValues()[0][0];

        // ---- the catalog methods
        check(in_array($dbName, array_column($nz->databases(), 'database'), true), 'databases() lists the test database');
        check(array_column($nz->databases($dbName), 'database') === [$dbName], 'databases(pattern) gives the one database');
        check(in_array($schema, array_column($nz->schemas(), 'schema'), true), 'schemas() lists the current schema');
        $t = $nz->tables($schema, 'I952C%');
        $names = array_column($t, 'tablename'); sort($names);
        $want = TABLES; sort($want);
        check($names === $want && is_int($t[0]['objid']) && $t[0]['objtype'] === 'TABLE', 'tables() lists the 5 test tables', json_encode($names));
        check(array_column($nz->tables($schema, 'I952C\_T'), 'tablename') === ['I952C_T'], 'a backslash makes _ a plain character in a pattern');
        check($nz->tables($schema, 'I952C_NO_SUCH%') === [], 'tables() with no match is an empty list');
        check($nz->tables($schema, 'I952C%', $dbName) == $t, 'tables() with the database name gives the same rows');
        check(array_column($nz->views($schema, 'I952C%'), 'viewname') === ['I952C_V', 'I952C_vMixed'], 'views() lists the 2 test views');
        $c = $nz->columns($schema, 'I952C_T');
        check(array_column($c, 'attname') === ['ID', 'CUST', 'AMT', 'CREATED', 'PID', 'NOTE']
              && $c[1]['format_type'] === 'CHARACTER VARYING(20)' && $c[1]['attnotnull'] === true && $c[2]['attnotnull'] === false
              && $c[2]['format_type'] === 'NUMERIC(12,3)' && $c[1]['description'] === "customer's name",
              'columns() gives names, types, NOT NULL and the comment', json_encode($c[1]));
        check(array_column($nz->columns($schema, 'I952C_Mixed'), 'attname') === ['select', 'Col Q-x', 'lower_c'], 'columns() of a quoted mixed-case table');
        $st = null;
        try { $nz->columns($schema, 'I952C_NO_SUCH'); } catch (SmartWireException $e) { $st = $e->getSqlState(); }
        check($st === '42704', 'columns() of a missing table throws 42704');
        $p = $nz->procedures($schema, 'I952C%');
        check(count($p) === 1 && $p[0]['procedure'] === 'I952C_P' && $p[0]['arguments'] === ARGS && $p[0]['executedasowner'] === false,
              'procedures() gives the procedure and its arguments', json_encode($p));
        $s = $nz->synonyms($schema, 'I952C%');
        check(count($s) === 1 && $s[0]['synonym_name'] === 'I952C_S' && $s[0]['refobjname'] === 'I952C_T', 'synonyms() gives the synonym and its target');
        check(array_column($nz->sequences($schema, 'I952C%'), 'seqname') === ['I952C_SEQ'], 'sequences() lists the sequence');
        $k = $nz->keys($schema, 'I952C_T');
        check(array_column($k['primary_key'], 'attname') === ['ID', 'CUST'] && array_column($k['unique_keys'], 'attname') === ['AMT', 'CREATED']
              && array_column($k['foreign_keys'], 'pkrelation') === ['I952C_PARENT'] && $k['foreign_keys'][0]['del_type'] === 'CASCADE'
              && array_column($k['referencing_keys'], 'relation') === ['I952C_Mixed', 'I952C_Mixed'],
              'keys() gives the primary, unique, foreign and referencing keys', json_encode($k));
        $kr = $nz->keys($schema, 'I952C_R');
        check($kr === ['primary_key' => [], 'unique_keys' => [], 'foreign_keys' => [], 'referencing_keys' => []], 'keys() of a table with no key: four empty lists');
        $e1 = null;
        try { $nz->tables(null, null, 'I952C_NO_SUCH_DB'); } catch (SmartWireException $e) { $e1 = $e->getMessage(); }
        check($e1 !== null, 'tables() of a database that does not exist throws', '');
        check($nz->query('SELECT 1 AS X')[0]['X'] === '1', 'the connection works after the refused read');

        // ---- the DDL
        $scripts = [];
        foreach (plan($dbName, $schema) as [$kind, $params]) {
            $scripts[] = $nz->ddlStatements($kind, $params);
        }
        echo "---- [$label] rendered DDL\n", implode("\n", array_merge(...$scripts)), "\n----\n";
        check($nz->ddl('table', $schema, 'I952C_R') === implode("\n", $scripts[1]), 'ddl() gives the statements of ddlStatements() as one text');
        check($nz->ddl('procedure', $schema, 'I952C_P', null, ARGS) === implode("\n", $scripts[7]), 'ddl() of a procedure, with no database');
        check(str_contains($scripts[2][0], 'DISTRIBUTE ON ("CUST", "ID")') && str_contains($scripts[2][0], 'ORGANIZE ON ("CREATED", "AMT")')
              && str_contains($scripts[2][0], '"AMT" NUMERIC(12,3) DEFAULT 0,') && str_contains($scripts[2][0], 'ON DELETE CASCADE')
              && count($scripts[2]) === 3, 'the table DDL has DISTRIBUTE ON, ORGANIZE ON, DEFAULT 0, the foreign key and 2 comments');
        $st = null;
        try { $nz->ddl('table', $schema, 'I952C_NO_SUCH'); } catch (SmartWireException $e) { $st = $e->getSqlState(); }
        check($st === '42704', 'ddl() of a missing table throws 42704');
        $ref = reference_ddl($host, $dbName, $schema);
        if ($ref === null) {
            echo "[$label] note: python3 is not here; no comparison with the reference reader\n";
        } else {
            check($ref === $scripts, 'the DDL of all 10 objects equals the DDL of the Python reference reader');
        }
        $before = snapshot($nz, $dbName, $schema);
        foreach (DROPS as $q) $nz->execute($q);
        foreach ($scripts as $i => $stmts) {
            try {
                foreach ($stmts as $s) $nz->execute($s);
            } catch (SmartWireException $e) {
                check(false, "the rendered DDL $i runs", substr($e->getMessage(), 0, 200));
            }
        }
        $after = snapshot($nz, $dbName, $schema);
        $diff = array_keys(array_filter($before, fn($rows, $k) => $rows != ($after[$k] ?? null), ARRAY_FILTER_USE_BOTH));
        check($diff === [] && count($before) === 47, 'round trip: the catalog rows of all objects are the same after drop and re-create (' . count($before) . ' reads)',
              json_encode($diff));
    } finally {
        drop_all($nz);
        $left = count($nz->tables(null, 'I952C%')) + count($nz->views(null, 'I952C%')) + count($nz->synonyms(null, 'I952C%'))
              + count($nz->sequences(null, 'I952C%')) + count($nz->procedures(null, 'I952C%'));
        check($left === 0, 'every test object is dropped', "$left left");
        $nz->close();
    }
}

foreach (array_filter(array_map('trim', explode(',', getenv('SMARTWIRE_TEST_HOSTS')))) as $i => $host) {
    $label = 'host' . ($i + 1);
    try {
        run($host, getenv('SMARTWIRE_TEST_DB'));
    } catch (Throwable $e) {
        check(false, 'run', get_class($e) . ': ' . substr($e->getMessage(), 0, 300));
    }
}
if ($failed) {
    fwrite(STDERR, "$failed checks FAILED\n");
    exit(1);
}
echo "ALL OK\n";
