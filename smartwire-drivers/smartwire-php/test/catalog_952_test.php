<?php
/*
 * (#952 part 4) Offline test of the catalog API and the DDL reconstruction.
 *
 * Part A needs no library: the shipped copy of catalog-queries.json, the
 * choice of a row by version, the SQL builder and the DDL renderer, each
 * compared with fixed texts and, when python3 is there, with the reference
 * reader packaging/catalog_queries.py.
 * Part B runs the connection methods against the fake appliance through
 * the real libsmartwire and checks the SQL text that the server received.
 *
 *     php -d ffi.enable=1 test/catalog_952_test.php
 *     php test/catalog_952_test.php --update     copy the master file into SmartWire.php
 */
require_once __DIR__ . '/fake_nps_985.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireCatalog;
use SmartAssociates\SmartWire\SmartWireException;

const MASTER = __DIR__ . '/../../catalog-queries.json';
const SOURCE = __DIR__ . '/../src/SmartWire.php';
const V72 = [7, 2, 1, 11];
const V112 = [11, 2, 1, 10];

if (in_array('--update', $argv, true)) {
    $src = file_get_contents(SOURCE);
    $new = preg_replace_callback(
        "/(<<<'SMARTWIRE_CATALOG_JSON'\n).*?(\nSMARTWIRE_CATALOG_JSON;)/s",
        fn($m) => $m[1] . rtrim(file_get_contents(MASTER), "\n") . $m[2], $src, 1, $n);
    if ($n !== 1) { fwrite(STDERR, "FAIL: the SHIPPED_JSON block was not found\n"); exit(1); }
    file_put_contents(SOURCE, $new);
    echo "SmartWire.php now holds the master catalog-queries.json\n";
    exit(0);
}

/** The exception text of $f, or null when it did not throw. */
function thrown(callable $f): ?string
{
    try { $f(); } catch (SmartWireException $e) { return $e->getMessage(); }
    return null;
}
function state(callable $f): ?string
{
    try { $f(); } catch (SmartWireException $e) { return $e->getSqlState() ?? '(none)'; }
    return null;
}

/* ================= Part A: the reader, with no library ================= */

// The shipped copy must be the master file, byte for byte.
$master = file_get_contents(MASTER);
check(SmartWireCatalog::SHIPPED_JSON . "\n" === $master,
      'the copy in SmartWire.php equals smartwire-drivers/catalog-queries.json (else run this test with --update)');
$doc = json_decode($master, true);
$cat = new SmartWireCatalog();

check(SmartWireCatalog::parseVersion('Release 7.2.1.11-P2 [Build 7]') === [7, 2, 1, 11], 'parseVersion reads NPS 7.2');
check(SmartWireCatalog::parseVersion('Release 11.2.1.10 [Build 300]') === [11, 2, 1, 10], 'parseVersion reads NPS 11.2');
check(thrown(fn() => SmartWireCatalog::parseVersion('no numbers')) !== null, 'parseVersion refuses a text with no version');
check(thrown(fn() => new SmartWireCatalog('{"queries": []}')) !== null, 'a document with no DDL part is refused');
check(thrown(fn() => new SmartWireCatalog('{"ddl": {"objects": [], "statement_terminator": ";"}}')) !== null, 'a document with no queries is refused');
check(thrown(fn() => new SmartWireCatalog('not json')) !== null, 'a text that is not JSON is refused');

// Rows are data: an inserted row wins with no code change.
$d2 = $doc;
$row = null;
foreach ($d2['queries'] as $q) { if ($q['key'] === 'tables') $row = $q; }
$row['rule_order'] = 5; $row['min_nps'] = '11'; $row['sql'] = 'SELECT 1 AS only112 FROM {FROM}';
$row['params'] = [['name' => 'database', 'kind' => 'identifier', 'required' => false, 'default' => null]];
$d2['queries'][] = $row;
$new = ['key' => 'site_key', 'rule_order' => 10, 'is_active' => true, 'min_nps' => null, 'max_nps' => '7.2',
        'view' => null, 'xdb_view' => null, 'empty_means' => 'empty', 'sql' => 'SELECT :a AS a, :n AS n',
        'params' => [['name' => 'a', 'kind' => 'value', 'required' => true, 'default' => null],
                     ['name' => 'n', 'kind' => 'int', 'required' => false, 'default' => 7]],
        'columns' => ['a', 'n']];
$d2['queries'][] = $new;
$off = $new; $off['rule_order'] = 1; $off['is_active'] = false; $off['sql'] = 'SELECT inactive';
$d2['queries'][] = $off;
$cat2 = new SmartWireCatalog(json_encode($d2));
check($cat2->query('tables', V112)['sql'] === 'SELECT 1 AS only112 FROM {FROM}', 'an inserted row with a lower rule_order wins on its version');
check($cat2->query('tables', V72)['rule_order'] === 10, 'the inserted row with min_nps 11 does not apply to 7.2');
check($cat->query('tables', V112)['rule_order'] === 10, 'the shipped document is not changed by another document');
check($cat2->query('site_key', V72)['sql'] === 'SELECT :a AS a, :n AS n', 'a new key is usable, and an inactive row is skipped');
check(thrown(fn() => $cat2->query('site_key', V112)) !== null, 'max_nps 7.2 holds 7.2.1.11 and not 11.2: no row is an error');
check(thrown(fn() => $cat->query('no_such_key', V72)) !== null, 'an unknown key is an error');
check($cat->versionQuery()['key'] === 'nps_version', 'versionQuery gives the nps_version row');

// The SQL builder.
$b = fn(string $key, array $p = [], bool $all = false) => SmartWireCatalog::build($cat->query($key, V112), $p, $all);
[$sql, $vals] = $b('tables');
check($sql === "SELECT database, schema, tablename, objtype, owner, description, objid FROM _v_table WHERE schema LIKE ? AND tablename LIKE ? AND objtype LIKE ? AND objid > 200000 ORDER BY database, schema, tablename"
      && $vals === ['%', '%', '%'], 'tables: defaults, the values in order, the integer as digits');
[$sql, $vals] = $b('tables', ['database' => 'My"Db', 'schema_pattern' => "A'%", 'table_pattern' => null, 'min_objid' => '0']);
check(str_contains($sql, 'FROM "My""Db".._v_table WHERE') && $vals === ["A'%", '%', '%'] && str_contains($sql, 'objid > 0 '),
      'a database is a quoted identifier, a null takes the default, a value is bound and not put into the text');
