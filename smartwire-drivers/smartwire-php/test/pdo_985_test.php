<?php
/*
 * (#985) Offline test of the PDO-compatible classes SmartWirePDO,
 * SmartWirePDOStatement and SmartWirePDOException. SmartWirePDO extends
 * \PDO, so code that type-hints \PDO (frameworks, Doctrine DBAL's PDO
 * connection wrapper) accepts it. The test covers the DSN, named and
 * positional placeholders (with the C lexer rules: literals, comments, ::),
 * every fetch mode, typed values, the error modes, transactions, quote(),
 * unbuffered statements and rowsets.
 * Needs ext-pdo, ext-ffi and ext-pcntl.
 * Run: php -d ffi.enable=1 smartwire-php/test/pdo_985_test.php
 */
require_once __DIR__ . '/fake_nps_985.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWirePDO;
use SmartAssociates\SmartWire\SmartWirePDOException;
use SmartAssociates\SmartWire\SmartWirePDOStatement;

if (!class_exists(PDO::class)) {
    fwrite(STDERR, "FAIL: ext-pdo is required for this test\n");
    exit(1);
}
$lib = fake_lib();
check(class_exists(SmartWirePDO::class) && is_subclass_of(SmartWirePDO::class, PDO::class),
      'SmartWirePDO exists and extends PDO');

$rowsCols = [['ID', 23], ['NAME', 1043], ['OK', 16], ['AMT', 1700], ['D', 1082], ['F', 701]];
$rows = [['1', 'ann', 'true', '1.50', '2026-12-11', '0.5'],
         ['2', 'bob', 'false', '-2.00', '2026-12-12', '2'],
         ['2', 'cid', 'true', '0.00', '2026-12-13', '-1']];
[$port, $pid, $log] = fake_start(function (string $sql) use ($rowsCols, $rows) {
    switch ($sql) {
        case 'BEGIN': case 'COMMIT': case 'ROLLBACK': return fr_cmd($sql);
        case 'SELECT * FROM I985_T': return fr_select($rowsCols, $rows);
        case 'SELECT 1/0': return fr_err('Divide by 0');
        case 'INSERT INTO I985_T VALUES (1)': return fr_cmd('INSERT 0 1');
        case 'SELECT 1 AS A, 2 AS A': return fr_select([['A', 23], ['A', 23]], [['1', '2']]);
        case 'SELECT VERSION()': return fr_select([['VERSION', 1043]], [['Release 11.2.1.0 [Build 1]']]);
        case 'SELECT 1 AS X; SELECT 2 AS Y':
            return fr_rows([['X', 23]], [['1']]) . fr_s('C', 'SELECT')
                 . fr_rows([['Y', 23]], [['2']], false) . fr_s('C', 'SELECT') . fr_z();
        case "SELECT '' AS E, NULL AS N": return fr_select([['E', 1043], ['N', 1043]], [['', null]]);
    }
    if (str_starts_with($sql, 'SELECT ') && str_contains($sql, ' AS P')) {
        return fr_select([['P', 1043]], [['p']]);
    }
    return fr_z();
});

function thrown(callable $f): ?Throwable
{
    try { $f(); } catch (Throwable $e) { return $e; }
    return null;
}
function last_sql(string $log): string
{
    $s = fake_sql($log);
    return (string) end($s);
}

