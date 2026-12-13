<?php
/*
 * Offline test of batch B1 of the catalog and load extension:
 *   (b) #944 render hardening: a raw catalog fragment stays one piece of one
 *       statement, END_PROC never ends a procedure body early, and NPS block
 *       comments nest in every scanner of the driver;
 *   (c) names: a plain name folds to the identifier_case of the server, a
 *       quoted name keeps its case, in every named catalog function;
 *   (d) a NULL value in a {f:literal} or {f:ident} placeholder is an error;
 *   keys() of a table that does not exist is a not-found error.
 * Part A needs no library. Part B runs the connection methods against the
 * fake appliance through the real libsmartwire.
 *
 *     php -d ffi.enable=1 test/catalog_names_b1_test.php
 */
require_once __DIR__ . '/fake_nps_985.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireCatalog;
use SmartAssociates\SmartWire\SmartWireException;

const V112 = [11, 2, 1, 10];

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

$doc = json_decode(file_get_contents(__DIR__ . '/../../catalog-queries.json'), true);
$cat = new SmartWireCatalog();

/* ================= Part A: the renderer and the scanners ================= */

$S = 'ADMIN';
$FIX = [
    'table' => [['database' => 'DB', 'schema' => $S, 'tablename' => 'T', 'objtype' => 'TABLE', 'owner' => 'ADAM',
                 'description' => 'a table', 'objid' => 300001]],
    'columns' => [
        ['database' => 'DB', 'schema' => $S, 'relation' => 'T', 'relation_type' => 'TABLE', 'attnum' => 1, 'attname' => 'ID',
         'format_type' => 'INTEGER', 'attnotnull' => true, 'coldefault' => null, 'description' => null, 'atttypid' => 23, 'attcolleng' => 4],
    ],
    'primary_key' => [], 'unique_keys' => [], 'foreign_keys' => [], 'distribution_columns' => [], 'organize_columns' => [],
    'view' => [['database' => 'DB', 'schema' => $S, 'viewname' => 'V', 'owner' => 'ADAM', 'description' => 'a view',
                'definition' => 'SELECT 1;', 'objtype' => 'VIEW']],
    'procedure_definition' => [['database' => 'DB', 'schema' => $S, 'procedure' => 'P', 'proceduresignature' => 'P(INTEGER)',
        'arguments' => '(INTEGER)', 'returns' => 'INTEGER', 'varargs' => false, 'executedasowner' => false, 'owner' => 'ADAM',
        'description' => null, 'proceduresource' => "\nBEGIN\n  RETURN 1;\nEND;\n"]],
];
/** The DDL of $kind when the catalog field $field of the row $key is $value. */
$with = function (string $key, string $field, $value, string $kind, array $params, ?SmartWireCatalog $c = null) use ($FIX, $cat) {
    $fix = $FIX;
    $fix[$key][0][$field] = $value;
    return ($c ?? $cat)->renderDdl($kind, V112, $params, fn(string $k, array $p) => $fix[$k] ?? []);
};
$table = fn($default) => $with('columns', 'coldefault', $default, 'table', ['schema' => $S, 'relation' => 'T']);
$view = fn($def) => $with('view', 'definition', $def, 'view', ['schema' => $S, 'view' => 'V']);
$proc = fn($body) => $with('procedure_definition', 'proceduresource', $body, 'procedure',
                           ['schema' => $S, 'procedure' => 'P', 'arguments' => '(INTEGER)']);

// Data stays data: ', \ and ; inside a literal, a quoted name or a comment that ends.
$quoted = "'it''s \\ ; x'::\"NVARCHAR\"";
check(str_contains($table($quoted)[0], " DEFAULT $quoted NOT NULL") || str_contains($table($quoted)[0], " DEFAULT $quoted"),
      '#944 a default with a quote, a backslash and a ; in a literal stays data');