[$sql] = $b('organize_columns', ['database' => 'D', 'schema' => 'S', 'relation' => 'T']);
check(str_contains($sql, 'FROM "D".._v_table_organize_column o JOIN "D".._v_table t ON'), 'a second view takes the database too');
[$sql, $vals] = $b('primary_key', ['schema' => 'S', 'relation' => 'T']);
check(str_contains($sql, "contype = 'p' AND schema = ? AND relation = ?") && $vals === ['S', 'T'], 'a literal of the file is kept');
[$sql, $vals] = $b('sequence_attributes', ['database' => '{IDENT:schema}', 'schema' => 'a:b ?', 'sequence' => 'S"Q']);
check(str_ends_with($sql, 'FROM "{IDENT:schema}"."a:b ?"."S""Q"') && $vals === [],
      'identifiers are quoted in one pass: a name that looks like a placeholder or a parameter stays a name');
[$sql, $vals] = SmartWireCatalog::build(['key' => 'k', 'sql' => "SELECT '0'::NUMERIC, ':x', \":y\", a::int, :z", 'view' => null,
    'params' => [['name' => 'z', 'kind' => 'value', 'required' => true, 'default' => null]]], ['z' => 'v']);
check($sql === "SELECT '0'::NUMERIC, ':x', \":y\", a::int, ?" && $vals === ['v'], 'casts, literals and quoted names are not parameters');
check(thrown(fn() => $b('columns', ['schema' => 'S'])) !== null, 'a missing required value is an error, never a NULL bind');
check(thrown(fn() => $b('tables', ['database' => ''])) !== null, 'an empty database name is an error');
check(thrown(fn() => $b('tables', ['database' => "a\0b"])) !== null, 'a NUL byte in an identifier is refused');
check(thrown(fn() => $b('tables', ['schema_pattern' => "a\0b"])) !== null, 'a NUL byte in a value is refused');
check(thrown(fn() => $b('tables', ['nope' => 'x'])) !== null, 'an unknown parameter is an error');
check(thrown(fn() => $b('tables', ['min_objid' => '1 OR 1=1'])) !== null, 'an integer parameter takes only an integer');
check(thrown(fn() => $b('tables', ['min_objid' => 1.5])) !== null, 'an integer parameter refuses a float');
check(thrown(fn() => $b('tables', ['schema_pattern' => ['x']])) !== null, 'a value parameter refuses an array');
$custom = ['key' => 'k', 'view' => '_v_a', 'xdb_view' => '_v_a_xdb', 'sql' => 'SELECT 1 FROM {FROM} a JOIN {FROM:_v_b} b ON a.x = :zz',
           'params' => [['name' => 'database', 'kind' => 'identifier', 'required' => false, 'default' => null]]];
check(str_contains((string) thrown(fn() => SmartWireCatalog::build($custom)), ':zz'), 'a :name that is not in the params of the row is an error');
check(str_contains((string) thrown(fn() => SmartWireCatalog::build($custom, [], true)), 'second view'), 'allDatabases refuses a row that joins a second view');
$custom['sql'] = 'SELECT 1 FROM {IDENT:database}.t';
check(str_contains((string) thrown(fn() => SmartWireCatalog::build($custom)), "identifier 'database'"), 'an identifier placeholder with no value is an error');
[$sql] = $b('tables', [], true);
check(str_contains($sql, ' FROM _v_table_xdb WHERE '), 'allDatabases reads the _xdb view');
check(thrown(fn() => $b('tables', ['database' => 'D'], true)) !== null, 'allDatabases with a database is refused');
check(thrown(fn() => $b('columns', ['schema' => 'S', 'relation' => 'T'], true)) !== null, 'allDatabases on a query with no _xdb view is refused');

// The DDL renderer, with recorded catalog rows.
$FIX = [
    'table' => [['database' => 'DB', 'schema' => 'ADMIN', 'tablename' => 'I952_T', 'objtype' => 'TABLE', 'owner' => 'ADAM',
                 'description' => "issue 952 'table'", 'objid' => 300001]],
    'columns' => [
        ['database' => 'DB', 'schema' => 'ADMIN', 'relation' => 'I952_T', 'relation_type' => 'TABLE', 'attnum' => 1, 'attname' => 'ID',
         'format_type' => 'INTEGER', 'attnotnull' => true, 'coldefault' => null, 'description' => null, 'atttypid' => 23, 'attcolleng' => 4],
        ['database' => 'DB', 'schema' => 'ADMIN', 'relation' => 'I952_T', 'relation_type' => 'TABLE', 'attnum' => 2, 'attname' => 'Cust "x"',
         'format_type' => 'CHARACTER VARYING(20)', 'attnotnull' => 't', 'coldefault' => "'x'::\"NVARCHAR\"", 'description' => "customer's name",
         'atttypid' => 1043, 'attcolleng' => 20],
        ['database' => 'DB', 'schema' => 'ADMIN', 'relation' => 'I952_T', 'relation_type' => 'TABLE', 'attnum' => 3, 'attname' => 'AMT',
         'format_type' => 'NUMERIC(12,3)', 'attnotnull' => false, 'coldefault' => '0', 'description' => '', 'atttypid' => 1700, 'attcolleng' => 8],
        ['database' => 'DB', 'schema' => 'ADMIN', 'relation' => 'I952_T', 'relation_type' => 'TABLE', 'attnum' => 4, 'attname' => 'N',
         'format_type' => 'INTEGER', 'attnotnull' => 'f', 'coldefault' => 0, 'description' => null, 'atttypid' => 23, 'attcolleng' => 4],
    ],
    'primary_key' => [
        ['constraintname' => 'I952_T_PK', 'conseq' => 1, 'attname' => 'ID'],
        ['constraintname' => 'I952_T_PK', 'conseq' => 2, 'attname' => 'Cust "x"'],
    ],
    'unique_keys' => [
        ['constraintname' => 'UQ_A', 'conseq' => 1, 'attname' => 'AMT'],
        ['constraintname' => 'UQ_B', 'conseq' => 1, 'attname' => 'N'],
        ['constraintname' => 'UQ_B', 'conseq' => 2, 'attname' => 'ID'],
    ],
    'foreign_keys' => [
        ['constraintname' => 'FK1', 'conseq' => 1, 'attname' => 'N', 'pkschema' => 'ADMIN', 'pkrelation' => 'I952_P', 'pkattname' => 'ID',
         'updt_type' => 'NO ACTION', 'del_type' => 'CASCADE'],
    ],
    'distribution_columns' => [['distseqno' => 1, 'attname' => 'Cust "x"'], ['distseqno' => 2, 'attname' => 'ID']],
    'organize_columns' => [['orgseqno' => 1, 'attname' => 'AMT']],
    'view' => [['database' => 'DB', 'schema' => 'ADMIN', 'viewname' => 'I952_V', 'owner' => 'ADAM', 'description' => 'a view',
                'definition' => "SELECT T.ID FROM ADMIN.I952_T T WHERE (T.AMT > '0'::NUMERIC);", 'objtype' => 'VIEW']],
    'procedure_definition' => [['database' => 'DB', 'schema' => 'ADMIN', 'procedure' => 'I952_P', 'proceduresignature' => 'I952_P(INTEGER)',
        'arguments' => '(INTEGER)', 'returns' => 'INTEGER', 'varargs' => false, 'executedasowner' => false, 'owner' => 'ADAM',
        'description' => null, 'proceduresource' => "\nBEGIN\n  RETURN \$1 + 1;\nEND;\n"]],
    'synonym' => [['database' => 'DB', 'schema' => 'ADMIN', 'synonym_name' => 'I952_S', 'refdatabase' => 'DB', 'refschema' => 'ADMIN',
                   'refobjname' => 'I952_T', 'owner' => 'ADAM', 'description' => null]],
    'sequence_attributes' => [['sequence_name' => 'I952_SEQ', 'data_type' => 'BIGINT', 'datatype' => 20, 'last_value' => 5, 'increment_by' => 3,
        'min_value' => 1, 'max_value' => 1000, 'is_cycled' => true, 'is_called' => false, 'cache_value' => 100000, 'start_with' => 5]],
];
$fetch = fn(array $fix) => fn(string $key, array $p) => $fix[$key] ?? [];
$P = ['table' => ['schema' => 'ADMIN', 'relation' => 'I952_T'], 'view' => ['schema' => 'ADMIN', 'view' => 'I952_V'],
      'procedure' => ['schema' => 'ADMIN', 'procedure' => 'I952_P', 'arguments' => '(INTEGER)'],
      'synonym' => ['schema' => 'ADMIN', 'synonym' => 'I952_S'],
      'sequence' => ['database' => 'DB', 'schema' => 'ADMIN', 'sequence' => 'I952_SEQ']];