$dsn = "smartwire:host=127.0.0.1;port=$port;dbname=DB";
$opt = [SmartWirePDO::ATTR_LIB_PATH => $lib];
try {
    /* ---- DSN and connect ---- */
    $pdo = new SmartWirePDO($dsn, 'u985', 'pw', $opt + [PDO::ATTR_EMULATE_PREPARES => false,
                                                        PDO::ATTR_STRINGIFY_FETCHES => false]);
    check($pdo instanceof PDO, 'a SmartWirePDO is a PDO');
    check($pdo->getAttribute(PDO::ATTR_DRIVER_NAME) === 'smartwire', 'ATTR_DRIVER_NAME is smartwire');
    check($pdo->getAttribute(PDO::ATTR_ERRMODE) === PDO::ERRMODE_EXCEPTION, 'the default error mode is ERRMODE_EXCEPTION');
    check($pdo->getAttribute(PDO::ATTR_CLIENT_VERSION) === SmartWire::libraryVersion(), 'ATTR_CLIENT_VERSION is the library version');
    check($pdo->getAttribute(PDO::ATTR_SERVER_VERSION) === 'Release 11.2.1.0 [Build 1]', 'ATTR_SERVER_VERSION reads VERSION()');
    check($pdo->getSmartWire() instanceof SmartWire, 'getSmartWire() gives the native connection');
    foreach (['mysql:host=x' => 'smartwire:', "smartwire:host=127.0.0.1;port=$port;dbname=DB;colour=red" => 'colour',
              "smartwire:host=127.0.0.1;port=1;dbname=DB" => 'SQLSTATE[08001]',
              // (#985 review) a DSN must never load a native library
              "smartwire:host=127.0.0.1;port=$port;dbname=DB;lib=/tmp/evil.so" => "DSN key 'lib' is not allowed",
              "smartwire:host=127.0.0.1;port=$port;dbname=DB;LIB=/tmp/evil.so" => "DSN key 'lib' is not allowed",
              // a key given twice: neither value wins in silence
              "smartwire:host=127.0.0.1;port=$port;dbname=DB;host=other" => "DSN key 'host' is given twice",
              "smartwire:host=127.0.0.1;port=$port;dbname=DB;database=OTHER" => "DSN key 'dbname' is given twice"]
             as $bad => $needle) {
        $e = thrown(fn() => new SmartWirePDO($bad, 'u', 'p', $opt));
        check($e instanceof PDOException && str_contains($e->getMessage(), $needle),
              "bad DSN or refused connect throws PDOException ($needle: " . ($e ? $e->getMessage() : 'none') . ')');
    }
    $e = thrown(fn() => new SmartWirePDO($dsn, 'u', 'p', $opt + [PDO::ATTR_PERSISTENT => true]));
    check($e instanceof PDOException && $e->getCode() === 'IM001', 'ATTR_PERSISTENT is refused with IM001');

    /* ---- placeholders ---- */
    $st = $pdo->prepare('SELECT :a AS P, :b AS B, :a AS C');
    check($st instanceof SmartWirePDOStatement && $st instanceof PDOStatement, 'prepare() gives a PDOStatement');
    $st->bindValue(':a', "O'B");
    $st->bindValue('b', null, PDO::PARAM_NULL);
    $st->execute();
    check(last_sql($log) === "SELECT 'O''B' AS P, NULL AS B, 'O''B' AS C", 'named placeholders bind, a name used twice ('
          . last_sql($log) . ')');
    $pdo->prepare("SELECT '1'::INT4 AS P WHERE 1 = :one")->execute(['one' => 1]);
    check(last_sql($log) === "SELECT '1'::INT4 AS P WHERE 1 = '1'", ':: is a cast, not a placeholder (' . last_sql($log) . ')');
    $pdo->prepare("SELECT ':x' AS P, \":y\" -- :c\n, /* :d */ :z AS Z")->execute([':z' => 'v']);
    // The fake log writes a newline as the two characters \n.
    check(last_sql($log) === "SELECT ':x' AS P, \":y\" -- :c\\n, /* :d */ 'v' AS Z",
          'names in literals, identifiers and comments are not placeholders');
    $st = $pdo->prepare('SELECT ? AS P, ? AS Q');
    $st->bindValue(2, 5, PDO::PARAM_INT);
    $st->bindValue(1, true, PDO::PARAM_BOOL);
    $st->execute();
    check(last_sql($log) === "SELECT '1' AS P, '5' AS Q", 'positional bindValue() by 1-based number');
    $v = 'first';
    $st = $pdo->prepare('SELECT :v AS P');
    $st->bindParam(':v', $v);
    $v = 'second';
    $st->execute();
    check(last_sql($log) === "SELECT 'second' AS P", 'bindParam() reads the variable at execute()');

    $n = count(fake_sql($log));
    $e = thrown(fn() => $pdo->prepare('SELECT :a AS P, ? AS Q'));
    check($e instanceof PDOException && $e->getCode() === 'HY093', 'mixed named and ? placeholders throw HY093');
    $e = thrown(fn() => $pdo->prepare('SELECT :a AS P, :b AS Q')->execute(['a' => 1]));
    check($e instanceof PDOException && $e->getCode() === 'HY093', 'a missing named value throws HY093');
    $e = thrown(fn() => $pdo->prepare('SELECT :a AS P')->execute(['a' => 1, 'zz' => 2]));
    check($e instanceof PDOException && $e->getCode() === 'HY093', 'an extra named value throws HY093');
    $e = thrown(fn() => $pdo->prepare('SELECT ? AS P')->execute([1, 2]));
    check($e instanceof PDOException && $e->getCode() === 'HY093', 'too many positional values throw HY093');
    check(count(fake_sql($log)) === $n, 'the refused statements sent nothing');

    /* ---- fetch modes and typed values ---- */
    $st = $pdo->query('SELECT * FROM I985_T');
    $r = $st->fetch(PDO::FETCH_ASSOC);
    check($r === ['ID' => 1, 'NAME' => 'ann', 'OK' => true, 'AMT' => '1.50', 'D' => '2026-12-11', 'F' => 0.5],
          'FETCH_ASSOC gives int, bool and float; NUMERIC and DATE stay strings (' . json_encode($r) . ')');
    check($st->fetch(PDO::FETCH_NUM) === [2, 'bob', false, '-2.00', '2026-12-12', 2.0], 'FETCH_NUM');
    $b = $st->fetch(PDO::FETCH_BOTH);
    check($b['NAME'] === 'cid' && $b[1] === 'cid' && count($b) === 12, 'FETCH_BOTH');
    check($st->fetch() === false, 'fetch() after the last row gives false');
    check($st->rowCount() === 3 && $st->columnCount() === 6, 'rowCount() and columnCount() of a SELECT');
    $meta = $st->getColumnMeta(0);
    check($meta['name'] === 'ID' && $meta['native_type'] === 'INT4' && $meta['pdo_type'] === PDO::PARAM_INT
          && $meta['smartwire:oid'] === 23, 'getColumnMeta()');

    $all = $pdo->query('SELECT * FROM I985_T')->fetchAll(PDO::FETCH_OBJ);
    check(count($all) === 3 && $all[0] instanceof stdClass && $all[2]->NAME === 'cid', 'fetchAll(FETCH_OBJ)');
    check($pdo->query('SELECT * FROM I985_T')->fetchAll(PDO::FETCH_COLUMN, 1) === ['ann', 'bob', 'cid'], 'fetchAll(FETCH_COLUMN, 1)');
    $e = thrown(fn() => $pdo->query('SELECT * FROM I985_T')->fetchAll(PDO::FETCH_KEY_PAIR));
    check($e instanceof PDOException, 'FETCH_KEY_PAIR needs exactly 2 columns');
    $g = $pdo->query('SELECT * FROM I985_T')->fetchAll(PDO::FETCH_GROUP | PDO::FETCH_ASSOC);
    check(array_keys($g) === [1, 2] && count($g[2]) === 2 && $g[2][1]['NAME'] === 'cid' && !isset($g[2][1]['ID']),
          'FETCH_GROUP groups by the first column');
    $u = $pdo->query('SELECT * FROM I985_T')->fetchAll(PDO::FETCH_UNIQUE | PDO::FETCH_NUM);
    check(array_keys($u) === [1, 2] && $u[2][0] === 'cid', 'FETCH_UNIQUE keeps the last row per key');
    $f = $pdo->query('SELECT * FROM I985_T')->fetchAll(PDO::FETCH_FUNC, fn($id, $name) => "$id:$name");
    check($f === ['1:ann', '2:bob', '2:cid'], 'fetchAll(FETCH_FUNC)');
    $c = $pdo->query('SELECT * FROM I985_T')->fetchColumn(1);
    check($c === 'ann', 'fetchColumn(1)');

    $cls = new class {
        public $ID; public $NAME; public $OK; public $AMT; public $D; public $F; public $seenInCtor = 'unset';
        public function __construct($tag = null) { $this->seenInCtor = $this->NAME ?? 'none'; }
    };
    $o = $pdo->query('SELECT * FROM I985_T')->fetchObject(get_class($cls));
    check($o instanceof $cls && $o->NAME === 'ann' && $o->seenInCtor === 'ann', 'FETCH_CLASS sets the properties before the constructor');
    $st = $pdo->query('SELECT * FROM I985_T');
    $st->setFetchMode(PDO::FETCH_CLASS | PDO::FETCH_PROPS_LATE, get_class($cls), ['t']);
    $o = $st->fetch();
    check($o->NAME === 'ann' && $o->seenInCtor === 'none', 'FETCH_PROPS_LATE runs the constructor first');
    $into = new stdClass();
    $st = $pdo->query('SELECT * FROM I985_T');
    $st->setFetchMode(PDO::FETCH_INTO, $into);
    $st->fetch();
    check($into->NAME === 'ann', 'FETCH_INTO');
    $st = $pdo->query('SELECT * FROM I985_T');
    $st->bindColumn('NAME', $name);
    $st->bindColumn(1, $id);
    $st->fetch(PDO::FETCH_BOUND);
    check($name === 'ann' && $id === 1, 'bindColumn() and FETCH_BOUND');
    $nm = $pdo->query('SELECT 1 AS A, 2 AS A')->fetch(PDO::FETCH_NAMED);
    check($nm === ['A' => [1, 2]], 'FETCH_NAMED keeps both values of two columns with one name');
    $as = $pdo->query('SELECT 1 AS A, 2 AS A')->fetch(PDO::FETCH_ASSOC);
    check($as === ['A' => 2], 'FETCH_ASSOC: the last of two columns with one name, as PDO does');
    $it = [];
    foreach ($pdo->query('SELECT * FROM I985_T', PDO::FETCH_ASSOC) as $row) $it[] = $row['NAME'];
    check($it === ['ann', 'bob', 'cid'], 'foreach over a statement');
    $e = thrown(fn() => $pdo->query('SELECT * FROM I985_T')->fetch(PDO::FETCH_LAZY));
    check($e instanceof PDOException && $e->getCode() === 'IM001', 'FETCH_LAZY is refused with IM001');
    $e = thrown(fn() => $pdo->query('SELECT * FROM I985_T')->fetch(PDO::FETCH_ASSOC, PDO::FETCH_ORI_LAST));
    check($e instanceof PDOException && $e->getCode() === 'IM001', 'a scroll orientation is refused with IM001');

    $pdo->setAttribute(PDO::ATTR_STRINGIFY_FETCHES, true);
    check($pdo->query('SELECT * FROM I985_T')->fetch(PDO::FETCH_NUM)[0] === '1', 'ATTR_STRINGIFY_FETCHES gives strings');
    $pdo->setAttribute(PDO::ATTR_STRINGIFY_FETCHES, false);
    $pdo->setAttribute(PDO::ATTR_CASE, PDO::CASE_LOWER);
    check(array_keys($pdo->query('SELECT * FROM I985_T')->fetch(PDO::FETCH_ASSOC))[1] === 'name', 'ATTR_CASE CASE_LOWER');
    $pdo->setAttribute(PDO::ATTR_CASE, PDO::CASE_NATURAL);
    $pdo->setAttribute(PDO::ATTR_ORACLE_NULLS, PDO::NULL_EMPTY_STRING);
    check($pdo->query("SELECT '' AS E, NULL AS N")->fetch(PDO::FETCH_ASSOC) === ['E' => null, 'N' => null], 'NULL_EMPTY_STRING');
    $pdo->setAttribute(PDO::ATTR_ORACLE_NULLS, PDO::NULL_TO_STRING);
    check($pdo->query("SELECT '' AS E, NULL AS N")->fetch(PDO::FETCH_ASSOC) === ['E' => '', 'N' => ''], 'NULL_TO_STRING');
    $pdo->setAttribute(PDO::ATTR_ORACLE_NULLS, PDO::NULL_NATURAL);
    $pdo->setAttribute(PDO::ATTR_DEFAULT_FETCH_MODE, PDO::FETCH_OBJ);
    check($pdo->query('SELECT * FROM I985_T')->fetch() instanceof stdClass, 'ATTR_DEFAULT_FETCH_MODE');
    $pdo->setAttribute(PDO::ATTR_DEFAULT_FETCH_MODE, PDO::FETCH_BOTH);

    /* ---- rowsets ---- */
    $st = $pdo->query('SELECT 1 AS X; SELECT 2 AS Y');
    check($st->fetchAll(PDO::FETCH_ASSOC) === [['X' => 1]], 'the first rowset');
    check($st->nextRowset() === true && $st->fetchAll(PDO::FETCH_ASSOC) === [['Y' => 2]], 'nextRowset() gives the second');
    check($st->nextRowset() === false, 'nextRowset() after the last gives false');

    /* ---- exec, errors and error modes ---- */
    check($pdo->exec('INSERT INTO I985_T VALUES (1)') === 1, 'exec() gives the row count');
    $e = thrown(fn() => $pdo->query('SELECT 1/0'));
    check($e instanceof SmartWirePDOException && $e instanceof PDOException && $e->getCode() === '22012'
          && $e->errorInfo[0] === '22012' && str_starts_with($e->getMessage(), 'SQLSTATE[22012]: ')
          && str_contains($e->getMessage(), 'Divide by 0'), 'a server error throws PDOException with code 22012');
    check($pdo->errorCode() === '22012' && $pdo->errorInfo()[0] === '22012', 'errorCode() and errorInfo() of the connection');
    $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_SILENT);
    check($pdo->query('SELECT 1/0') === false && $pdo->errorInfo()[0] === '22012', 'ERRMODE_SILENT gives false and errorInfo()');
    $st = $pdo->prepare('SELECT 1/0');
    check($st->execute() === false && $st->errorCode() === '22012', 'ERRMODE_SILENT: statement execute() gives false');
    $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_WARNING);
    $warn = null;
    set_error_handler(function ($no, $str) use (&$warn) { $warn = $str; return true; });
    $res = $pdo->query('SELECT 1/0');
    restore_error_handler();
    check($res === false && $warn !== null && str_contains($warn, 'SQLSTATE[22012]'), 'ERRMODE_WARNING gives a warning and false');
    $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
    $pdo->query('SELECT * FROM I985_T');
    check($pdo->errorCode() === '00000', 'a successful call resets errorCode() to 00000');
    $e = thrown(fn() => $pdo->lastInsertId());
    check($e instanceof PDOException && $e->getCode() === 'IM001', 'lastInsertId() throws IM001: NPS has none');

    /* ---- transactions ---- */
    $n = count(fake_sql($log));
    $e = thrown(fn() => $pdo->rollBack());
    check($e instanceof PDOException && str_contains($e->getMessage(), 'no active transaction') && count(fake_sql($log)) === $n,
          'rollBack() with no transaction throws, as PDO does, and sends nothing');
    $e = thrown(fn() => $pdo->commit());
    check($e instanceof PDOException && count(fake_sql($log)) === $n, 'commit() with no transaction throws and sends nothing');
    check($pdo->beginTransaction() === true && $pdo->inTransaction(), 'beginTransaction()');
    $e = thrown(fn() => $pdo->beginTransaction());
    check($e instanceof PDOException && $e->getCode() === '25001', 'a nested beginTransaction() throws 25001');
    check($pdo->commit() === true && !$pdo->inTransaction(), 'commit()');
    $pdo->beginTransaction();
    check($pdo->rollBack() === true && !$pdo->inTransaction(), 'rollBack()');
    check(array_slice(fake_sql($log), $n) === ['BEGIN', 'COMMIT', 'BEGIN', 'ROLLBACK'], 'BEGIN, COMMIT, BEGIN, ROLLBACK were sent');
    check($pdo->getAttribute(PDO::ATTR_AUTOCOMMIT) === true, 'ATTR_AUTOCOMMIT is true outside a transaction');
    $e = thrown(fn() => $pdo->setAttribute(PDO::ATTR_AUTOCOMMIT, false));
    check($e instanceof PDOException && $e->getCode() === 'IM001', 'ATTR_AUTOCOMMIT false is refused: use beginTransaction()');

    /* ---- quote ---- */
    check($pdo->quote("O'B") === "'O''B'" && $pdo->quote('a\\b$1') === "'a\\b\$1'", 'quote() doubles quotes, keeps \\ and $');
    $e = thrown(fn() => $pdo->quote("a\0b"));
    check($e instanceof PDOException, 'quote() refuses a NUL byte');

    /* ---- unbuffered ---- */
    $st = $pdo->prepare('SELECT * FROM I985_T', [SmartWirePDO::ATTR_UNBUFFERED => true]);
    $st->execute();
    check($st->fetch(PDO::FETCH_NUM)[1] === 'ann', 'an unbuffered statement gives the first row');
    $e = thrown(fn() => $pdo->query('SELECT * FROM I985_T'));
    check($e instanceof PDOException && str_contains($e->getMessage(), 'a stream is open'),
          'a second statement while the unbuffered one is open throws');
    check($st->rowCount() === 1, 'rowCount() of an unbuffered SELECT is the rows read so far');
    $st->closeCursor();
    check(count($pdo->query('SELECT * FROM I985_T')->fetchAll()) === 3, 'after closeCursor() the connection takes statements');
    $pdo->setAttribute(SmartWirePDO::ATTR_UNBUFFERED, true);
    $names = [];
    foreach ($pdo->query('SELECT * FROM I985_T', PDO::FETCH_ASSOC) as $row) $names[] = $row['NAME'];
    check($names === ['ann', 'bob', 'cid'], 'ATTR_UNBUFFERED on the connection: foreach streams every row');
    $pdo->setAttribute(SmartWirePDO::ATTR_UNBUFFERED, false);

    /* ---- connect() of PHP 8.4 and the session option ---- */
    $p2 = SmartWirePDO::connect($dsn, 'u985', 'pw', $opt + [SmartWirePDO::ATTR_SESSION => ['client_user_id' => 'u985']]);
    check($p2 instanceof SmartWirePDO && last_sql($log) === "SET CLIENT_USER_ID TO 'u985'",
          'SmartWirePDO::connect() and ATTR_SESSION (' . last_sql($log) . ')');
    $p2 = null;

    /* ---- (#985 review) the password never shows in a stack trace ---- */
    ini_set('zend.exception_ignore_args', '0');
    $secret = 'Pw985-Secret-Value';
    // No closure here: print_r() of a closure frame shows its captured
    // variables, and the test itself would show the password.
    $e = null;
    try {
        new SmartWirePDO("smartwire:host=127.0.0.1;port=1;dbname=DB", 'u', $secret, $opt);
    } catch (PDOException $e) {
    }
    $traces = '';
    for ($x = $e; $x !== null; $x = $x->getPrevious()) {
        // The string form shows an array as "Array"; a logger that reads
        // getTrace() sees the argument values, so check both.
        $traces .= $x->getTraceAsString() . "\n" . print_r($x->getTrace(), true) . "\n";
    }
    if (PHP_VERSION_ID >= 80200) {
        check($e instanceof PDOException && !str_contains($traces, 'Pw985') && str_contains($traces, 'SensitiveParameterValue'),
              'a failed connect shows no password in any stack trace (' . ($e ? 'checked ' . strlen($traces) . ' bytes' : 'no exception') . ')');
        $e = null;
        try {
            SmartWire::connect('127.0.0.1', 'DB', 'u', $secret, 1, 0, $lib);
        } catch (Throwable $e) {
        }
        check($e !== null && !str_contains($e->getTraceAsString() . print_r($e->getTrace(), true), 'Pw985'),
              'SmartWire::connect() shows no password in its trace');
    } else {
        echo "ok the trace check needs PHP 8.2 (SensitiveParameter); this is " . PHP_VERSION . "\n";
    }
} finally {
    fake_stop($pid, $log);
}
fake_done();
