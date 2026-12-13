<?php
/*
 * Offline test of the bulk load of batch B2 (CATALOG-AND-LOAD.md section 7):
 * SmartWire::loadRows() and SmartWire::loadCsv() against a fake appliance
 * that answers the external-table INSERT the way NPS does (the 'l' file
 * request, the 'e' log frames, the command tag). Ports the cases of the
 * Python tests bulk_load_test.py and load_review_1110_test.py that apply,
 * and the later rules of the B2 brief (dotted names, the error code rule,
 * log and exception privacy, rule keys, name trim, sparse CSV line map).
 *
 *     php -d ffi.enable=1 test/bulk_load_b2_test.php
 *     php -d ffi.enable=1 test/bulk_load_b2_test.php --update   (copy the master bulk-load.json in)
 */
require_once __DIR__ . '/fake_nps_985.php';

// GUARD TESTS NEVER HANG: some guards here are a timeout or a cancel. When a
// guard is gone, the test must fail, not wait for ever. SIGALRM stops this
// process (exit status 142) after 180 s. A full run takes a few seconds.
pcntl_alarm(180);

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireBadRowsException;
use SmartAssociates\SmartWire\SmartWireCsvLineMap;
use SmartAssociates\SmartWire\SmartWireException;
use SmartAssociates\SmartWire\SmartWireLoad;
use SmartAssociates\SmartWire\SmartWireLoadException;
use SmartAssociates\SmartWire\SmartWireValue;

const MASTER = __DIR__ . '/../../bulk-load.json';
const SOURCE = __DIR__ . '/../src/SmartWire.php';

if (in_array('--update', $argv, true)) {
    $src = file_get_contents(SOURCE);
    $new = preg_replace_callback("/(<<<'SMARTWIRE_BULK_LOAD_JSON'\n).*?(\nSMARTWIRE_BULK_LOAD_JSON;)/s",
        fn($m) => $m[1] . rtrim(file_get_contents(MASTER), "\n") . $m[2], $src, 1, $n);
    if ($n !== 1) { fwrite(STDERR, "FAIL: the SHIPPED_JSON block was not found\n"); exit(1); }
    file_put_contents(SOURCE, $new);
    echo "SmartWire.php now holds the master bulk-load.json\n";
    exit(0);
}

function thrown(callable $f): ?Throwable
{
    try { $f(); } catch (Throwable $e) { return $e; }
    return null;
}

/* ================= Part A: no server ================= */

$master = file_get_contents(MASTER);
check(SmartWireLoad::SHIPPED_JSON . "\n" === $master,
      'the copy in SmartWire.php equals smartwire-drivers/bulk-load.json (else run this test with --update)');
check(SmartWireLoad::document()['version'] === 1, 'the shipped file parses');
$doc = json_decode($master, true);

// RULE KEYS: a key or value that the reader does not know is an error.
foreach (['csv_rules key', 'csv encoding', 'csv unquoted_empty', 'record ends', 'escape_rules key', 'column encoding',
          'float form', 'type kind', 'using placeholder', 'file version'] as $what) {
    $d = $doc;
    // Each mutation: edit the decoded array, then parse it.
    switch ($what) {
        case 'csv_rules key': $d['csv_rules']['dialect'] = 'excel'; break;
        case 'csv encoding': $d['csv_rules']['encoding'] = 'latin1'; break;
        case 'csv unquoted_empty': $d['csv_rules']['unquoted_empty'] = 'empty_string'; break;
        case 'record ends': $d['csv_rules']['record_ends'] = ["\n"]; break;
        case 'escape_rules key': $d['escape_rules']['quote'] = '"'; break;
        case 'column encoding': $d['column_encodings'][0]['encoding'] = 'utf-16'; break;
        case 'float form': $d['float_text_rules'][0]['form'] = 'scientific'; break;
        case 'type kind': $d['type_rules'][0]['kind'] = 'money'; break;
        case 'using placeholder': $d['using_options'][0]['value'] = '{bogus}'; break;
        case 'file version': $d['version'] = 2; break;
    }
    $e = thrown(fn() => SmartWireLoad::document(json_encode($d)));
    check($e instanceof SmartWireException && str_contains($e->getMessage(), 'bulk-load.json'), "RULE KEYS: an unknown $what is refused");
}

// RULE KEYS DETAIL: the five checks of _check_rule_keys (the Python reference).
foreach (['limit stat' => fn(&$d) => $d['type_rules'][0]['limits'][0]['stat'] = 'min_valu',
          'limit key' => fn(&$d) => $d['type_rules'][0]['limits'][0]['minimum'] = 1,
          'template placeholder' => fn(&$d) => $d['type_rules'][1]['template'] = 'NUMERIC({precison},0)',
          'using placeholder log_dir' => fn(&$d) => $d['using_options'][0]['value'] = '{log_dir}',
          'ignore_case' => fn(&$d) => $d['value_refusals'][0]['ignore_case'] = 'yes',
          'escape length' => fn(&$d) => $d['escape_rules']['escape'] = '\\\\'] as $what => $f) {
    $d = $doc;
    $f($d);
    $e = thrown(fn() => SmartWireLoad::document(json_encode($d)));
    check($e instanceof SmartWireException && str_contains($e->getMessage(), 'bulk-load.json'),
          "RULE KEYS DETAIL: a bad $what is refused" . ($e ? ' (' . $e->getMessage() . ')' : ''));
}
$d = $doc;
$d['type_rules'][] = array_merge($d['type_rules'][1], ['template' => 'NUMERIC({precison},0)', 'is_active' => false, 'rule_order' => 9999]);
$d['value_refusals'][] = array_merge($d['value_refusals'][0], ['ignore_case' => 'yes', 'is_active' => false, 'rule_order' => 9999]);
check(thrown(fn() => SmartWireLoad::document(json_encode($d))) === null, 'RULE KEYS DETAIL: inactive rows are not checked');

// RULE KEYS AND is_active: the strict check reads only the active rows. An
// inactive row may name a value that the driver does not implement yet.
foreach (['column_encodings' => ['encoding', 'utf-16'], 'float_text_rules' => ['form', 'scientific'],
          'type_rules' => ['kind', 'money'], 'text_rules' => ['kind', 'money']] as $sec => [$key, $val]) {
    $d = $doc;
    $d[$sec][] = array_merge($d[$sec][0], [$key => $val, 'is_active' => false, 'rule_order' => 9999]);
    $e = thrown(fn() => SmartWireLoad::document(json_encode($d)));
    check($e === null, "RULE KEYS: an inactive $sec row with the unknown $key '$val' is allowed" . ($e ? ' (' . $e->getMessage() . ')' : ''));
    $d[$sec][count($d[$sec]) - 1]['is_active'] = true;
    $e = thrown(fn() => SmartWireLoad::document(json_encode($d)));
    check($e instanceof SmartWireException && str_contains($e->getMessage(), $val), "RULE KEYS: the same $sec row is refused when it is active");
}
$d = $doc;
$d['using_options'][] = ['option' => 'BOGUS', 'value' => '{bogus}', 'rule_order' => 9999, 'is_active' => false];
check(thrown(fn() => SmartWireLoad::document(json_encode($d))) === null, 'RULE KEYS: an inactive using_options row with an unknown placeholder is allowed');