$table = $cat->renderDdl('table', V112, $P['table'], $fetch($FIX));
$wantTable = [
    "CREATE TABLE \"ADMIN\".\"I952_T\"\n(\n"
    . "    \"ID\" INTEGER NOT NULL,\n"
    . "    \"Cust \"\"x\"\"\" CHARACTER VARYING(20) DEFAULT 'x'::\"NVARCHAR\" NOT NULL,\n"
    . "    \"AMT\" NUMERIC(12,3) DEFAULT 0,\n"
    . "    \"N\" INTEGER DEFAULT 0,\n"
    . "    CONSTRAINT \"I952_T_PK\" PRIMARY KEY (\"ID\", \"Cust \"\"x\"\"\"),\n"
    . "    CONSTRAINT \"UQ_A\" UNIQUE (\"AMT\"),\n"
    . "    CONSTRAINT \"UQ_B\" UNIQUE (\"N\", \"ID\"),\n"
    . "    CONSTRAINT \"FK1\" FOREIGN KEY (\"N\") REFERENCES \"ADMIN\".\"I952_P\" (\"ID\") ON UPDATE NO ACTION ON DELETE CASCADE\n"
    . ")\nDISTRIBUTE ON (\"Cust \"\"x\"\"\", \"ID\")\nORGANIZE ON (\"AMT\");",
    "COMMENT ON TABLE \"ADMIN\".\"I952_T\" IS 'issue 952 ''table''';",
    "COMMENT ON COLUMN \"ADMIN\".\"I952_T\".\"Cust \"\"x\"\"\" IS 'customer''s name';",
];
check($table === $wantTable, 'table DDL: columns, DEFAULT (also 0), NOT NULL, keys, DISTRIBUTE ON, ORGANIZE ON, comments');
if ($table !== $wantTable) { fwrite(STDERR, implode("\n--\n", $table) . "\n"); }

$fixR = $FIX; $fixR['distribution_columns'] = []; $fixR['organize_columns'] = []; $fixR['primary_key'] = [];
$fixR['unique_keys'] = []; $fixR['foreign_keys'] = []; $fixR['table'][0]['description'] = null;
$r = $cat->renderDdl('table', V72, $P['table'], $fetch($fixR));
check(str_ends_with($r[0], "\n)\nDISTRIBUTE ON RANDOM;") && !str_contains($r[0], 'CONSTRAINT') && !str_contains($r[0], 'ORGANIZE')
      && count($r) === 2, 'a table with no key and no distribution: DISTRIBUTE ON RANDOM, no empty clause');

check($cat->renderDdl('view', V112, $P['view'], $fetch($FIX)) === [
    "CREATE OR REPLACE VIEW \"ADMIN\".\"I952_V\" AS\nSELECT T.ID FROM ADMIN.I952_T T WHERE (T.AMT > '0'::NUMERIC);",
    "COMMENT ON VIEW \"ADMIN\".\"I952_V\" IS 'a view';"], 'view DDL: the definition keeps its one terminator');
// _v_view also lists a materialized, system and management view for an ADMIN user: no CREATE VIEW for them.
foreach (['MATERIALIZED VIEW', 'SYSTEM VIEW', 'MANAGEMENT VIEW'] as $objtype) {
    $mat = $FIX;
    $mat['view'][0]['objtype'] = $objtype;
    $e = thrown(fn() => $cat->renderDdl('view', V112, $P['view'], $fetch($mat)));
    check($e !== null && str_contains($e, 'not rendered as CREATE VIEW'), "view DDL: a $objtype is refused");
}
check($cat->renderDdl('procedure', V112, $P['procedure'], $fetch($FIX)) === [
    "CREATE OR REPLACE PROCEDURE \"ADMIN\".\"I952_P\"(INTEGER)\nRETURNS INTEGER\nEXECUTE AS CALLER\nLANGUAGE NZPLSQL AS\n"
    . "BEGIN_PROC\nBEGIN\n  RETURN \$1 + 1;\nEND;\nEND_PROC;"], 'procedure DDL: a $1 in the source stays as it is');
$fixV = $FIX; $fixV['procedure_definition'][0]['varargs'] = true; $fixV['procedure_definition'][0]['executedasowner'] = 't';
$fixV['procedure_definition'][0]['arguments'] = '()';
$r = $cat->renderDdl('procedure', V112, ['schema' => 'ADMIN', 'procedure' => 'I952_P', 'arguments' => '()'], $fetch($fixV));
check(str_starts_with($r[0], "CREATE OR REPLACE PROCEDURE \"ADMIN\".\"I952_P\"(VARARGS)\nRETURNS INTEGER\nEXECUTE AS OWNER\n"),
      'procedure DDL: VARARGS and EXECUTE AS OWNER');