check(str_contains($table('"a;b"(1)')[0], 'DEFAULT "a;b"(1)'), '#944 a ; in a quoted name stays data');
check(str_contains($table('1 /* ; */ + 2')[0], 'DEFAULT 1 /* ; */ + 2'), '#944 a ; in a block comment stays data');
check(str_contains($table("1 -- ;\n + 2")[0], "DEFAULT 1 -- ;\n + 2"), '#944 a ; in a line comment that ends stays data');
$text = "SELECT ID FROM ADMIN.T WHERE (CUST <> 'a''b\\ ;c');";
$got = $view($text);
check(count($got) === 2 && str_ends_with($got[0], "AS\n$text"), '#944 a view definition with a final ; and a ; in a literal is kept');
check(str_ends_with($view(substr($text, 0, -1))[0], "c');"), '#944 a view definition with no terminator gets one');
$body = "\nBEGIN\n  RETURN 'x;y';  -- end; proc\nEND;\n";
check(str_contains($proc($body)[0], "BEGIN_PROC{$body}END_PROC;"), '#944 a body with ; in a literal and in a comment stays data');

// NPS block comments nest: a ; inside a nested comment is inside the comment.
check(str_contains($table('1 /* a /* b */ ; */ + 2')[0], 'DEFAULT 1 /* a /* b */ ; */ + 2'),
      '#944 a ; after the first */ of a NESTED block comment is still inside the comment');
check(str_contains((string) thrown(fn() => $table('0 /* a /* b */')), 'not complete'),
      '#944 a nested block comment that closes only the inner comment does not end');
check(str_contains((string) thrown(fn() => $table('1 /* a /* b */ */ ; DROP TABLE X')), "';'"),
      '#944 a ; after a nested block comment that ends is code and is refused');
check(SmartWireCatalog::codePositions('a /* x /* y */ z */ b') === [0, 20], 'the lexer counts the depth of a block comment');
check(SmartWireCatalog::skipBlockComment('/* a /* b */ c */ d', 0) === 17 && SmartWireCatalog::skipBlockComment('/* a /* b */', 0) === null,
      'skipBlockComment() gives the end of a nested comment, or null when it does not end');
[$sql, $names, $count] = SmartWirePDO_placeholders('SELECT /* a /* b ? */ c ? */ ?');
check($count === 1 && $sql === 'SELECT /* a /* b ? */ c ? */ ?', 'the PDO placeholder scanner skips a nested comment: one ? outside it');
$namedSql = (new ReflectionMethod(SmartWireCatalog::class, 'namedParams'));
$namedSql->setAccessible(true);
check(array_column($namedSql->invoke(null, 'SELECT /* :a /* :b */ :c */ :d, :e -- :f' . "\n" . ' , :g'), 2) === ['d', 'e', 'g'],
      'the catalog scanner of :name skips a nested comment and a line comment');

// A bare CR ends a -- comment: a server that reads CR as a line end runs the text after it.
check(str_contains((string) thrown(fn() => $table("0 --x\r; DROP TABLE t\n + 1")), "';'"),
      '#944 a ; after a CR that ends a -- comment is code and is refused (the text after the CR is not comment)');
check(str_contains((string) thrown(fn() => $view("SELECT 1 --x\r; DROP TABLE t\n")), "';'"),
      '#944 the same for a view definition');
check(str_contains($table("0 --x\r\n + 1")[0], "DEFAULT 0 --x\r\n + 1"), '#944 a -- comment that ends with CR LF stays data');
check(SmartWireCatalog::codePositions("a --x\r; b") === [0, 6, 8] && SmartWireCatalog::lineCommentEnd("--x\ry\nz", 0) === 3
      && SmartWireCatalog::lineCommentEnd('--x', 0) === 3, 'the lexer ends a -- comment at CR, at LF or at the end of the text');
check(array_column($namedSql->invoke(null, "SELECT :a --x :b\r, :c"), 2) === ['a', 'c'],
      'the catalog scanner of :name ends a -- comment at a CR');
[$sql, $names, $count] = SmartWirePDO_placeholders("SELECT ? --x ?\r, ?");
check($count === 2, 'the PDO placeholder scanner ends a -- comment at a CR');