// The four load refusals before the fold, and NAME TRIM.
foreach (['""' => 'must not be empty', 'a"b' => 'must not hold a double quote', 'abc"' => 'must not hold a double quote',
          '"abc' => 'start and end', '"a"b"' => 'start and end', 'sales.orders' => "must not hold a '.'",
          ' sales.orders ' => "must not hold a '.'", '   ' => 'not only blanks', '' => 'non-empty'] as $name => $why) {
    $e = thrown(fn() => SmartWireLoad::checkLoadName('table', $name));
    check($e instanceof InvalidArgumentException && str_contains($e->getMessage(), $why), 'the load refuses the name ' . json_encode($name) . " ($why)");
}
check(SmartWireLoad::checkLoadName('table', '"a.b"') === '"a.b"' && SmartWireLoad::checkLoadName('table', ' id ') === 'id'
      && SmartWireLoad::checkLoadName('table', ' " x " ') === '" x "',
      'a quoted "a.b" stays allowed; blanks around a plain name go; a quoted name keeps its blanks');

// Value kinds and text forms.
check(SmartWireLoad::valueKind(null) === null && SmartWireLoad::valueKind(true) === 'boolean' && SmartWireLoad::valueKind(1) === 'integer'
      && SmartWireLoad::valueKind(1.5) === 'float' && SmartWireLoad::valueKind('a') === 'text'
      && SmartWireLoad::valueKind(new DateTimeImmutable('now', new DateTimeZone('UTC'))) === 'timestamp'
      && SmartWireLoad::valueKind(SmartWireValue::bytes('x')) === 'bytes' && SmartWireLoad::valueKind(SmartWireValue::decimal('1.5')) === 'decimal'
      && SmartWireLoad::valueKind(SmartWireValue::date('2024-02-29')) === 'date' && SmartWireLoad::valueKind(SmartWireValue::time('23:59:59.5')) === 'time',
      'valueKind() maps each PHP value to its kind');
check(thrown(fn() => SmartWireLoad::valueKind([1])) instanceof InvalidArgumentException
      && thrown(fn() => SmartWireLoad::valueKind(new stdClass())) instanceof InvalidArgumentException, 'an array or another object cannot load');
foreach ([fn() => SmartWireValue::decimal('1e5'), fn() => SmartWireValue::decimal('NaN'), fn() => SmartWireValue::date('2023-02-29'),
          fn() => SmartWireValue::date('0000-01-01'), fn() => SmartWireValue::time('24:00:00'), fn() => SmartWireValue::time('10:00:00+01')] as $f) {
    check(thrown($f) instanceof InvalidArgumentException, 'SmartWireValue refuses a value of the wrong form');
}
check(SmartWireLoad::floatText(1e-07, 'positional') === '0.0000001' && SmartWireLoad::floatText(1e-07, 'shortest') === '1e-07'
      && SmartWireLoad::floatText(1.5e300, 'shortest') === '1.5e+300' && SmartWireLoad::floatText(0.1, 'shortest') === '0.1'
      && SmartWireLoad::floatText(-0.0, 'shortest') === '-0' && SmartWireLoad::floatText(INF, 'shortest') === 'inf'
      && SmartWireLoad::floatText(-INF, 'shortest') === '-inf' && SmartWireLoad::floatText(NAN, 'shortest') === 'nan'
      && SmartWireLoad::floatText(5e-324, 'shortest') === '5e-324' && SmartWireLoad::floatText(123456789.25, 'positional') === '123456789.25',
      'floatText(): the shortest text for DOUBLE, positional digits for NUMERIC');
check(thrown(fn() => SmartWireLoad::floatText(INF, 'positional')) instanceof DomainException, 'infinity cannot load into NUMERIC');
foreach ([0.1, 1/3, 1e22, 2.5e-5, -7.0e15, 1.7976931348623157e308] as $f) {
    check((float) SmartWireLoad::floatText($f, 'shortest') === $f && (float) SmartWireLoad::floatText($f, 'positional') === $f,
          "the float $f reads back exactly in both forms");
}

// The CSV reader.
$tmp = sys_get_temp_dir() . '/swp_b2_' . getmypid();
@mkdir($tmp, 0700);
$csv = function (string $bytes, string $delim = ',', ?string $quote = '"') use ($tmp, $doc): array {
    file_put_contents("$tmp/r.csv", $bytes);
    return iterator_to_array(SmartWireLoad::csvRecords("$tmp/r.csv", $delim, $quote, $doc['csv_rules'], 'loadCsv'), false);
};
check($csv("a,b\n1,\n,\"\"\n") === [[1, ['a', 'b']], [2, ['1', null]], [3, [null, '']]], 'CSV: an unquoted empty field is NULL, a quoted empty field is the empty string');
check($csv("\xEF\xBB\xBFa\r\n\r\n1\r2\n") === [[1, ['a']], [3, ['1']], [4, ['2']]], 'CSV: BOM removed; CR LF, CR and LF end a record; an empty line is skipped and counts');
check($csv("a,b\n\"x,y\",\"say \"\"hi\"\"\"\n\"two\r\nlines\",z\nlast,\"q\"") === [[1, ['a', 'b']], [2, ['x,y', 'say "hi"']], [3, ["two\r\nlines", 'z']], [5, ['last', 'q']]],
      'CSV: a quoted field holds the delimiter, a doubled quote and a line break; the next record names its own line');
check($csv("a\"b,c\n") === [[1, ['a"b', 'c']]], 'CSV: a quote inside an unquoted field is data');
// RULE KEYS: strip_bom and skip_empty_lines work for both values.
$rulesOff = $doc['csv_rules'];
$rulesOff['strip_bom'] = false;
$rulesOff['skip_empty_lines'] = false;
file_put_contents("$tmp/r.csv", "\xEF\xBB\xBFa\n\n1\n");
$off = iterator_to_array(SmartWireLoad::csvRecords("$tmp/r.csv", ',', '"', $rulesOff, 'loadCsv'), false);
check($off === [[1, ["\xEF\xBB\xBFa"]], [2, [null]], [3, ['1']]],
      'CSV: strip_bom false keeps the BOM; skip_empty_lines false reads an empty line as one NULL field (' . json_encode($off) . ')');
check($csv("a\xC2\xA7b\n\"x\xC2\xA7y\"\xC2\xA7z\n", "\xC2\xA7") === [[1, ['a', 'b']], [2, ["x\xC2\xA7y", 'z']]], 'CSV: a delimiter that is not ASCII works');
check($csv("a|\"b\n", '|', null) === [[1, ['a', '"b']]], 'CSV: quote null reads a quote as data');
$e = thrown(fn() => $csv("\"a\"x,b\n"));
check($e instanceof InvalidArgumentException && str_contains($e->getMessage(), 'line 1') && !str_contains($e->getMessage(), 'x,b'),
      'CSV: a character after a closing quote is an error that names the line, not the value');
