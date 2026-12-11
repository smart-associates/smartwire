<?php
/*
 * Live check for #1063 (docs/session-settings.md 9.11): the decode of JSON
 * values against a real appliance.
 *
 * Table I1063P_J (ID INTEGER, V JSON) holds '{"a":"é€"}' (the server keeps
 * it in LATIN9) and '{"a":"é ż"}' (the server keeps it in UTF-8).
 *   - a libsmartwire that reads json_encoding: the default and 'auto' read
 *     both rows as their text; 'utf8' fails the LATIN9 row with 22021 and
 *     the connection works on; 'latin9' reads the LATIN9 row as its text.
 *   - a libsmartwire that does not read it: the UTF-8 row reads as its
 *     text, the LATIN9 row fails with 22021 (never wrong text), and 'auto'
 *     and 'latin9' are refused at connect.
 * NPS 7.2 has no JSON type: the test checks that and stops for that host.
 * The table is dropped at the end. Small queries only.
 *
 * Environment: SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_DB, SMARTWIRE_TEST_USER,
 * SMARTWIRE_TEST_PASSWORD, SMARTWIRE_LIB.
 * Run: php -d ffi.enable=1 smartwire-php/test/json_1063_live.php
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
const L9_TEXT = "{\"a\":\"\u{e9}\u{20ac}\"}";
const U8_TEXT = "{\"a\":\"\u{e9} \u{17c}\"}";

function connect(string $host, ?string $json): SmartWire
{
    return SmartWire::connect($host, getenv('SMARTWIRE_TEST_DB'), getenv('SMARTWIRE_TEST_USER'),
        getenv('SMARTWIRE_TEST_PASSWORD'), (int) (getenv('SMARTWIRE_TEST_PORT') ?: 5480), 0,
        getenv('SMARTWIRE_LIB') ?: null, null, null, null, false, 60000, null, [], $json);
}
/** [value, SQLSTATE] of the JSON value with the id $id. */
function row(SmartWire $nz, int $id): array
{
    try {
        return [$nz->queryParams('SELECT V FROM I1063P_J WHERE ID = ?', [$id])[0]['V'], null];
    } catch (SmartWireException $e) {
        return [null, $e->getSqlState() ?? '(none)'];
    }
}

function run(string $host): void
{
    global $label;
    $nz = connect($host, null);
    $label .= ' ' . implode('.', array_slice($nz->npsVersion(), 0, 2));
    try { $nz->execute('DROP TABLE I1063P_J'); } catch (SmartWireException $e) { /* not there */ }
    try {
        $nz->execute('CREATE TABLE I1063P_J (ID INTEGER, V JSON)');
    } catch (SmartWireException $e) {
        check($nz->npsVersion()[0] < 11, 'this server has no JSON type (expected only before NPS 11)', $e->getMessage());
        $nz->close();
        return;
    }
    try {
        $nz->queryParams('INSERT INTO I1063P_J VALUES (1, ?)', [L9_TEXT]);
        $nz->queryParams('INSERT INTO I1063P_J VALUES (2, ?)', [U8_TEXT]);
        $reads = SmartWire::libraryReadsJsonEncoding();
        echo "[$label] note: this libsmartwire " . ($reads ? 'reads' : 'does not read') . " json_encoding\n";
        check(row($nz, 2) === [U8_TEXT, null], 'default: the JSON value with a character outside LATIN9 reads as its text');
        if ($reads) {
            check(row($nz, 1) === [L9_TEXT, null], 'default (auto): the JSON value that the server keeps in LATIN9 reads as its text', json_encode(row($nz, 1)));
            $a = connect($host, 'auto');
            check(row($a, 1) === [L9_TEXT, null] && row($a, 2) === [U8_TEXT, null], 'auto: both values read as their text');
            $a->close();
            $u = connect($host, 'utf8');
            check(row($u, 1)[1] === '22021', 'utf8: the LATIN9 value fails with 22021');
            check(row($u, 2) === [U8_TEXT, null], 'utf8: the connection works after the 22021, and the UTF-8 value reads');
            $u->close();
            $l = connect($host, 'latin9');
            check(row($l, 1) === [L9_TEXT, null], 'latin9: the LATIN9 value reads as its text');
            $l->close();
        } else {
            check(row($nz, 1)[1] === '22021', 'this library: the LATIN9 value fails with 22021, never wrong text', json_encode(row($nz, 1)));
            check(row($nz, 2) === [U8_TEXT, null], 'the connection works after the 22021');
            foreach (['auto', 'latin9'] as $mode) {
                $msg = null;
                try { connect($host, $mode)->close(); } catch (SmartWireException $e) { $msg = $e->getMessage(); }
                check($msg !== null && str_contains($msg, 'does not read json_encoding'), "$mode is refused with this library");
            }
        }
    } finally {
        $nz->execute('DROP TABLE I1063P_J');
        check($nz->tables(null, 'I1063P\_J') === [], 'the test table is dropped');
        $nz->close();
    }
}

foreach (array_filter(array_map('trim', explode(',', getenv('SMARTWIRE_TEST_HOSTS')))) as $i => $host) {
    $label = 'host' . ($i + 1);
    try {
        run($host);
    } catch (Throwable $e) {
        check(false, 'run', get_class($e) . ': ' . substr($e->getMessage(), 0, 300));
    }
}
if ($failed) {
    fwrite(STDERR, "$failed checks FAILED\n");
    exit(1);
}
echo "ALL OK\n";
