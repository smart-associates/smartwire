<?php
/*
 * Offline test of the line-end rule of batch B2 (CATALOG-AND-LOAD.md 5.1
 * rule 9) for the decisions that libsmartwire makes with its own scanners.
 * NPS ends a "--" comment at the first CR or LF (live on 7.2 and 11.2:
 * 'SELECT 1 AS a --x<CR>, 2 AS b' gives two columns). The C scanners end it
 * at LF only. The PHP layer therefore:
 *   - puts an LF after a bare CR that ends a comment, so a '?' after it is
 *     bound and the one-statement check of a batch sees the ';' after it;
 *   - refuses a text with placeholders whose literal does not end by the
 *     server's rule (the injection case), before any value is bound;
 *   - makes the SET DATESTYLE decision itself: CR rule, nested block
 *     comments, and a quoted parameter name ("DATESTYLE", "datestyle");
 *   - (transaction guard) sends its own ROLLBACK after a timeout inside
 *     transaction(), and the connection stays usable.
 * The PHP scanners of batch B1 (fragment check, PDO placeholders, catalog
 * :name scan, transaction text check) are tested in catalog_names_b1_test.php
 * and api_b1_test.php.
 *
 *     php -d ffi.enable=1 test/line_end_b2_test.php
 */
require_once __DIR__ . '/fake_nps_985.php';

// GUARD TESTS NEVER HANG: some guards here are a timeout or a cancel. When a
// guard is gone, the test must fail, not wait for ever. SIGALRM stops this
// process (exit status 142) after 180 s. A full run takes a few seconds.
pcntl_alarm(180);

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireCatalog;
use SmartAssociates\SmartWire\SmartWireException;

$lib = fake_lib();
[$port, $pid, $log] = fake_start(function (string $sql) {
    if ($sql === 'SELECT SLEEP_B2') {
        // The statement runs until the client cancels it.
        return [null, fr_s('E', "ERROR:  Query was cancelled.\n") . fr_z()];
    }
    switch ($sql) {
        case 'BEGIN': return fr_cmd('BEGIN');
        case 'COMMIT': return fr_cmd('COMMIT');
        case 'ROLLBACK': return fr_cmd('ROLLBACK');
    }
    if (str_starts_with($sql, 'INSERT')) return fr_cmd('INSERT 0 1');
    if (str_starts_with($sql, 'SET')) return fr_cmd('SET VARIABLE');
    return fr_select([['A', 1043]], [['x']]);
});

function thrown(callable $f): ?Throwable
{
    try { $f(); } catch (Throwable $e) { return $e; }
    return null;
}

function sent(string $log): array
{
    // The fake log writes each LF as the two characters \n.
    return fake_sql($log);
}

function lastSent(string $log): string
{
    $all = fake_sql($log);
    return (string) end($all);
}