$e = thrown(fn() => $csv("a\n\"open\nmore\n"));
check($e instanceof InvalidArgumentException && str_contains($e->getMessage(), 'starts on line 2'), 'CSV: a quoted field with no closing quote is an error');
$e = thrown(fn() => $csv("a\n\xff\n"));
check($e instanceof SmartWireException && str_contains($e->getMessage(), 'line 2') && $e->getSqlState() === '22021', 'CSV: a line that is not UTF-8 is an error that names the line');
$big = str_repeat("x,y\n", 3000) . "\"p\nq\",z\n";
$rec = $csv($big);
check(count($rec) === 3001 && end($rec) === [3001, ["p\nq", 'z']], 'CSV: a file larger than one block (CR LF across blocks) reads whole');

// SPARSE CSV LINE MAP.
$map = new SmartWireCsvLineMap();
for ($i = 1; $i <= 100000; $i++) $map->add($i + 1);                // a header, then one record per line
check($map->entries() === 1 && $map->lineOf(1) === 2 && $map->lineOf(100000) === 100001 && $map->lineOf(100001) === null,
      'line map: 100000 one-line records keep ONE entry');
$map->clear();
foreach ([2, 3, 5, 6, 9] as $l) $map->add($l);
check($map->entries() === 3 && $map->lineOf(3) === 5 && $map->lineOf(4) === 6 && $map->lineOf(5) === 9, 'line map: an entry only where the run of lines breaks');

// SERVER REASON CLASS (second version): no part of the server reason, also
// not a letters-only prefix: the reason can hold the value anywhere.
$d1 = SmartWireLoad::describeBad([['row' => 3, 'line' => 4, 'column' => 'D', 'type' => 'DATE', 'reason' => 'bad date "SECRET"'],
                                  ['row' => 5, 'line' => null, 'column' => 'N', 'type' => 'NUMERIC', 'reason' => 'Bad numeric value Smith in column 3']]);
check(!str_contains($d1, 'SECRET') && !str_contains($d1, 'Smith') && !str_contains($d1, 'numeric value') && !str_contains($d1, 'bad date')
      && str_contains($d1, '2 bad rows refused by the server') && str_contains($d1, 'row 3 line 4 (column D, DATE)') && str_contains($d1, 'row 5 (column N, NUMERIC)'),
      'describeBad(): fixed text, the count, the row, the line and the column, no part of the reason (' . $d1 . ')');

/* ================= Part B: the fake appliance ================= */

$lib = fake_lib();
$GLOBALS['updir'] = "$tmp/srv";
@mkdir($GLOBALS['updir'], 0700);
$colsOf = array_map(fn($n) => [strtoupper($n), 1043], array_values(array_filter($doc ? json_decode(file_get_contents(__DIR__ . '/../../catalog-queries.json'), true)['queries'] : [],
    fn($q) => $q['key'] === 'columns'))[0]['columns']);
$GLOBALS['colsOf'] = $colsOf;
// The tables that exist on the fake appliance: name => [relation type, [[column, FORMAT_TYPE], ...]].
$GLOBALS['tables'] = [
    'EXIST' => ['TABLE', [['ID', 'INTEGER'], ['V', 'CHARACTER VARYING(20)'], ['N', 'NATIONAL CHARACTER VARYING(20)']]],
    'NUMS' => ['TABLE', [['R', 'REAL'], ['D', 'NUMERIC(20,10)'], ['F', 'DOUBLE PRECISION']]],
    'BIN' => ['TABLE', [['B', 'BINARY VARYING(10)']]],
    'A VIEW' => ['VIEW', [['X', 'INTEGER']]],
    'BAD1' => ['TABLE', [['ID', 'INTEGER'], ['D', 'DATE']]],
    'BADALL' => ['TABLE', [['ID', 'INTEGER'], ['D', 'DATE']]],
    'ERR57014' => ['TABLE', [['ID', 'INTEGER'], ['D', 'DATE']]],
    'OVER' => ['TABLE', [['ID', 'INTEGER']]],
    'SHORT' => ['TABLE', [['ID', 'INTEGER']]],
    'BADTAG' => ['TABLE', [['ID', 'INTEGER']]],
    'SLOW' => ['TABLE', [['ID', 'INTEGER']]],
];

function fr_load(string $path): string
{
    return 'l' . "\0\0\0\0" . "\0\0\0\0" . $path . "\0" . pack('N', 1) . pack('N', 0) . pack('N', 16384);
}

function fr_log(string $dir, string $name, string $data): string
{
    return 'e' . "\0\0\0\0" . pack('N', strlen($dir) + 1) . $dir . "\0" . $name . "\0" . pack('N', 1)
         . pack('N', strlen($data)) . $data . pack('N', 0);
}

function sql_lit(string $sql, string $re): ?string
{
    return preg_match($re, $sql, $m) ? str_replace("''", "'", $m[1]) : null;
}