check($cat->renderDdl('synonym', V112, $P['synonym'], $fetch($FIX)) === [
    'CREATE SYNONYM "ADMIN"."I952_S" FOR "DB"."ADMIN"."I952_T";'], 'synonym DDL');
check($cat->renderDdl('sequence', V112, $P['sequence'], $fetch($FIX)) === [
    'CREATE SEQUENCE "ADMIN"."I952_SEQ" AS BIGINT START WITH 5 INCREMENT BY 3 MINVALUE 1 MAXVALUE 1000 CYCLE;'], 'sequence DDL');

// Guards of the renderer: each must refuse, and never give DDL.
$fixN = $FIX; $fixN['table'] = [];
check(state(fn() => $cat->renderDdl('table', V112, $P['table'], $fetch($fixN))) === '42704', 'a table that does not exist is an error (42704), not empty DDL');
$fixN = $FIX; $fixN['columns'] = [];
check(thrown(fn() => $cat->renderDdl('table', V112, $P['table'], $fetch($fixN))) !== null, 'a table with no column rows is an error');
$fixN = $FIX; $fixN['table'][0]['objtype'] = 'EXTERNAL TABLE';
check(state(fn() => $cat->renderDdl('table', V112, $P['table'], $fetch($fixN))) === '0A000', 'an EXTERNAL TABLE is refused by the guard of the file');
$fixN = $FIX; $fixN['table'][] = $fixN['table'][0];
check(thrown(fn() => $cat->renderDdl('table', V112, $P['table'], $fetch($fixN))) !== null, 'two object rows are an error');
$fixN = $FIX; $fixN['sequence_attributes'][0]['data_type'] = null;
check(state(fn() => $cat->renderDdl('sequence', V112, $P['sequence'], $fetch($fixN))) === '0A000', 'a sequence with an unknown type is refused');
$fixN = $FIX; $fixN['synonym'][0]['refobjname'] = null;
check(thrown(fn() => $cat->renderDdl('synonym', V112, $P['synonym'], $fetch($fixN))) !== null, 'a NULL name is an error, never the identifier ""');
$fixN = $FIX; $fixN['primary_key'][1]['attname'] = null;
check(thrown(fn() => $cat->renderDdl('table', V112, $P['table'], $fetch($fixN))) !== null, 'a NULL column name in a key list is an error');
$fixN = $FIX; $fixN['view'][0]['description'] = "a\0b";
check(thrown(fn() => $cat->renderDdl('view', V112, $P['view'], $fetch($fixN))) !== null, 'a NUL byte in a comment text is refused');
$fixN = $FIX; unset($fixN['view'][0]['definition']);
check(thrown(fn() => $cat->renderDdl('view', V112, $P['view'], $fetch($fixN))) !== null, 'a field that the row lacks is an error');
check(thrown(fn() => $cat->renderDdl('table', V112, $P['table'] + ['arguments' => 'x'], $fetch($FIX))) !== null, 'an unknown DDL parameter is an error');
check(thrown(fn() => $cat->renderDdl('index', V112, [], $fetch($FIX))) !== null, 'an unknown object kind is an error');
$d4 = $doc;
foreach ($d4['ddl']['objects'] as &$o) { if ($o['object'] === 'synonym') $o['clauses']['create']['if_set'] = 'description'; }
unset($o);
check(str_contains((string) thrown(fn() => (new SmartWireCatalog(json_encode($d4)))->renderDdl('synonym', V112, $P['synonym'], $fetch($FIX))), 'no statement'),
      'a rule that renders no statement is an error, never empty DDL');
check($cat->ddlNameParam('procedure', V112) === 'procedure' && $cat->ddlNameParam('table', V72) === 'relation', 'the name parameter comes from the rule');

// ---- External table DDL (CATALOG-AND-LOAD.md section 4).
$EXTROW = array_fill_keys($doc['queries'][array_search('external_table', array_column($doc['queries'], 'key'))]['columns'], null);
$EXTROW = array_merge($EXTROW, ['database' => 'DB', 'schema' => 'ADMIN', 'tablename' => 'E1', 'description' => 'ext',
    'dataobject' => '/tmp/e1.dat', 'delim' => "\t", 'escape' => '\\', 'nullvalue' => '', 'nullvalue_given' => true,
    'quotedvalue' => 'NO', 'maxerrors' => 0, 'datestyle' => 'YMD', 'datedelim' => '', 'timestyle' => '24HOUR', 'timedelim' => ':',
    'datetimedelim' => ' ', 'meridiandelim' => ' ', 'boolstyle' => '1_0', 'encoding' => 'INTERNAL', 'logdir' => '/tmp',
    'socketbufsize' => 8388608, 'fillrecord' => true, 'recorddelim' => '\r\n', 'recorddelim_given' => true,
    'format' => 'TEXT', 'compress' => 'FALSE', 'other_options' => 'NONE', 'dataobject_quote' => 'NO']);
$FIX['external_table'] = [$EXTROW];
$P['external_table'] = ['schema' => 'ADMIN', 'relation' => 'E1'];
$ext = $cat->renderDdl('external_table', V112, $P['external_table'], $fetch($FIX));
check(count($ext) >= 2 && str_starts_with($ext[0], "CREATE EXTERNAL TABLE \"ADMIN\".\"E1\"")
      && str_contains($ext[0], "DATAOBJECT ('/tmp/e1.dat')") && str_contains($ext[0], "DELIMITER '\t'")
      && str_contains($ext[0], "NULLVALUE ''") && str_contains($ext[0], 'MAXERRORS 0') && str_contains($ext[0], "DATEDELIM ''")
      && str_contains($ext[0], 'FILLRECORD TRUE') && str_contains($ext[0], "RECORDDELIM '\\r\\n'")
      && !str_contains($ext[0], 'TRUNCSTRING') && !str_contains($ext[0], 'REMOTESOURCE')
      && $ext[1] === "COMMENT ON TABLE \"ADMIN\".\"E1\" IS 'ext';",
      "external_table DDL: '' and 0 render, a null option does not");
foreach ([['format', 'FIXED'], ['compress', 'TRUE'], ['other_options', 'SET'], ['dataobject_quote', 'YES']] as [$f, $v]) {
    $fx = $FIX; $fx['external_table'][0][$f] = $v;
    check(state(fn() => $cat->renderDdl('external_table', V112, $P['external_table'], $fetch($fx))) === '0A000'
          && str_contains((string) thrown(fn() => $cat->renderDdl('external_table', V112, $P['external_table'], $fetch($fx))), "$f is"),
          "external_table guard '$f' refuses, and no DDL comes back");
}
$fx = $FIX; $fx['external_table'] = [];
check(state(fn() => $cat->renderDdl('external_table', V112, $P['external_table'], $fetch($fx))) === '42704', 'a missing external table is an error (42704)');