// A ; outside a literal would start a second statement.
foreach (['0; DROP TABLE X', '0;'] as $bad) {
    check(str_contains((string) thrown(fn() => $table($bad)), "';'"), "#944 a default '$bad' is refused");
}
foreach (['SELECT 1; DROP TABLE X;', 'SELECT 1;;'] as $bad) {
    check(str_contains((string) thrown(fn() => $view($bad)), "';'"), "#944 a view definition '$bad' is refused");
}
// A literal, a quoted name or a comment that does not end would take the rest of the DDL with it.
foreach (["'abc", '"abc', '0 /* x'] as $bad) {
    check(str_contains((string) thrown(fn() => $table($bad)), 'not complete'), "#944 a default $bad that does not end is refused");
}
check(str_contains((string) thrown(fn() => $table('0 -- x')), 'comment'), '#944 a default that ends in a -- comment is refused');
check(str_contains((string) thrown(fn() => $view('SELECT 1 -- x')), 'comment'), '#944 a view definition that ends in a -- comment is refused');
check(str_contains((string) thrown(fn() => $view("SELECT 'a")), 'not complete'), '#944 a view definition with an open literal is refused');
check(str_contains((string) thrown(fn() => $table("0\0")), 'NUL'), '#944 a NUL in a fragment is refused');
// The closing word ends a procedure body early, in any case and place.
foreach (["\nBEGIN RETURN 1; END;\nEND_PROC; DROP TABLE X; BEGIN_PROC\n", "\n-- end_proc\n", "\nx := 'End_Proc';\n"] as $bad) {
    check(str_contains((string) thrown(fn() => $proc($bad)), 'END_PROC'), '#944 a body with END_PROC is refused: ' . json_encode($bad));
}
check(str_contains((string) thrown(fn() => $proc("\nBEGIN\0END;")), 'NUL'), '#944 a NUL in a body is refused');
// Only a fragment that ends its statement may end with ';'.
check(str_contains((string) thrown(fn() => $with('procedure_definition', 'returns', 'INTEGER;', 'procedure',
    ['schema' => $S, 'procedure' => 'P', 'arguments' => '(INTEGER)'])), "';'"), '#944 a ; at the end of RETURNS is refused');
check(thrown(fn() => $with('columns', 'format_type', 'INTEGER); DROP TABLE X; --', 'table', ['schema' => $S, 'relation' => 'T'])) !== null
      && str_contains((string) thrown(fn() => $with('columns', 'format_type', 'INTEGER); DROP TABLE X', 'table',
          ['schema' => $S, 'relation' => 'T'])), "';'"), '#944 a type text with ; is refused');
// A rule that adds text after a definition with a final ';' would make a second statement.
$d = $doc;
foreach ($d['ddl']['objects'] as &$o) {
    if ($o['object'] === 'view') {
        $o['clauses']['tail'] = ['template' => ' WITH NO DATA'];
        array_splice($o['clause_order'], 1, 0, ['tail']);
    }
}
unset($o);
check(str_contains((string) thrown(fn() => $with('view', 'definition', 'SELECT 1;', 'view', ['schema' => $S, 'view' => 'V'],
    new SmartWireCatalog(json_encode($d)))), 'after the end'), '#944 a clause after the end of a statement is refused');

// (d) a NULL in a {f:literal} or {f:ident} placeholder is an error.
foreach ([':literal' => 'a literal', ':ident' => 'an identifier'] as $spec => $what) {
    $d = $doc;
    foreach ($d['ddl']['objects'] as &$o) {
        if ($o['object'] === 'view') {
            unset($o['clauses']['comment']['if_set']);
            $o['clauses']['comment']['template'] = 'COMMENT ON VIEW {schema:ident} IS {description' . $spec . '}';
        }
    }
    unset($o);
    $msg = (string) thrown(fn() => $with('view', 'description', null, 'view', ['schema' => $S, 'view' => 'V'],
        new SmartWireCatalog(json_encode($d))));
    check(str_contains($msg, "DDL field 'description' is NULL and cannot be $what"), "(d) a NULL in {description$spec} is an error: $msg");
    $msg = (string) thrown(fn() => $with('view', 'description', '', 'view', ['schema' => $S, 'view' => 'V'],
        new SmartWireCatalog(json_encode($d))) ) ;
    check($spec === ':literal' ? $msg === '' : $msg !== '', "(d) an EMPTY text is not a NULL: " . ($spec === ':literal' ? 'an empty literal is fine' : 'an empty identifier is still refused'));
}