/** The answer of the fake appliance (runs in the forked server). */
function answer(string $sql)
{
    switch ($sql) {
        case 'SELECT version() AS version': return fr_select([['VERSION', 1043]], [['Release 11.2.1.10 [Build 300]']]);
        case 'SELECT identifier_case': return fr_select([['IDENTIFIER_CASE', 1043]], [['UPPERCASE']]);
        case 'SELECT CURRENT_SCHEMA': return fr_select([['CURRENT_SCHEMA', 1043]], [['ADMIN']]);
        case 'BEGIN': return fr_cmd('BEGIN');
        case 'COMMIT': return fr_cmd('COMMIT');
        case 'ROLLBACK': return fr_cmd('ROLLBACK');
    }
    if (str_contains($sql, '_v_relation_column')) {
        $name = sql_lit($sql, "/AND name = '((?:[^']|'')*)'/");
        $t = $GLOBALS['tables'][$name] ?? null;
        $rows = [];
        foreach ($t[1] ?? [] as $i => [$c, $type]) {
            $rows[] = ['DB', 'ADMIN', $name, $t[0], (string) ($i + 1), $c, $type, 'f', null, null, '0', '0'];
        }
        return fr_select($GLOBALS['colsOf'], $rows);
    }
    if (str_starts_with($sql, 'CREATE TABLE')) return fr_cmd('CREATE TABLE');
    if (str_starts_with($sql, 'DROP TABLE')) return fr_cmd('DROP TABLE');
    if (str_starts_with($sql, 'INSERT INTO') && str_contains($sql, 'EXTERNAL')) {
        $path = sql_lit($sql, "/EXTERNAL '((?:[^']|'')*)'/");
        $logdir = sql_lit($sql, "/LOGDIR '((?:[^']|'')*)'/");
        $table = preg_match('/INSERT INTO "[^"]*"\."((?:[^"]|"")*)"/', $sql, $m) ? $m[1] : '';
        $read = function ($s) use ($path) {
            fake_read_n($s, 4);                              // client version
            $u = '';
            for (;;) {
                $t = unpack('N', fake_read_n($s, 4))[1];
                if ($t !== 1) break;                         // DONE (3) or ERROR (2)
                $n = unpack('N', fake_read_n($s, 4))[1];
                $u .= fake_read_n($s, $n);
            }
            $dir = dirname($path);
            file_put_contents($GLOBALS['updir'] . '/upload', $u);
            file_put_contents($GLOBALS['updir'] . '/modes', sprintf('%o %o', fileperms($dir) & 0777, fileperms($path) & 0777));
            // Records end at an LF that no escape character comes before.
            $GLOBALS['nrows'] = preg_match_all('/(?<!\\\\)(?:\\\\\\\\)*\n/', $u);
        };
        $logLine = "Found bad records\n\n  1: 2(9) [2, DATE] month greater than 12, \"2024-13-45\"\n";
        if (str_starts_with($table, 'NEWSMITH')) {     // a reason with a letters-only value
            $logLine = "Found bad records\n\n  1: 2(9) [2, NUMERIC] Bad numeric value Smith in column 3\n";
            $table = $table === 'NEWSMITH1' ? 'BAD1' : 'BADALL';
        }
        $table = str_starts_with($table, 'NEWOVER') ? 'OVER' : (str_starts_with($table, 'NEWBAD') ? 'BADALL' : $table);
        switch ($table) {
            case 'BAD1':      // one bad row of 3, MAXERRORS not reached
                return [fr_load($path), $read, fn($s) => fwrite($s, fr_log($logdir, 'BAD1.DB', $logLine) . fr_cmd('INSERT 0 ' . ($GLOBALS['nrows'] - 1)))];
            case 'BADALL':    // MAXERRORS reached; this answer has no 'x' (see load_parser_abort_b2_test.php)
                return [fr_load($path), $read, fn($s) => fwrite($s, fr_log($logdir, 'BADALL.DB', $logLine)
                    . fr_s('E', "ERROR:  External Table : count of bad input rows reached maxerrors limit\n") . fr_z())];
            case 'ERR57014':  // one bad row logged, then the statement is cancelled
                return [fr_load($path), $read, fn($s) => fwrite($s, fr_log($logdir, 'E.DB', $logLine)
                    . fr_s('E', "ERROR:  Query was cancelled.\n") . fr_z())];
            case 'OVER':
                return [fr_load($path), $read, fn($s) => fwrite($s, fr_cmd('INSERT 0 ' . ($GLOBALS['nrows'] + 5)))];
            case 'SHORT':     // the server leaves rows out with no error
                return [fr_load($path), $read, fn($s) => fwrite($s, fr_cmd('INSERT 0 0'))];
            case 'BADTAG':
                return [fr_load($path), $read, fn($s) => fwrite($s, fr_cmd('INSERT'))];
            case 'SLOW':      // runs until the cancel, then a log frame and the cancel error
                return [fr_load($path), $read, null, fn($s) => fwrite($s, fr_log($logdir, 'SLOW.DB', "Found bad records\n\n")
                    . fr_s('E', "ERROR:  Query was cancelled.\n") . fr_z())];
        }
        return [fr_load($path), $read, fn($s) => fwrite($s, fr_cmd('INSERT 0 ' . $GLOBALS['nrows']))];
    }
    return fr_select([['A', 1043]], []);
}

$errLog = "$tmp/php_error.log";
ini_set('error_log', $errLog);
ini_set('log_errors', '1');

[$port, $pid, $log] = fake_start('answer');
$nz = SmartWire::connect('127.0.0.1', 'DB', 'u', 'pw', $port, 0, $lib);

/** The SQL texts that the load sent since $from. */
$since = function (int $from) use ($log): array { return array_slice(fake_sql($log), $from); };
$mark = fn(): int => count(fake_sql($log));
$upload = fn(): string => (string) @file_get_contents($GLOBALS['updir'] . '/upload');
$insertOf = fn(array $s): string => (string) (array_values(array_filter($s, fn($q) => str_starts_with($q, 'INSERT')))[0] ?? '');
$workOf = fn(string $insert): string => dirname((string) sql_lit($insert, "/EXTERNAL '((?:[^']|'')*)'/"));