try {
    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u', 'pw', $port, 0, $lib);

    /* ---- the text that goes to libsmartwire ---- */
    check(SmartWireCatalog::lineEndsForC("SELECT 1 AS a --x\r, 2 AS b") === "SELECT 1 AS a --x\r\n, 2 AS b",
          'an LF goes after a bare CR that ends a -- comment');
    check(SmartWireCatalog::lineEndsForC("SELECT 1 --x\r\n, 2") === "SELECT 1 --x\r\n, 2",
          'a comment that ends with CR LF is not changed');
    check(SmartWireCatalog::lineEndsForC("SELECT '--x\r', \"--y\r\" /* --z\r */") === "SELECT '--x\r', \"--y\r\" /* --z\r */",
          'a CR in a literal, a quoted name or a block comment is not changed');
    check(SmartWireCatalog::lineEndsForC("SELECT 1 /* a /* b */ --c\r */ --d\r, 2") === "SELECT 1 /* a /* b */ --c\r */ --d\r\n, 2",
          'a nested block comment is skipped whole; the -- comment after it gets the LF');
    check(SmartWireCatalog::lineEndsForC("SELECT 'a --x\r") === "SELECT 'a --x\r",
          'a literal that does not end is given back as it is');

    /* ---- (b) a placeholder after "--c<CR>" is bound ---- */
    $nz->queryParams("SELECT 1 --c\r, ?", ['v']);
    check(lastSent($log) === "SELECT 1 --c\r\\n, 'v'", 'queryParams(): the ? after --c<CR> is bound (' . json_encode(lastSent($log)) . ')');
    iterator_to_array($nz->stream("SELECT 2 --c\r, ?", ['w']));
    check(lastSent($log) === "SELECT 2 --c\r\\n, 'w'", 'stream() with parameters: the ? after --c<CR> is bound');
    $st = $nz->prepare("SELECT 3 --c\r, ?");
    check($st->paramCount() === 1, 'prepare(): the ? after --c<CR> counts as a placeholder');
    $st->execute(['z']);
    $st->close();
    check(lastSent($log) === "SELECT 3 --c\r\\n, 'z'", 'prepare()/execute(): the ? after --c<CR> is bound');
    $nz->query("SELECT 1 AS a --x\r, 2 AS b");
    check(lastSent($log) === "SELECT 1 AS a --x\r\\n, 2 AS b", 'query(): the text keeps its meaning (CR LF ends the comment)');

    /* ---- (c) the injection case: the value must never be put into the text ---- */
    $before = count(sent($log));
    $e = thrown(fn() => $nz->queryParams("SELECT 1 --'\r, '\n ?", ["x'; DROP TABLE T; --"]));
    check($e instanceof SmartWireException && str_contains($e->getMessage(), 'unterminated string literal')
          && str_contains($e->getMessage(), 'no value was bound'),
          'queryParams(): after the CR the driver sees a literal that does not end and refuses (' . ($e ? $e->getMessage() : 'no error') . ')');
    $e2 = thrown(fn() => iterator_to_array($nz->stream("SELECT 1 --'\r, '\n ?", ['x'])));
    check($e2 instanceof SmartWireException && str_contains($e2->getMessage(), 'no value was bound'), 'stream(): the same text is refused');
    $e3 = thrown(fn() => $nz->prepare("SELECT 1 --'\r, '\n ?"));
    check($e3 instanceof SmartWireException && str_contains($e3->getMessage(), 'no value was bound'), 'prepare(): the same text is refused');
    check(count(sent($log)) === $before, 'nothing was sent for the three refused texts');

    /* ---- the one-statement check of a batch sees a ';' after "--c<CR>" ---- */
    $e = thrown(fn() => $nz->executeBatch("INSERT INTO T VALUES (?) --c\r; DROP TABLE T", [[1], [2]]));
    check($e instanceof SmartWireException, 'executeBatch(): a second statement after --c<CR> is refused (' . ($e ? $e->getMessage() : 'no error') . ')');
    check(!in_array(true, array_map(fn($s) => str_contains($s, 'DROP TABLE T'), sent($log)), true), 'executeBatch(): DROP TABLE was never sent');

    /* ---- SET DATESTYLE: quoted name, CR rule, nested comments ---- */
    $before = count(sent($log));
    $refused = [
        "SET DATESTYLE TO 'SQL'",
        "SET \"DATESTYLE\" TO 'SQL'",
        "SET \"datestyle\" TO 'SQL'",
        "set session \"DateStyle\" = 'SQL'",
        "SET LOCAL DATESTYLE TO 'SQL'",
        "SET /* x */ \"DATESTYLE\" TO 'SQL'",
        "SET/**/DATESTYLE TO 'SQL'",
        "SET --x\n\"DATESTYLE\" TO 'SQL'",
        "SET --x\r\"DATESTYLE\" TO 'SQL'",
        "SELECT 1 --x\r; SET DATESTYLE TO 'SQL'",
        "/* a /* b */ c */ SET DATESTYLE TO 'SQL'",
        "SELECT 1; set \"DATESTYLE\" TO 'SQL'",
    ];
    foreach ($refused as $sql) {
        $e = thrown(fn() => $nz->query($sql));
        check($e instanceof SmartWireException && str_contains($e->getMessage(), 'SET DATESTYLE is refused'),
              'refused before the send: ' . json_encode($sql));
    }
    $e = thrown(fn() => $nz->queryMulti("SELECT 1 --x\r; SET \"DATESTYLE\" TO 'SQL'"));
    check($e instanceof SmartWireException && str_contains($e->getMessage(), 'SET DATESTYLE is refused'), 'queryMulti() refuses it too');
    $e = thrown(fn() => $nz->prepare("SET \"datestyle\" TO ?"));
    check($e instanceof SmartWireException && str_contains($e->getMessage(), 'SET DATESTYLE is refused'), 'prepare() refuses it too');
    check(count(sent($log)) === $before, 'nothing was sent for a refused SET DATESTYLE');
    $allowed = [
        "SET DATESTYLE_B2 = 1",
        "SET \"DATE\"\"STYLE\" = 1",
        "SELECT 'SET DATESTYLE TO x'",
        "SELECT 1 --x; SET DATESTYLE TO 'SQL'",
        "/* SET DATESTYLE TO 'SQL' */ SELECT 1",
        "SELECT DATESTYLE FROM T",
    ];
    foreach ($allowed as $sql) {
        // ("/* a /* b */ SET DATESTYLE ... */" is one comment for the
        // server, but libsmartwire ends it at the first "*/" and refuses
        // the text: a refusal of more, never less.)
        $e = thrown(fn() => $nz->query($sql));
        check($e === null, 'not refused: ' . json_encode($sql) . ($e ? ' (' . $e->getMessage() . ')' : ''));
    }

    /* ---- transaction guard: the driver's own ROLLBACK after a timeout ---- */
    $nz->setQueryTimeout(300);
    $e = thrown(fn() => $nz->transaction(function (SmartWire $c) {
        $c->query('SELECT SLEEP_B2');
    }));
    $nz->setQueryTimeout(0);
    $tail = array_slice(sent($log), -3);
    check($e instanceof SmartWireException, 'the timeout inside transaction() throws (' . ($e ? $e->getMessage() : 'no error') . ')');
    check($tail === ['BEGIN', 'SELECT SLEEP_B2', 'ROLLBACK'], 'transaction(): ROLLBACK is sent after the timeout (' . json_encode($tail) . ')');
    check(in_array('CANCEL ok', fake_lines($log), true), 'the timeout sent a CancelRequest');
    check($nz->transactionStatus() === SmartWire::TX_IDLE, 'no transaction is open after the block');
    check($nz->query('SELECT 7') !== [], 'the connection stays usable after the timeout');
    $nz->close();
} finally {
    fake_stop($pid, $log);
}
fake_done();