// (c) the fold, with no library.
check($cat->foldName('UPPERCASE', 'admin') === 'ADMIN' && $cat->foldName('LOWERCASE', 'ADMIN') === 'admin', 'names: a plain name folds to the case of the server');
check($cat->foldName('UPPERCASE', '"MixedCase"') === 'MixedCase' && $cat->foldName(null, '"MixedCase"') === 'MixedCase',
      'names: a quoted name keeps its case and needs no identifier_case');
check($cat->foldName('UPPERCASE', '"a""b c-d"') === 'a"b c-d', 'names: "" is one quote; blanks and hyphens stay');
check($cat->foldName('UPPERCASE', '"O\'Brien"') === "O'Brien" && $cat->foldName('UPPERCASE', "o'brien") === "O'BRIEN", "names: a single quote is a normal character");
foreach (['"abc', '"a"b"', '"'] as $bad) {
    check(str_contains((string) thrown(fn() => $cat->foldName('UPPERCASE', $bad)), 'not complete'), "names: the quoted name $bad is not complete");
}
check(str_contains((string) thrown(fn() => $cat->foldName('MIXEDCASE', 'x')), 'no active identifier_folds row')
      && str_contains((string) thrown(fn() => $cat->foldName(null, 'x')), 'no active identifier_folds row'),
      'names: an unknown identifier_case is an error, never a guess');
check(str_contains((string) thrown(fn() => $cat->foldName('UPPERCASE', 5)), 'must be text'), 'names: a number is not a name');
if (function_exists('mb_strtoupper')) {
    check($cat->foldName('UPPERCASE', "icx_stra\u{DF}e") === "ICX_STRA\u{DF}E", 'names: a character with no single-character form stays (ss: NPS keeps ICX_STRA' . "\u{DF}" . 'E)');
    check($cat->foldName('UPPERCASE', "\u{E4}\u{F6}\u{FC}") === "\u{C4}\u{D6}\u{DC}", 'names: a character with a one-character form folds');
    check($cat->foldName('LOWERCASE', "ICX_\u{130}") === "icx_\u{130}" && $cat->foldName('LOWERCASE', "ICX_\u{C4}B") === "icx_\u{E4}b",
          'names: the lower case of a dotted capital I stays, as on NPS');
} else {
    check(str_contains((string) thrown(fn() => $cat->foldName('UPPERCASE', "icx_stra\u{DF}e")), 'mbstring')
          && $cat->foldName('UPPERCASE', '"icx_stra' . "\u{DF}" . 'e"') === "icx_stra\u{DF}e",
          'names: without ext-mbstring a non-ASCII plain name is an error that names the extension; a quoted one works');
}
$odd = $doc;
$odd['identifier_folds']['rows'][0]['fold'] = 'title';
check(str_contains((string) thrown(fn() => (new SmartWireCatalog(json_encode($odd)))->foldName('UPPERCASE', 'x')), 'unknown fold'), 'names: a row with an unknown fold is an error');
// A row is data: a new row for another identifier_case needs no code change.
$extra = $doc;
$extra['identifier_folds']['rows'][] = ['rule_order' => 30, 'is_active' => true, 'identifier_case' => 'SITECASE', 'fold' => 'lower'];
check((new SmartWireCatalog(json_encode($extra)))->foldName('SITECASE', 'ABC') === 'abc', 'names: a new identifier_folds row works with no code change');
$spec = $cat->foldSpec();
$ran = 0;
$out = $cat->foldParams(['schema' => 'admin', 'relation' => '"t"', 'objtype_pattern' => 'view', 'min_objid' => 5,
                         'arguments' => '(integer)', 'table_pattern' => 'i944\\_%', 'database' => null], function () use (&$ran) { $ran++; return 'UPPERCASE'; });