try {
    /* ---- a new table from rows of every kind ---- */
    $m = $mark();
    $ts = new DateTimeImmutable('2024-02-29 13:45:01.5', new DateTimeZone('UTC'));
    $r = $nz->loadRows('icx_php_b2_new', [
        [1, 1.5, true, 'a', $ts, SmartWireValue::decimal('12.50'), SmartWireValue::date('2024-02-29'), SmartWireValue::time('08:00:00'), SmartWireValue::bytes("\x01|\\")],
        [-9, 1e-07, false, "x\\N|\r\n", null, SmartWireValue::decimal('-0.125'), null, null, null],
        [null, null, null, '', null, null, null, null, SmartWireValue::bytes("\n")],
    ], ['id', 'f', 'b', 't', 'ts', 'dec', 'd', 'tm', 'by']);
    $s = $since($m);
    $create = (string) (array_values(array_filter($s, fn($q) => str_starts_with($q, 'CREATE')))[0] ?? '');
    check($create === 'CREATE TABLE "ADMIN"."ICX_PHP_B2_NEW" ("ID" BIGINT, "F" DOUBLE PRECISION, "B" BOOLEAN, "T" NVARCHAR(6), '
          . '"TS" TIMESTAMP, "DEC" NUMERIC(5,3), "D" DATE, "TM" TIME, "BY" VARBINARY(3)) DISTRIBUTE ON RANDOM',
          'loadRows(): the plain names fold, and every kind gets its type from type_rules (' . $create . ')');
    $ins = $insertOf($s);
    $work = $workOf($ins);
    check(str_starts_with($ins, 'INSERT INTO "ADMIN"."ICX_PHP_B2_NEW" ("ID", "F", "B", "T", "TS", "DEC", "D", "TM", "BY") SELECT * FROM EXTERNAL \'')
          && str_contains($ins, "USING (REMOTESOURCE 'odbc' DELIMITER '|' ESCAPECHAR '\\' NULLVALUE '\\N' ENCODING 'internal' CTRLCHARS TRUE CRINSTRING TRUE DATESTYLE 'YMD' DATEDELIM '-' TIMESTYLE '24HOUR' BOOLSTYLE '1_0' TRUNCSTRING FALSE MAXERRORS 1 LOGDIR '" . $work . "')"),
          'ONE INSERT with the USING options of bulk-load.json, MAXERRORS = max_errors + 1, LOGDIR = the work directory');
    check(in_array('SELECT CURRENT_SCHEMA', $s, true) && in_array('BEGIN', $s, true) && end($s) === 'COMMIT'
          && array_search('BEGIN', $s) < array_search($create, $s) && array_search($create, $s) < array_search($ins, $s),
          'under autocommit the load runs CREATE TABLE and the INSERT in its own transaction: ' . json_encode(array_map(fn($q) => substr($q, 0, 20), $s)));
    $want = "1|1.5|1|a|2024-02-29 13:45:01.500000|12.50|2024-02-29|08:00:00|\x01\\|\\\\\n"
          . "-9|1e-07|0|x\\\\N\\|\\\r\\\n|\\N|-0.125|\\N|\\N|\\N\n"
          . "\\N|\\N|\\N||\\N|\\N|\\N|\\N|\\\n\n";
    check($upload() === $want, 'the file: NULL is \N, the empty string is empty, \ | CR LF are escaped, the text \N is \\\\N (' . json_encode($upload()) . ')');
    check(trim((string) file_get_contents($GLOBALS['updir'] . '/modes')) === '700 600', 'the server saw the directory with mode 0700 and the file with mode 0600');
    check(!file_exists($work), 'the work directory is deleted after the load');
    check($r->getInserted() === 3 && $r->getSent() === 3 && $r->getRejected() === 0 && $r->isCreated()
          && $r->getTable() === '"ADMIN"."ICX_PHP_B2_NEW"' && $r->getBadRows() === [], 'the result: inserted from the tag, created');

    /* ---- names ---- */
    $m = $mark();
    $nz->loadRows('"Mixed"', [['k' => 1]], null, 'admin');
    $s = $since($m);
    check(str_contains($s[0], "schema = 'ADMIN' AND name = 'Mixed'") && str_contains($insertOf($s), 'INSERT INTO "ADMIN"."Mixed" ("K")'),
          'a quoted table name keeps its case; a plain schema and a mapping key fold');
    foreach ([fn() => $nz->loadRows('sales.orders', [[1]], ['a']), fn() => $nz->loadRows('t', [[1]], ['a'], 'x.y'),
              fn() => $nz->loadRows('t', [['a.b' => 1]]), fn() => $nz->loadRows('t', [[1, 2]], ['a', ' A ']),
              fn() => $nz->loadRows('t', [['a' => 1, 'A' => 2]]), fn() => $nz->loadRows('t', [[1]], ['a"b']),
              fn() => $nz->loadRows('t', [[1]], ['""']), fn() => $nz->loadRows('t', [[1, 2]], ['a', 'a'])] as $i => $f) {
        $m = $mark();
        $e = thrown($f);
        check($e instanceof InvalidArgumentException && $since($m) === [], "a refused name (case $i) throws before any statement: " . ($e ? $e->getMessage() : 'no error'));
    }
    $m = $mark();
    $nz->loadRows('t2', [[1, 2]], [' id ', '"a.b"']);
    check(str_contains($insertOf($since($m)), '("ID", "a.b")'), 'NAME TRIM: " id " is ID; a quoted "a.b" loads');

    /* ---- an existing table: its types decide; LATIN9 and UTF-8 ---- */
    $m = $mark();
    $r = $nz->loadRows('exist', [[1, "\u{20AC}\u{160}x", "\u{20AC}\u{160}\u{4E2D}"]], [['id', 'BIGINT'], 'v', 'n']);
    $s = $since($m);
    check(!in_array(true, array_map(fn($q) => str_starts_with($q, 'CREATE'), $s), true)
          && str_contains($insertOf($s), '("ID" INTEGER, "V" CHARACTER VARYING(20), "N" NATIONAL CHARACTER VARYING(20))'),
          'an existing table is not created, and its types win over a given type');
    check($upload() === "1|\xA4\xA6x|\u{20AC}\u{160}\u{4E2D}\n" && !$r->isCreated(), 'VARCHAR takes LATIN9 bytes, NVARCHAR takes UTF-8 bytes');
    $m = $mark();
    $e = thrown(fn() => $nz->loadRows('exist', [[1, 'ok', 'ok'], [2, "\u{141}SECRET", 'x']]));
    check($e instanceof SmartWireLoadException && str_contains($e->getMessage(), 'row 2, column V') && str_contains($e->getMessage(), 'LATIN9')
          && !str_contains($e->getMessage(), 'SECRET') && $insertOf($since($m)) === '' && !in_array('BEGIN', $since($m), true),
          'a character that LATIN9 cannot hold names the row and the column, not the value; nothing is sent');
    check($e instanceof SmartWireLoadException && str_contains($e->getMessage(), 'U+0141 at character 1'),
          'the LATIN9 error names the character as U+XXXX and its position (' . ($e ? $e->getMessage() : 'no error') . ')');
    foreach ([[1, "a\0b", 'x'], [1, "\xff", 'x']] as $row) {
        $m = $mark();
        $e = thrown(fn() => $nz->loadRows('exist', [$row]));
        check($e instanceof SmartWireLoadException && $insertOf($since($m)) === '', 'a NUL or a text that is not UTF-8 is refused before the INSERT');
    }
    // A refused value names the code point and the character position, no other part of the value.
    $e = thrown(fn() => $nz->loadRows('exist', [[1, "SECRET\u{E9}\0", 'x']]));
    check($e instanceof SmartWireLoadException && str_contains($e->getMessage(), 'U+0000 at character 8') && !str_contains($e->getMessage(), 'SECRET'),
          'a refused character names U+0000 and its position (' . ($e ? $e->getMessage() : 'no error') . ')');
    $e = thrown(fn() => $nz->loadRows('exist', [["12\u{E9}", 'x', 'y']]));
    check($e instanceof SmartWireLoadException && str_contains($e->getMessage(), 'U+00E9 at character 3') && !str_contains($e->getMessage(), '12'),
          'a character that is not ASCII in an ASCII column names U+00E9 and its position (' . ($e ? $e->getMessage() : 'no error') . ')');
    $e = thrown(fn() => $nz->loadRows('bin', [[SmartWireValue::bytes("a\0b")]]));
    check($e instanceof SmartWireLoadException && str_contains($e->getMessage(), '0x00'), 'the byte 0x00 is refused (the server refuses it)');
    $e = thrown(fn() => $nz->loadRows('bin', [['text']]));
    check($e instanceof SmartWireLoadException && str_contains($e->getMessage(), 'takes bytes'), 'text into VARBINARY is refused');
    $m = $mark();
    $nz->loadRows('nums', [[1.0, 1e-07, 1e-07]]);
    check($upload() === "1|0.0000001|1e-07\n", 'a float is positional for NUMERIC and shortest for REAL and DOUBLE');
    foreach ([INF, 'Infinity', '-inf'] as $v) {
        $e = thrown(fn() => $nz->loadRows('nums', [[$v, 1, 1]]));
        check($e instanceof SmartWireLoadException && str_contains($e->getMessage(), 'stores 0.0'), 'value_refusals: ' . json_encode((string) $v) . ' into REAL is refused on the client');
    }
    $e = thrown(fn() => $nz->loadRows('nums', [[1, INF, 1]]));
    check($e instanceof SmartWireLoadException && str_contains($e->getMessage(), 'NUMERIC'), 'infinity into NUMERIC is refused');
    $e = thrown(fn() => $nz->loadRows('exist', [[1, 'a', new DateTimeImmutable('2024-01-01', new DateTimeZone('Europe/Berlin'))]]));
    check($e instanceof SmartWireLoadException && str_contains($e->getMessage(), 'UTC'), 'a DateTime that is not in UTC is refused');

    /* ---- refusals before any statement ---- */
    foreach ([fn() => $nz->loadRows('exist', [[1, 'a']]), fn() => $nz->loadRows('exist', [['id' => 1, 'v' => 'a', 'n' => 'b'], ['id' => 1, 'v' => 'a', 'n' => 'b', 'x' => 1]]),
              fn() => $nz->loadRows('exist', [[1, 'a', 'b']], null, null, 'sometimes'), fn() => $nz->loadRows('exist', [[1, 'a', 'b']], null, null, 'never', -1),
              fn() => $nz->loadRows('exist', [[1, 'a', [1]]]), fn() => $nz->loadRows('exist', [[1, 'a', 'b']], [['id', 'INT; DROP TABLE X']])] as $i => $f) {
        $m = $mark();
        $e = thrown($f);
        check($e instanceof InvalidArgumentException && $insertOf($since($m)) === '' && !in_array('BEGIN', $since($m), true),
              "a wrong argument (case $i) throws, and no INSERT and no BEGIN is sent: " . ($e ? $e->getMessage() : 'no error'));
    }
    $m = $mark();
    $e = thrown(fn() => $nz->loadRows('a view', [[1]], ['x']));
    check($e instanceof InvalidArgumentException && str_contains($e->getMessage(), 'VIEW') && $insertOf($since($m)) === '', 'a view is not a load target');
    $m = $mark();
    $e = thrown(fn() => $nz->loadRows('gone', [[1]], ['x'], null, 'never'));
    check($e instanceof SmartWireException && $e->getSqlState() === '42704' && !in_array(true, array_map(fn($q) => str_starts_with($q, 'CREATE'), $since($m)), true),
          "create 'never' and a missing table: 42704, no CREATE");
    $m = $mark();
    $e = thrown(fn() => $nz->loadRows('new_empty', [], ['x']));
    check($e instanceof InvalidArgumentException && str_contains($e->getMessage(), 'has no row') && $since($m) === ['SELECT CURRENT_SCHEMA', $since($m)[1] ?? ''],
          'an empty load into a new table with an untyped column is an error, before CREATE');
    $m = $mark();
    $r = $nz->loadRows('new_empty', [], [['x', 'INTEGER']]);
    check($r->getSent() === 0 && $r->getInserted() === 0 && $r->isCreated() && $insertOf($since($m)) === '', 'an empty load with given types creates the table and sends no INSERT');
    $e = thrown(fn() => $nz->loadRows('new_mix', [[1], ['a']], ['x']));
    check($e instanceof InvalidArgumentException && str_contains($e->getMessage(), 'integer and text'), 'loadRows(): a kind conflict in a new column is an error');
    $m = $mark();
    $nz->loadRows('new_merge', [[1, 1], [SmartWireValue::decimal('2.5'), 2.5]], ['a', 'b']);
    check(str_contains((string) array_values(array_filter($since($m), fn($q) => str_starts_with($q, 'CREATE')))[0], '"A" NUMERIC(2,1), "B" DOUBLE PRECISION'),
          'kind_merge: integer + decimal is decimal, integer + float is float');
    $m = $mark();
    $nz->loadRows('new_big', [[SmartWireValue::decimal('123456789012345678901234567890')], [PHP_INT_MIN]], ['a']);
    check(str_contains((string) array_values(array_filter($since($m), fn($q) => str_starts_with($q, 'CREATE')))[0], '"A" NUMERIC(30,0)'),
          'an integer beyond BIGINT gives NUMERIC(p,0)');
    // TYPE-RULE MESSAGE: no min_value or max_value (field values) in the error.
    $big = str_repeat('9', 40);
    file_put_contents("$tmp/big.csv", "a\n$big\n");
    $m = $mark();
    $e = thrown(fn() => $nz->loadCsv('new_huge', "$tmp/big.csv"));
    check($e instanceof SmartWireException && str_contains($e->getMessage(), 'no type rule fits') && str_contains($e->getMessage(), 'precision=40')
          && str_contains($e->getMessage(), 'failed limit') && !str_contains($e->getMessage(), '99999') && !str_contains($e->getMessage(), 'min_value=')
          && !str_contains($e->getMessage(), 'max_value='),
          'a 40-digit integer: the error names the precision and the failed limit, never the value (' . ($e ? get_class($e) . ': ' . $e->getMessage() : 'no error') . ')');
    check(array_filter($since($m), fn($q) => str_starts_with($q, 'CREATE') || str_contains($q, 'EXTERNAL')) === [], 'the type rule error sends no CREATE and no INSERT');

    /* ---- bad rows: max_errors, the error code rule, privacy ---- */
    file_put_contents($errLog, '');
    $r = $nz->loadRows('bad1', [[1, '2024-01-01'], [2, '2024-13-45'], [3, '2024-01-03']], null, null, 'if_missing', 1);
    $b = $r->getBadRows();
    check($r->getInserted() === 2 && $r->getRejected() === 1 && count($b) === 1 && $b[0]['row'] === 2 && $b[0]['column'] === 'D'
          && $b[0]['type'] === 'DATE' && str_contains($b[0]['reason'], '2024-13-45'), 'max_errors 1: one bad row is counted and named, with the full reason in getBadRows()');
    $w = (string) file_get_contents($errLog);
    check(str_contains($w, '1 rows rejected') && str_contains($w, '1 bad row refused by the server: row 2 (column D, DATE)')
          && !str_contains($w, '2024-13-45') && !str_contains($w, 'month greater'),
          'LOG PRIVACY: the WARNING names the count, the row, the column and the type, no part of the reason');
    // SERVER REASON CLASS: 'Bad numeric value Smith in column 3'.
    file_put_contents($errLog, '');
    $r = $nz->loadRows('newsmith1', [[1, 'a'], [2, 'b'], [3, 'c']], ['id', 'v'], null, 'if_missing', 1);
    $w = (string) file_get_contents($errLog);
    check($r->getRejected() === 1 && str_contains($r->getBadRows()[0]['reason'], 'Smith') && str_contains($w, 'refused by the server')
          && !str_contains($w, 'Smith') && !str_contains($w, 'Bad numeric'),
          'the WARNING holds no part of the reason "Bad numeric value Smith in column 3"; getBadRows() keeps it (' . trim($w) . ')');
    $e = thrown(fn() => $nz->loadRows('newsmithall', [[1, 'a'], [2, 'b']], ['id', 'v']));
    check($e instanceof SmartWireBadRowsException && $e->getSqlState() === '22000' && str_contains($e->getBadRows()[0]['reason'], 'Smith')
          && !str_contains($e->getMessage(), 'Smith') && !str_contains($e->getMessage(), 'Bad numeric') && str_contains($e->getMessage(), 'refused by the server'),
          'the exception holds no part of the reason, and keeps SQLSTATE 22000 (' . ($e ? $e->getMessage() : 'no error') . ')');
    $m = $mark();
    $e = thrown(fn() => $nz->loadRows('badall', [[1, '2024-01-01'], [2, '2024-13-45']]));
    check($e instanceof SmartWireBadRowsException && $e->getSqlState() === '22000' && count($e->getBadRows()) === 1 && $e->getRowsSent() === 2
          && !str_contains($e->getMessage(), '2024-13-45') && str_contains($e->getMessage(), 'rolled back') && end($since($m)) === 'ROLLBACK',
          'max_errors 0: one bad row fails the load (22000), the message has no value, the load rolls back: ' . ($e ? $e->getMessage() : 'none'));
    $e = thrown(fn() => $nz->loadRows('err57014', [[1, '2024-01-01'], [2, '2024-13-45']], null, null, 'if_missing', 5));
    check($e instanceof SmartWireLoadException && !($e instanceof SmartWireBadRowsException) && $e->getSqlState() === '57014'
          && count($e->getBadRows()) === 1, 'ERROR CODE: one logged bad row, max_errors 5, a server error 57014: the caller sees 57014 (' . ($e ? $e->getSqlState() : '-') . ')');
    $m = $mark();
    $e = thrown(fn() => $nz->loadRows('over', [[1]]));
    check($e instanceof SmartWireLoadException && str_contains($e->getMessage(), 'inserted 6 rows, but 1 were sent') && end($since($m)) === 'ROLLBACK',
          'inserted > sent is an error, and the load rolls back');
    $e = thrown(fn() => $nz->loadRows('short', [[1], [2]], null, null, 'if_missing', 1));
    check($e instanceof SmartWireBadRowsException && str_contains($e->getMessage(), 'inserted 0 of 2'), 'sent - inserted > max_errors with no server error is still an error (no row dropped in silence)');
    $e = thrown(fn() => $nz->loadRows('badtag', [[1]]));
    check($e instanceof SmartWireLoadException && str_contains($e->getMessage(), 'command tag'), 'a tag that is not INSERT 0 <n> is an error');
    $m = $mark();
    $nz->loadRows('exist', [[1, 'a', 'b']], null, null, 'never', 3);
    check(str_contains($insertOf($since($m)), 'MAXERRORS 4 '), 'max_errors 3 sends MAXERRORS 4');

    /* ---- transactions ---- */
    $nz->beginTransaction();
    $m = $mark();
    $nz->loadRows('in_tx', [[1]], ['a']);
    $s = $since($m);
    check(!in_array('BEGIN', $s, true) && !in_array('COMMIT', $s, true), 'in the caller\'s transaction the load sends no BEGIN and no COMMIT');
    $nz->rollBack();
    $nz->beginTransaction();
    $m = $mark();
    $e = thrown(fn() => $nz->loadRows('over', [[1]]));
    check($e instanceof SmartWireLoadException && str_contains($e->getMessage(), 'call rollBack()') && !in_array('ROLLBACK', $since($m), true),
          'a failure in the caller\'s transaction names rollBack() and does not roll back by itself');
    // The server inserted the rows of the failed load (OVER answers more
    // rows than sent). They must never be committed.
    check($nz->transactionStatus() === SmartWire::TX_FAILED, 'a failed load marks the caller\'s transaction failed');
    $m = $mark();
    foreach (['SELECT 1', 'COMMIT', 'END', "/* x */ commit", 'INSERT INTO T VALUES (1); ROLLBACK'] as $q) {
        $e = thrown(fn() => $nz->query($q));
        check($e instanceof SmartWireException && $e->getSqlState() === '25P02', 'after the failed load the text ' . json_encode($q) . ' is refused (25P02)');
    }
    $e = thrown(fn() => $nz->prepare('COMMIT'));
    check($e instanceof SmartWireException && $e->getSqlState() === '25P02', 'after the failed load prepare("COMMIT") is refused');
    check($since($m) === [], 'nothing was sent for the refused texts');
    $e = thrown(fn() => $nz->commit());
    $s = $since($m);
    check($e instanceof SmartWireException && $e->getSqlState() === '40000' && $s === ['ROLLBACK'],
          'commit() after the failed load sends ROLLBACK, not COMMIT, and throws 40000 (' . json_encode($s) . ')');
    check($nz->transactionStatus() === SmartWire::TX_IDLE && $nz->queryResult('SELECT 2')->getTag() === 'SELECT', 'after it no transaction is open and the connection works');
    // ROLLBACK in the SQL text ends the failed transaction too.
    $nz->beginTransaction();
    thrown(fn() => $nz->loadRows('short', [[1], [2]]));
    $m = $mark();
    check($nz->transactionStatus() === SmartWire::TX_FAILED, 'rows dropped with no error mark the caller\'s transaction failed');
    $nz->execute('ROLLBACK');
    check($since($m) === ['ROLLBACK'] && $nz->transactionStatus() === SmartWire::TX_IDLE, 'ROLLBACK in the SQL text runs and ends the failed transaction');
    // The mark ends with its transaction: ROLLBACK in the text, then a new
    // transaction at once (no state read between them).
    $nz->beginTransaction();
    thrown(fn() => $nz->loadRows('over', [[1]]));
    $nz->execute('ROLLBACK');
    $nz->beginTransaction();
    $e = thrown(fn() => $nz->loadRows('in_tx', [[1]], ['a']));
    check($e === null && $nz->transactionStatus() === SmartWire::TX_ACTIVE,
          'a new transaction after ROLLBACK in the text is not failed; a good load leaves it active' . ($e ? ' (' . $e->getMessage() . ')' : ''));
    // A block that catches the load error: the end of transaction() rolls back.
    $nz->rollBack();
    $m = $mark();
    $e = thrown(fn() => $nz->transaction(function (SmartWire $c) {
        try {
            $c->loadRows('over', [[1]]);
        } catch (SmartWireLoadException $ignored) {
        }
    }));
    $s = $since($m);
    check($e instanceof SmartWireException && $e->getSqlState() === '40000' && !in_array('COMMIT', $s, true) && end($s) === 'ROLLBACK',
          'transaction(): a caught load error still rolls the block back and throws 40000 (' . json_encode($s) . ')');
    $nz->beginTransaction();
    $nz->rollBack();
    $nz->beginTransaction();
    $m = $mark();
    $e = thrown(fn() => $nz->loadRows('newover', [[1]], ['a']));
    $s = $since($m);
    check($e instanceof SmartWireLoadException && end($s) === 'DROP TABLE "ADMIN"."NEWOVER"' && !in_array('ROLLBACK', $s, true),
          'a table that the load created in a healthy caller transaction is dropped after a failed load: ' . json_encode(end($s)));
    $nz->rollBack();
    $nz->beginTransaction();
    file_put_contents($errLog, '');
    $m = $mark();
    $e = thrown(fn() => $nz->loadRows('newbad', [[1]], ['a']));
    $s = $since($m);
    check($e instanceof SmartWireBadRowsException && !in_array(true, array_map(fn($q) => str_starts_with($q, 'DROP'), $s), true)
          && str_contains((string) file_get_contents($errLog), 'rollBack() removes the table'),
          'in an aborted caller transaction no DROP is sent; a WARNING says that rollBack() removes the table');
    $nz->rollBack();
    $m = $mark();
    $res = $nz->transaction(fn(SmartWire $c) => $c->loadRows('in_block', [[1]], ['a']));
    $s = $since($m);
    check($res->getInserted() === 1 && $s[0] === 'BEGIN' && end($s) === 'COMMIT' && count(array_keys($s, 'BEGIN')) === 1,
          'inside transaction() the load joins the block: one BEGIN, the COMMIT of the block');

    /* ---- the cancel cleanup rule ---- */
    $m = $mark();
    $nz->setQueryTimeout(400);
    $e = thrown(fn() => $nz->loadRows('slow', [[1]]));
    $nz->setQueryTimeout(0);
    $s = $since($m);
    $work = $workOf($insertOf($s));
    check($e instanceof SmartWireLoadException && $e->getSqlState() === '57014', 'a timeout during the INSERT throws 57014 (' . ($e ? $e->getMessage() : 'none') . ')');
    check($work !== '.' && !file_exists($work), 'the work directory is deleted after the drain');
    check(in_array('CANCEL ok', fake_lines($log), true) && end($s) === 'ROLLBACK', 'the timeout sent a cancel, and the load rolled back');
    check($nz->query('SELECT 1') === [], 'the connection stays usable after the cancel');

    /* ---- loadCsv ---- */
    file_put_contents("$tmp/in.csv", "id,amount,ratio,stamp,day,clock,code,note\r\n"
        . "1,2.50,1e3,2024-01-02 03:04:05,2024-01-02,03:04:05,00123,\"a, \"\"b\"\"\"\r\n"
        . "\r\n"
        . "2,-0.5,2,2024-12-31 23:59:59.123456,2024-02-30,23:59:59,7,\"two\nlines\"\r\n"
        . "3,,,,,,,\"\"\r\n");
    $m = $mark();
    $r = $nz->loadCsv('icx_php_b2_csv', "$tmp/in.csv");
    $create = (string) (array_values(array_filter($since($m), fn($q) => str_starts_with($q, 'CREATE')))[0] ?? '');
    check(str_contains($create, '("ID" BIGINT, "AMOUNT" NUMERIC(3,2), "RATIO" DOUBLE PRECISION, "STAMP" TIMESTAMP, "DAY" NVARCHAR(10), "CLOCK" TIME, "CODE" NVARCHAR(5), "NOTE" NVARCHAR(9))'),
          'loadCsv(): text_rules read every value; 00123 and the date 2024-02-30 stay text; the types fit every row (' . $create . ')');
    check($upload() === "1|2.50|1e3|2024-01-02 03:04:05|2024-01-02|03:04:05|00123|a, \"b\"\n"
          . "2|-0.5|2|2024-12-31 23:59:59.123456|2024-02-30|23:59:59|7|two\\\nlines\n"
          . "3|\\N|\\N|\\N|\\N|\\N|\\N|\n", 'loadCsv(): the values go as their CSV text; an unquoted empty field is NULL, "" is empty');
    check($r->getInserted() === 3, 'loadCsv(): 3 rows');
    file_put_contents("$tmp/bad.csv", "id,d\n1,2024-01-01\n\n\"2\",2024-13-45\n3,2024-01-03\n");
    $r = $nz->loadCsv('bad1', "$tmp/bad.csv", true, ',', '"', null, null, 'never', 1);
    check($r->getBadRows()[0]['row'] === 2 && $r->getBadRows()[0]['line'] === 4, 'loadCsv(): a bad row names its CSV line (after a skipped empty line)');
    file_put_contents("$tmp/dup.csv", "a, A\n1,2\n");
    $m = $mark();
    $e = thrown(fn() => $nz->loadCsv('t', "$tmp/dup.csv"));
    check($e instanceof InvalidArgumentException && str_contains($e->getMessage(), 'same name') && $since($m) === [], 'loadCsv(): the header a, A is refused before any statement');
    file_put_contents("$tmp/dot.csv", "a.b\n1\n");
    $e = thrown(fn() => $nz->loadCsv('t', "$tmp/dot.csv"));
    check($e instanceof InvalidArgumentException && str_contains($e->getMessage(), "'.'"), 'loadCsv(): a dotted header name is refused');
    file_put_contents("$tmp/ragged.csv", "a,b\n1\n");
    $e = thrown(fn() => $nz->loadCsv('t', "$tmp/ragged.csv"));
    check($e instanceof InvalidArgumentException && str_contains($e->getMessage(), 'line 2 has 1 fields'), 'loadCsv(): a record with too few fields names its line');
    file_put_contents("$tmp/noh.csv", "5,x\n");
    $m = $mark();
    $nz->loadCsv('exist', "$tmp/noh.csv", false, ',', '"', ['id', 'v']);
    check(str_contains($insertOf($since($m)), '("ID", "V")') && $upload() === "5|x\n", 'loadCsv(): header false with columns');
    foreach ([fn() => $nz->loadCsv('t', "$tmp/in.csv", true, ',,'), fn() => $nz->loadCsv('t', "$tmp/in.csv", true, "\n"),
              fn() => $nz->loadCsv('t', "$tmp/in.csv", true, ',', ',')] as $f) {
        check(thrown($f) instanceof InvalidArgumentException, 'loadCsv(): a wrong delimiter or quote is refused');
    }
    $e = thrown(fn() => $nz->loadCsv('t', "$tmp/missing.csv"));
    check($e instanceof SmartWireException && str_contains($e->getMessage(), 'cannot open'), 'loadCsv(): a missing file is an error');
    $nz->close();

    /* ---- local_data_dir: the work directory is inside it ---- */
    $root = "$tmp/ldd";
    @mkdir($root, 0700);
    $nz2 = SmartWire::connect('127.0.0.1', 'DB', 'u', 'pw', $port, 0, $lib, $root);
    $m = $mark();
    $nz2->loadRows('exist', [[1, 'a', 'b']]);
    $work = $workOf($insertOf($since($m)));
    check(str_starts_with($work, realpath($root) . '/smartwire-load-') && !file_exists($work) && scandir($root) === ['.', '..'],
          'with local_data_dir the work directory is inside realpath(local_data_dir), and it is deleted');
    $nz2->close();
} finally {
    fake_stop($pid, $log);
    exec('rm -rf ' . escapeshellarg($tmp));
}
fake_done();