// ---- DDL export (section 5), the algorithm on recorded rows.
$EXPFIX = $FIX;
$EXPFIX['schemas'] = [['database' => 'DB', 'schema' => 'MY_S']];
$EXPFIX['sequences'] = []; $EXPFIX['procedures'] = []; $EXPFIX['synonyms'] = [];
$EXPFIX['tables:TABLE'] = [['database' => 'DB', 'schema' => 'MY_S', 'tablename' => 'I952_T', 'objtype' => 'TABLE', 'objid' => 5]];
$EXPFIX['tables:EXTERNAL TABLE'] = [['database' => 'DB', 'schema' => 'MY_S', 'tablename' => 'E1', 'objtype' => 'EXTERNAL TABLE', 'objid' => 6]];
$EXPFIX['plain_views'] = [['database' => 'DB', 'schema' => 'MY_S', 'viewname' => 'VA', 'objtype' => 'VIEW', 'objid' => 9],
                          ['database' => 'DB', 'schema' => 'MY_S', 'viewname' => 'VB', 'objtype' => 'VIEW', 'objid' => 8]];
$expFetch = function (array $fix, array &$calls = null) {
    return function (string $key, array $p) use ($fix, &$calls): array {
        $calls[] = [$key, $p];
        if ($key === 'view') {
            $r = $fix['view'][0]; $r['viewname'] = $p['view']; $r['definition'] = 'SELECT 1 FROM ' . $p['view'] . ';';
            return [$r];
        }
        return $fix[$key . ':' . ($p['objtype_pattern'] ?? '')] ?? $fix[$key] ?? [];
    };
};
$calls = [];
$exp = $cat->exportDdl(V112, 'MY_S', null, null, $expFetch($EXPFIX, $calls));
$starts = array_values(array_filter($exp, fn($t) => str_starts_with($t, 'CREATE ')));
check(count($starts) === 4, 'export: one CREATE for each listed table, external table and view');
$pos = fn(string $needle) => array_keys(array_filter($exp, fn($t) => str_contains($t, $needle)))[0] ?? -1;
check($pos('CREATE TABLE') < $pos('CREATE EXTERNAL TABLE') && $pos('CREATE EXTERNAL TABLE') < $pos('"VB"') && $pos('"VB"') < $pos('"VA"'),
      'export: the order is the order of the file (table, external table, views by objid)');
check($calls[0] === ['schemas', ['min_schemaid' => 0, 'schema_pattern' => 'MY\\_S']],
      'export: the schema_check runs first, with the schema escaped for LIKE and the values of the file');
check(in_array(['plain_views', ['schema_pattern' => 'MY\\_S']], $calls, true),
      'export: a list query gets the escaped schema and no database when the database is null');
$c2 = []; $cat->exportDdl(V112, 'MY_S', 'D"B', ['view'], $expFetch($EXPFIX, $c2));
check($c2[0][1]['database'] === 'D"B' && count(array_filter($c2, fn($c) => $c[0] === 'tables')) === 0,
      'export: a database is passed to the list queries; the objects filter limits the kinds listed');
$e1 = $cat->exportDdl(V112, 'MY_S', null, ['VIEW'], $expFetch($EXPFIX));
check(count($e1) === 4 && str_contains($e1[0], 'VIEW'), 'export: a kind folds to lower case');
check($e1 === $cat->exportDdl(V112, 'MY_S', null, ['view'], $expFetch($EXPFIX)), 'export: VIEW and view give the same statements');
$fetchNone = fn(string $k, array $p) => [];
check(state(fn() => $cat->exportDdl(V112, 'MY_S', null, null, $fetchNone)) === '42704'
      && str_contains((string) thrown(fn() => $cat->exportDdl(V112, 'MY_S', null, null, $fetchNone)), 'no such schema'),
      'export: a schema that does not exist is an error (42704), never an empty list');
$fx = $EXPFIX; $fx['schemas'] = [['database' => 'DB', 'schema' => 'MY_S']];
check(state(fn() => $cat->exportDdl(V112, 'my_s', null, null, $expFetch($fx))) === '42704',
      'export: a name in the wrong case is not the schema, although LIKE found MY_S');
$ncalls = [];
$spy = function ($k, $p) use (&$ncalls) { $ncalls[] = $k; return []; };
thrown(fn() => $cat->exportDdl(V112, 'MY_S', null, null, $spy));
check($ncalls === ['schemas'], 'export: no object list is read when the schema is missing');
check(thrown(fn() => $cat->exportDdl(V112, '', null, null, $fetchNone)) !== null, 'export: an empty schema name is an error');
check(str_contains((string) thrown(fn() => $cat->exportDdl(V112, 'MY_S', null, [], $expFetch($EXPFIX))), 'objects is empty'),
      'export: an empty objects list is an error, not an empty export');
check(thrown(fn() => $cat->exportDdl(V112, 'MY_S', null, ['view', ['x']], $expFetch($EXPFIX))) !== null
      && thrown(fn() => $cat->exportDdl(V112, 'MY_S', null, ['a' => 'view'], $expFetch($EXPFIX))) !== null,
      'export: an objects value that is not a list of text is an error');
check(str_contains((string) thrown(fn() => $cat->exportDdl(V112, 'MY_S', null, ['view', 'index'], $expFetch($EXPFIX))), 'index'),
      'export: a kind with no row is an error that names it');
check(str_contains((string) thrown(fn() => $cat->exportDdl(V112, 'MY_S', null, ['function'], $expFetch($EXPFIX))), 'function'),
      'export: functions are not an export kind');
$fx = $EXPFIX; $fx['external_table'][0]['format'] = 'FIXED';
$msg = (string) thrown(fn() => $cat->exportDdl(V112, 'MY_S', null, ['external_table'], $expFetch($fx)));
check(str_contains($msg, 'DDL export of external_table') && str_contains($msg, 'E1') && str_contains($msg, 'format is'),
      'export: a guard stops the export and names the object');
check(state(fn() => $cat->exportDdl(V112, 'MY_S', null, ['external_table'], $expFetch($fx))) === '0A000', 'export: the guard keeps its SQLSTATE');
$fx = $EXPFIX; $fx['plain_views'] = [];
check($cat->exportDdl(V112, 'MY_S', null, ['view'], $expFetch($fx)) === [], 'export: an existing schema with no object of the kind gives an empty list');
$gone = function (string $k, array $p) use ($expFetch, $EXPFIX) { return $k === 'view' ? [] : $expFetch($EXPFIX)($k, $p); };
check(str_contains((string) thrown(fn() => $cat->exportDdl(V112, 'MY_S', null, ['view'], $gone)), "DDL export of view")
      && state(fn() => $cat->exportDdl(V112, 'MY_S', null, ['view'], $gone)) === '42704',
      'export: a listed view that is gone stops the export and names the view');