check($out === ['schema' => 'ADMIN', 'relation' => 't', 'objtype_pattern' => 'view', 'min_objid' => 5, 'arguments' => '(integer)',
                'table_pattern' => 'I944\\_%', 'database' => null] && $ran === 1,
      'names: only name and pattern parameters fold; the escape stays; the case is read once');
$ran = 0;
$cat->foldParams(['schema' => '"admin"', 'relation' => '"t"'], function () use (&$ran) { $ran++; return 'UPPERCASE'; });
check($ran === 0 && in_array('schema', $spec['name_params'], true), 'names: a call with only quoted names reads no identifier_case');

/** The last SQL text that the server received. */
function lastSql(string $log): string
{
    $all = fake_sql($log);
    return (string) end($all);
}

/** PDO placeholders() without the PDO class (the method is static). */
function SmartWirePDO_placeholders(string $sql): array
{
    return \SmartAssociates\SmartWire\SmartWirePDO::placeholders($sql);
}

/* ================= Part B: the connection methods, fake appliance ================= */
$lib = fake_lib();
$S_COLS = fn(string $key) => array_map(fn($n) => [strtoupper($n), 1043], array_values(array_filter($GLOBALS['doc']['queries'],
    fn($q) => $q['key'] === $key))[0]['columns']);
$answer = function (string $sql) use ($S_COLS) {
    if ($sql === 'SELECT version() AS version') return fr_select([['VERSION', 1043]], [['Release 11.2.1.10 [Build 300]']]);
    if ($sql === 'SELECT identifier_case') return fr_select([['IDENTIFIER_CASE', 1043]], [[$GLOBALS['idcase']]]);
    if (str_contains($sql, 'FROM _v_schema WHERE')) {             // the schema check of exportDdl
        return preg_match("/schema LIKE 'ADMIN'/", $sql)
            ? fr_select($S_COLS('schemas'), [['DB', 'ADMIN', 'ADAM', '300000']]) : fr_select($S_COLS('schemas'), []);
    }
    if (str_contains($sql, '_v_table WHERE schema = ') && str_contains($sql, 'tablename = ')) {   // the query 'table'
        return str_contains($sql, "'GONE'") ? fr_select($S_COLS('table'), [])
            : fr_select($S_COLS('table'), [['DB', 'ADMIN', 'T', 'TABLE', 'ADAM', null, '300001']]);
    }
    if (str_contains($sql, '_v_relation_column')) {
        return fr_select($S_COLS('columns'), [['DB', 'ADMIN', 'T', 'TABLE', '1', 'ID', 'INTEGER', 't', null, null, '23', '4']]);
    }
    if (str_contains($sql, '_v_relation_keydata')) {
        $key = str_contains($sql, "contype = 'p'") ? 'primary_key' : (str_contains($sql, "contype = 'u'") ? 'unique_keys'
             : (str_contains($sql, "contype = 'f'") ? 'foreign_keys' : 'referencing_keys'));
        return fr_select($S_COLS($key), []);
    }
    foreach (['tables', 'plain_views', 'procedures', 'synonyms', 'sequences'] as $k) {
        $q = array_values(array_filter($GLOBALS['doc']['queries'], fn($q) => $q['key'] === $k))[0];
        if (str_starts_with($sql, substr($q['sql'], 0, strpos($q['sql'], ' FROM ')) . ' FROM ')) {
            return fr_select($S_COLS($k), []);
        }
    }
    return fr_select([['A', 1043]], []);
};
$connect = function (string $idcase) use ($answer, $lib) {
    $GLOBALS['idcase'] = $idcase;                 // the forked server reads it when it answers
    [$port, $pid, $log] = fake_start($answer);
    return [SmartWire::connect('127.0.0.1', 'DB', 'u', 'p', $port, 1, $lib), $pid, $log];
};

[$nz, $pid, $log] = $connect('UPPERCASE');
$nz->columns('admin', 'i944_t');
$sent = fake_sql($log);
check($sent[0] === 'SELECT version() AS version' && $sent[1] === 'SELECT identifier_case'
      && str_contains($sent[2], "schema = 'ADMIN' AND name = 'I944_T'"),
      'names: columns(admin, i944_t) reads the identifier_case and asks for ADMIN and I944_T');
$nz->columns('"Mixed"', '"x""y"');
check(str_contains(lastSql($log), "schema = 'Mixed' AND name = 'x\"y'")
      && count(array_filter($sent, fn($s) => $s === 'SELECT identifier_case')) === 1,
      'names: a quoted name keeps its case, "" is one quote, and the identifier_case is read once');
check($nz->foldName('abc') === 'ABC' && $nz->foldName('"abc"') === 'abc' && $nz->identifierCase() === 'UPPERCASE',
      'names: the public foldName() of the connection folds like the catalog functions');
$nz->tables('admin', 'i944\\_%');
check(str_contains(lastSql($log), "schema LIKE 'ADMIN' AND tablename LIKE 'I944\\_%'"), 'names: a plain LIKE pattern folds; the escape stays');
$nz->tables('admin', 'i944%', null, 'view');
check(str_contains(lastSql($log), "objtype LIKE 'view'"), 'names: an object type pattern is not folded');
// The generic call does not fold.
$nz->catalogQuery('tables', ['schema_pattern' => 'admin']);
check(str_contains(lastSql($log), "schema LIKE 'admin'"), 'names: the generic catalogQuery() does not fold');
// export_ddl: a plain schema folds, a quoted lower-case schema is not found.
check($nz->exportDdl('admin') === [], 'names: exportDdl(admin) finds the schema ADMIN');
check(state(fn() => $nz->exportDdl('"admin"')) === '42704', 'names: exportDdl("admin") in quotes finds no schema on an UPPERCASE system');
check(state(fn() => $nz->exportDdl('nope')) === '42704', 'names: a schema that does not exist is still an error');
// keys() of a table that does not exist is a not-found error.
check(state(fn() => $nz->keys('admin', 'gone')) === '42704', 'keys() of a table that does not exist throws 42704');
check($nz->keys('admin', 't') === ['primary_key' => [], 'unique_keys' => [], 'foreign_keys' => [], 'referencing_keys' => []],
      'keys() of a table with no key gives four empty lists');
$before = count(fake_sql($log));
check(thrown(fn() => $nz->columns('"abc', 't')) !== null && count(fake_sql($log)) === $before, 'names: an incomplete quoted name is refused and nothing is sent');
$nz->close();
fake_stop($pid, $log);

// A fully quoted call sends no identifier_case query.
[$nz, $pid, $log] = $connect('UPPERCASE');
$nz->columns('"admin"', '"t"');
check(!in_array('SELECT identifier_case', fake_sql($log), true), 'names: a fully quoted call sends no identifier_case query');
$nz->close();
fake_stop($pid, $log);

// A LOWERCASE server folds to lower case.
[$nz, $pid, $log] = $connect('LOWERCASE');
$nz->columns('ADMIN', 'T');
check(str_contains(lastSql($log), "schema = 'admin' AND name = 't'"), 'names: a LOWERCASE server folds to lower case');
$nz->close();
fake_stop($pid, $log);

// An unknown identifier_case is an error and sends no catalog query.
[$nz, $pid, $log] = $connect('MIXEDCASE');
$msg = (string) thrown(fn() => $nz->columns('admin', 't'));
check(str_contains($msg, 'no active identifier_folds row') && !array_filter(fake_sql($log), fn($s) => str_contains($s, '_v_relation_column')),
      'names: an unknown identifier_case is an error and no catalog query is sent');
check(str_contains((string) thrown(fn() => $nz->foldName('x')), 'MIXEDCASE'), 'names: foldName() of the connection refuses an unknown identifier_case');
$nz->close();
fake_stop($pid, $log);

// A non-ASCII plain name through the connection (needs ext-mbstring).
if (function_exists('mb_strtoupper')) {
    [$nz, $pid, $log] = $connect('UPPERCASE');
    $nz->columns('admin', "icx_stra\u{DF}e");
    check(str_contains(lastSql($log), "name = 'ICX_STRA\u{DF}E'"), 'names: icx_stra' . "\u{DF}" . 'e finds ICX_STRA' . "\u{DF}" . 'E, as on NPS');
    $nz->close();
    fake_stop($pid, $log);
}

fake_done();