// The order is data: a row inserted into the file changes the export.
$d5 = $doc;
foreach ($d5['ddl']['export']['order'] as &$o) { if ($o['object'] === 'view') $o['rule_order'] = 5; }
unset($o);
$swapped = (new SmartWireCatalog(json_encode($d5)))->exportDdl(V112, 'MY_S', null, ['view', 'table'], $expFetch($EXPFIX));
check(strpos(implode("\n", $swapped), 'VIEW') < strpos(implode("\n", $swapped), 'CREATE TABLE'), 'export: the views now come before the table, from the data alone');
$d5 = $doc;
foreach ($d5['ddl']['export']['order'] as &$o) { if ($o['object'] === 'view') $o['is_active'] = false; }
unset($o);
check(str_contains((string) thrown(fn() => (new SmartWireCatalog(json_encode($d5)))->exportDdl(V112, 'MY_S', null, ['view'], $expFetch($EXPFIX))), 'no active row'),
      'export: a kind that the file switched off is an error');
check($cat->escapeLike('A_B%C\\D') === 'A\\_B\\%C\\\\D', 'escapeLike puts the escape character of the file before _, % and itself');

// The same cases through the reference reader, when python3 is there.
$py = trim((string) @shell_exec('command -v python3 2>/dev/null'));
$ref = __DIR__ . '/../../../packaging/catalog_queries.py';
if ($py !== '' && is_file($ref)) {
    $cases = [];
    foreach ($doc['queries'] as $q) {
        $p = [];
        foreach ($q['params'] as $d) {
            if ($d['kind'] === 'identifier') $p[$d['name']] = 'Db "q" ?';
            elseif ($d['kind'] === 'int') $p[$d['name']] = 42;
            else $p[$d['name']] = "it's :x ? \\_%";
        }
        $cases[] = [$q['key'], $p];
    }
    $prog = <<<'PY'
import json, sys
sys.path.insert(0, sys.argv[1])
import catalog_queries as cq
doc = cq.load(sys.argv[2])
inp = json.load(sys.stdin)
out = {"build": [], "ddl": {}}
for key, params in inp["cases"]:
    sql, vals = cq.build(cq.query(doc, key, "11.2.1.10"), params, placeholder="\x01")
    parts = sql.split("\x01")
    text = parts[0]
    for v, rest in zip(vals, parts[1:]):
        text += (str(v) if isinstance(v, int) else "\x02" + str(v) + "\x02") + rest
    out["build"].append(text)
for name, params in inp["ddl"].items():
    out["ddl"][name] = cq.render_ddl(doc, name, "11.2.1.10", params, lambda key, p: inp["fix"].get(key, []))
ef = inp["efix"]
def efetch(key, p):
    if key == "view":
        r = dict(ef["view"][0]); r["viewname"] = p["view"]; r["definition"] = "SELECT 1 FROM " + p["view"] + ";"
        return [r]
    return ef.get(key + ":" + p.get("objtype_pattern", ""), ef.get(key, []))
out["export"] = cq.export_ddl(doc, (11, 2, 1, 10), "MY_S", efetch)
json.dump(out, sys.stdout)
PY;
    $proc = proc_open([$py, '-c', $prog, dirname($ref), MASTER], [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $pipes);
    fwrite($pipes[0], json_encode(['cases' => $cases, 'ddl' => $P, 'fix' => $FIX, 'efix' => $EXPFIX]));
    fclose($pipes[0]);
    $got = json_decode(stream_get_contents($pipes[1]), true);
    $err = stream_get_contents($pipes[2]);
    $rc = proc_close($proc);
    check($rc === 0 && is_array($got), 'the reference reader ran' . ($rc ? ": $err" : ''));
    $same = is_array($got);
    foreach ($cases as $i => [$key, $p]) {
        [$sql, $vals] = SmartWireCatalog::build($cat->query($key, V112), $p);
        $parts = explode('?', str_replace(['Db "q" ?', 'Db ""q"" ?'], ['Db "q" @', 'Db ""q"" @'], $sql));
        $text = $parts[0];
        foreach ($vals as $j => $v) $text .= "\x02$v\x02" . $parts[$j + 1];
        $text = str_replace(['Db "q" @', 'Db ""q"" @'], ['Db "q" ?', 'Db ""q"" ?'], $text);
        if (($got['build'][$i] ?? null) !== $text) { $same = false; fwrite(STDERR, "differs for $key:\n  php $text\n  ref " . ($got['build'][$i] ?? '') . "\n"); }
    }
    check($same, 'build() gives the SQL and the values of the reference reader for every query of the file');
    check(($got['export'] ?? null) === $cat->exportDdl(V112, 'MY_S', null, null, $expFetch($EXPFIX)) && count($got['export'] ?? []) > 3,
          'exportDdl() equals the reference reader on the same rows');
    foreach ($P as $name => $p) {
        check(($got['ddl'][$name] ?? null) === $cat->renderDdl($name, V112, $p, $fetch($FIX)), "renderDdl('$name') equals the reference reader");
    }
} else {
    echo "note: python3 or packaging/catalog_queries.py is not here; the fixed texts above are the check\n";
}

/* ================= Part B: the connection methods, fake appliance ================= */
$lib = fake_lib();
$TCOLS = [['DATABASE', 1043], ['SCHEMA', 1043], ['TABLENAME', 1043], ['OBJTYPE', 1043], ['OWNER', 1043], ['DESCRIPTION', 1043], ['OBJID', 26]];
$answer = function (string $sql) use ($TCOLS) {
    if ($sql === 'SELECT version() AS version') return fr_select([['VERSION', 1043]], [['Release 11.2.1.10 [Build 300]']]);
    if ($sql === 'SELECT identifier_case') return fr_select([['IDENTIFIER_CASE', 1043]], [[$GLOBALS['idcase'] ?? 'UPPERCASE']]);
    // The new catalog views: the columns come from the row of the file whose select list the SQL has.
    foreach ($GLOBALS['doc']['queries'] as $q) {
        if (in_array($q['key'], ['table_sizes', 'sessions', 'running_queries', 'query_history', 'users', 'groups', 'group_members',
                                 'functions', 'aggregates', 'objects', 'plain_views', 'external_table'], true)
            && str_starts_with($sql, substr($q['sql'], 0, strpos($q['sql'], ' FROM ')) . ' FROM ')) {
            $cols = array_map(fn($n) => [strtoupper($n), 1043], $q['columns']);
            if (preg_match("/(?:'NONE%'|= 'NONE'$|LIKE 'NONE')/", $sql)) return fr_select($cols, []);
            return fr_select($cols, [array_map(fn($n) => 'v_' . $n, $q['columns'])]);
        }
    }
    if (str_contains($sql, 'tablename LIKE')) {
        if (str_contains($sql, "'BOOM%'")) return fr_err('Permission denied.');
        if (str_contains($sql, "'SHORT%'")) return fr_select([['DATABASE', 1043]], [['DB']]);
        if (str_contains($sql, "'NONE%'")) return fr_select($TCOLS, []);
        return fr_select($TCOLS, [['DB', 'ADMIN', 'I952_T', 'TABLE', 'ADAM', null, '300001']]);
    }
    if (str_contains($sql, '_v_table WHERE schema = ')) {
        return str_contains($sql, "'MISSING'") ? fr_select($TCOLS, [])
            : fr_select($TCOLS, [['DB', 'ADMIN', 'I952_T', 'TABLE', 'ADAM', 'c', '300001']]);
    }
    if (str_contains($sql, '_v_relation_column')) {
        $c = [['DATABASE', 1043], ['SCHEMA', 1043], ['RELATION', 1043], ['RELATION_TYPE', 1043], ['ATTNUM', 21], ['ATTNAME', 1043],
              ['FORMAT_TYPE', 1043], ['ATTNOTNULL', 16], ['COLDEFAULT', 1043], ['DESCRIPTION', 1043], ['ATTTYPID', 23], ['ATTCOLLENG', 23]];
        return str_contains($sql, "'MISSING'") ? fr_select($c, [])
            : fr_select($c, [['DB', 'ADMIN', 'I952_T', 'TABLE', '1', 'ID', 'INTEGER', 't', null, null, '23', '4'],
                             ['DB', 'ADMIN', 'I952_T', 'TABLE', '2', 'N', 'INTEGER', 'f', '0', null, '23', '4']]);
    }
    if (str_contains($sql, '_v_relation_keydata')) {
        $pk = [['DATABASE', 1043], ['SCHEMA', 1043], ['RELATION', 1043], ['CONSTRAINTNAME', 1043], ['CONSEQ', 21], ['ATTNAME', 1043],
               ['DEFERRABLE', 1043], ['DEFERRED', 1043]];
        if (str_contains($sql, "contype = 'p'")) return fr_select($pk, [['DB', 'ADMIN', 'I952_T', 'PK', '1', 'ID', 'NOT DEFERRABLE', 'INITIALLY IMMEDIATE']]);
        if (str_contains($sql, "contype = 'u'")) return fr_select($pk, []);
        $fk = array_merge(array_slice($pk, 0, 6), [['PKDATABASE', 1043], ['PKSCHEMA', 1043], ['PKRELATION', 1043], ['PKATTNAME', 1043],
            ['PKCONSEQ', 21], ['UPDT_TYPE', 1043], ['DEL_TYPE', 1043], ['MATCH_TYPE', 1043], ['DEFERRABLE', 1043], ['DEFERRED', 1043], ['REFCONSTRNAME', 1043]]);
        return fr_select($fk, []);
    }
    if (str_contains($sql, '_v_table_dist_map')) return fr_select([['DATABASE', 1043], ['SCHEMA', 1043], ['TABLENAME', 1043], ['DISTSEQNO', 21], ['ATTNAME', 1043]], []);
    if (str_contains($sql, '_v_table_organize_column')) return fr_select([['DATABASE', 1043], ['SCHEMA', 1043], ['TABLENAME', 1043], ['ORGSEQNO', 21], ['ATTNAME', 1043]], []);
    if (str_starts_with($sql, 'SELECT sequence_name')) return fr_err('relation does not exist');
    if (str_starts_with($sql, 'SELECT ')) return fr_select([['A', 1043], ['N', 23]], [['x', '7']]);
    return fr_z();
};
[$port, $pid, $log] = fake_start($answer);
$nz = SmartWire::connect('127.0.0.1', 'DB', 'u', 'p', $port, 1, $lib);

$rows = $nz->tables('ADMIN', 'I952%');
$sent = fake_sql($log);
check($sent === ['SELECT version() AS version', 'SELECT identifier_case',
    "SELECT database, schema, tablename, objtype, owner, description, objid FROM _v_table WHERE schema LIKE 'ADMIN' AND tablename LIKE 'I952%' AND objtype LIKE '%' AND objid > 200000 ORDER BY database, schema, tablename"],
    'tables() reads the version and the identifier_case, then sends the query of the file with the values as literals');
check($rows === [['database' => 'DB', 'schema' => 'ADMIN', 'tablename' => 'I952_T', 'objtype' => 'TABLE', 'owner' => 'ADAM',
                  'description' => null, 'objid' => 300001]], 'rows are keyed by the lower-case names of the file; an object id (OID) is an int, NULL is null');
check($nz->query('SELECT 1')[0]['N'] === '7', 'the catalog call does not change the value mode of the connection');

$nz->tables('"x\' OR \'1\'=\'1"', null, '"Db ""q"" ?"');     // quoted: the names keep their case
$sent = fake_sql($log);
check(str_contains(end($sent), "FROM \"Db \"\"q\"\" ?\".._v_table WHERE schema LIKE 'x'' OR ''1''=''1' AND tablename LIKE '%'"),
      'a quote in a value is doubled; a database name with a quote and a ? stays one quoted identifier');
check(count(array_filter($sent, fn($s) => $s === 'SELECT version() AS version')) === 1, 'the version is read once for each connection');

check($nz->tables(null, 'NONE%') === [], 'a list query with no row gives an empty list');
check(str_contains((string) thrown(fn() => $nz->tables(null, 'BOOM%')), 'Permission denied'), 'a failed catalog read throws; it is never an empty list');
check(str_contains((string) thrown(fn() => $nz->tables(null, 'SHORT%')), 'not (database, schema'), 'other columns than the file names are an error');
$n = count(fake_sql($log));
check(thrown(fn() => $nz->tables("a\0b")) !== null && count(fake_sql($log)) === $n, 'a NUL byte in a value is refused, and nothing is sent');

$cols = $nz->columns('ADMIN', 'I952_T');
check(count($cols) === 2 && $cols[0]['attnotnull'] === true && $cols[1]['attnotnull'] === false && $cols[1]['coldefault'] === '0'
      && $cols[0]['attnum'] === 1, 'columns(): BOOLEAN is a bool, the default text is kept');
check(state(fn() => $nz->columns('ADMIN', 'MISSING')) === '42704', 'columns() of a missing relation throws 42704, not an empty list');
$k = $nz->keys('ADMIN', 'I952_T');
check(array_keys($k) === ['primary_key', 'unique_keys', 'foreign_keys', 'referencing_keys'] && $k['primary_key'][0]['attname'] === 'ID'
      && $k['unique_keys'] === [] && $k['referencing_keys'] === [], 'keys() gives the four key lists');

$ddl = $nz->ddl('table', 'ADMIN', 'I952_T');
check($ddl === "CREATE TABLE \"ADMIN\".\"I952_T\"\n(\n    \"ID\" INTEGER NOT NULL,\n    \"N\" INTEGER DEFAULT 0,\n"
      . "    CONSTRAINT \"PK\" PRIMARY KEY (\"ID\")\n)\nDISTRIBUTE ON RANDOM;\nCOMMENT ON TABLE \"ADMIN\".\"I952_T\" IS 'c';",
      'ddl() of a table through the connection');
check(state(fn() => $nz->ddl('table', 'ADMIN', 'MISSING')) === '42704', 'ddl() of a missing table throws 42704');
check(str_contains((string) thrown(fn() => $nz->ddl('sequence', 'ADMIN', 'S')), "'database'"), 'ddl() of a sequence with no database names the missing parameter');
check(str_contains((string) thrown(fn() => $nz->ddl('sequence', 'ADMIN', 'S', 'DB')), 'does not exist'), 'a failed DDL source read throws the server error');
check(thrown(fn() => $nz->ddl('table', 'ADMIN', 'I952_T', null, '(INTEGER)')) !== null, 'ddl() refuses arguments for a table');
check(thrown(fn() => $nz->catalogQuery('site_key', ['a' => 'x'])) !== null, 'a key that the shipped file lacks is an error');

// A site document: a new key works with no code change, on this connection only.
$d3 = $doc; $new['max_nps'] = null; $d3['queries'][] = $new;
$nz->setCatalog(json_encode($d3));
check($nz->catalogQuery('site_key', ['a' => "o'k"]) === [['a' => 'x', 'n' => 7]], 'setCatalog(): a new row of a site document runs');
$sent = fake_sql($log);
check(end($sent) === "SELECT 'o''k' AS a, 7 AS n", 'the new row sends its SQL with the value as a literal and the integer default');
$nz->setCatalog(null);
check(thrown(fn() => $nz->catalogQuery('site_key', ['a' => 'x'])) !== null, 'setCatalog(null) goes back to the shipped copy');
// ---- The wrappers of CATALOG-AND-LOAD.md sections 3 and 4, through the connection.
$last = function () use ($log) { $s = fake_sql($log); return end($s); };
$w = [
    ['tableSizes', fn() => $nz->tableSizes('S', 'T%', 'D', 0), '_v_table_storage_stat', ["schema LIKE 'S'", "tablename LIKE 'T%'", 'objid > 0']],
    ['sessions', fn() => $nz->sessions('U%', 'D%'), '_v_session', ["LIKE 'U%'", "LIKE 'D%'"]],
    ['runningQueries', fn() => $nz->runningQueries(), '_v_qrystat', []],
    ['queryHistory', fn() => $nz->queryHistory('U%'), '_v_qryhist', ["LIKE 'U%'", 'ORDER BY qh_tsubmit DESC']],
    ['users', fn() => $nz->users('U%'), '_v_user', ["username LIKE 'U%'"]],
    ['groups', fn() => $nz->groups('G%'), '_v_group', ["groupname LIKE 'G%'"]],
    ['groupMembers', fn() => $nz->groupMembers('G%', 'U%'), '_v_groupusers', ["groupname LIKE 'G%'", "username LIKE 'U%'"]],
    ['functions', fn() => $nz->functions('S', 'F%', 'D', 0), '_v_function', ["function LIKE 'F%'", 'objid > 0']],
    ['aggregates', fn() => $nz->aggregates('S', 'A%', 'D'), '_v_aggregate', ["aggregate LIKE 'A%'", 'objid > 200000']],
    ['objects', fn() => $nz->objects('S', 'O%', 'VIEW'), '_v_objects', ["objname LIKE 'O%'", "objtype LIKE 'VIEW'"]],
    ['plainViews', fn() => $nz->plainViews('S', 'V%', 'D'), '_v_view', ["viewname LIKE 'V%'", "objtype = 'VIEW'"]],
    ['externalTable', fn() => $nz->externalTable('S', 'E1', 'D'), '_v_external', ["'E1'"]],
];
foreach ($w as [$name, $call, $view, $parts]) {
    $rows = $call();
    $sql = $last();
    $okSql = str_contains($sql, $view) && array_reduce($parts, fn($c, $x) => $c && str_contains($sql, $x), true);
    check($okSql, "$name() sends the query of the file for $view with its values");
    if (!$okSql) { fwrite(STDERR, "  sql: $sql\n"); }
    check(count($rows) === 1 && array_key_first($rows[0]) !== null && str_starts_with(reset($rows[0]), 'v_'),
          "$name() gives rows keyed by the names of the file");
}
check($nz->users('NONE') === [] && $nz->sessions('NONE') === [] && $nz->runningQueries() !== null,
      'a list wrapper with no row gives an empty list');
check($nz->plainViews('S', 'V%')[0]['viewname'] === 'v_viewname', 'plainViews() keys the rows by viewname');
check(state(fn() => $nz->externalTable('S', 'NONE', 'D')) === '42704', 'externalTable() of a missing table throws 42704, never an empty list');
$s0 = fake_sql($log);
check(thrown(fn() => $nz->tableSizes("a\0b")) !== null && count(fake_sql($log)) === count($s0), 'a NUL byte in a wrapper value is refused, and nothing is sent');
$nz->close();
[$port2, $pid2, $log2] = fake_start(fn(string $sql) => $sql === 'SELECT version() AS version'
    ? fr_select([['VERSION', 1043]], [[null]]) : fr_select([['A', 1043]], [['x']]));
$nz2 = SmartWire::connect('127.0.0.1', 'DB', 'u', 'p', $port2, 1, $lib);
check(str_contains((string) thrown(fn() => $nz2->tables()), 'gave no version text') && count(fake_sql($log2)) === 1,
      'a server that gives no version text is an error; no catalog query is chosen by chance');
$nz2->close();
fake_stop($pid2, $log2);
check(thrown(fn() => $nz->tables()) === 'connection closed', 'a catalog call on a closed connection throws');
fake_stop($pid, $log);
fake_done();
