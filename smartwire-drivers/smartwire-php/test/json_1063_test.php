<?php
/*
 * (#1063, docs/session-settings.md 9.11) Offline test of the connection
 * option json_encoding: the decode of JSON, JSONB and JSONPATH values.
 *
 * libsmartwire does the decode; the PHP driver checks the value and passes
 * it on. The test asks the library whether it reads the option
 * (SmartWire::libraryReadsJsonEncoding()) and checks the rule that applies:
 *   - a library that reads it: auto (the default) gives UTF-8 text for
 *     UTF-8 bytes and for LATIN9 bytes, and never 22021; utf8 gives 22021
 *     for LATIN9 bytes; latin9 decodes every value as LATIN9;
 *   - a library that does not read it decodes JSON as UTF-8 only: 'auto'
 *     and 'latin9' are refused before any network I/O, and LATIN9 bytes
 *     fail with 22021 (an error, never wrong text).
 * An unknown value is refused before any network I/O with every library.
 *
 *     php -d ffi.enable=1 test/json_1063_test.php
 */
require_once __DIR__ . '/fake_nps_985.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;

const JSON_OID = 2652;
const JSONB_OID = 2653;
const JSONPATH_OID = 2654;
const NVARCHAR_OID = 2530;

$lib = fake_lib();
$L9 = "{\"a\":\"\xE9\xA4\"}";                    // é € in LATIN9
$U8 = "{\"a\":\"\xC3\xA9 \xC5\xBC\"}";           // é ż in UTF-8
[$port, $pid, $log] = fake_start(function (string $sql) use ($L9, $U8) {
    if ($sql === 'SELECT L9') return fr_select([['J', JSON_OID]], [[$L9]]);
    if ($sql === 'SELECT L9B') return fr_select([['J', JSONB_OID]], [[$L9]]);
    if ($sql === 'SELECT L9P') return fr_select([['J', JSONPATH_OID]], [["\$.\"\xE9\""]]);
    if ($sql === 'SELECT U8') return fr_select([['J', JSON_OID]], [[$U8]]);
    if ($sql === 'SELECT NV') return fr_select([['N', NVARCHAR_OID]], [["caf\xE9"]]);
    return fr_select([['X', 23]], [['1']]);
});
$connect = fn(?string $json) => SmartWire::connect('127.0.0.1', 'DB', 'u', 'p', $port, 1, $lib,
                                                    null, null, null, false, 60000, null, [], $json);
/** [value, SQLSTATE]: the one value of $sql, or the SQLSTATE of its error. */
$read = function (SmartWire $nz, string $sql): array {
    try {
        return [$nz->queryResult($sql)->getValues()[0][0], null];
    } catch (SmartWireException $e) {
        return [null, $e->getSqlState() ?? '(none)'];
    }
};
$logins = fn() => count(array_filter(fake_lines($log), fn($l) => $l === 'LOGIN'));

// An unknown value: refused before any network I/O, with every library.
foreach (['utf16', '', 'latin1', ' auto', "utf8\0x"] as $bad) {
    $n = $logins();
    $msg = null;
    try { $connect($bad)->close(); } catch (SmartWireException $e) { $msg = $e->getMessage(); }
    check($msg !== null && str_contains($msg, 'json_encoding: unknown value') && $logins() === $n,
          'json_encoding ' . json_encode($bad) . ' is refused, and no login is sent');
}

$nz = $connect(null);
$reads = SmartWire::libraryReadsJsonEncoding();
echo 'note: this libsmartwire ' . ($reads ? 'reads' : 'does not read') . " json_encoding\n";
check($read($nz, 'SELECT U8') === ["{\"a\":\"\u{e9} \u{17c}\"}", null], 'default: a JSON value in UTF-8 reads unchanged');
check($read($nz, 'SELECT NV')[1] === '22021', 'NVARCHAR stays strict UTF-8: other bytes give 22021');
check($read($nz, 'SELECT 1') === ['1', null], 'the connection works after the 22021');

if ($reads) {
    foreach ([null, 'auto', 'AUTO'] as $mode) {
        $c = $mode === null ? $nz : $connect($mode);
        $m = json_encode($mode);
        check($read($c, 'SELECT L9') === ["{\"a\":\"\u{e9}\u{20ac}\"}", null], "$m: a JSON value in LATIN9 reads as its text, with no 22021");
        check($read($c, 'SELECT L9B') === ["{\"a\":\"\u{e9}\u{20ac}\"}", null], "$m: a JSONB value in LATIN9 reads as its text");
        check($read($c, 'SELECT L9P') === ["\$.\"\u{e9}\"", null], "$m: a JSONPATH value in LATIN9 reads as its text");
        check($read($c, 'SELECT U8') === ["{\"a\":\"\u{e9} \u{17c}\"}", null], "$m: a JSON value in UTF-8 reads unchanged");
        if ($mode !== null) $c->close();
    }
    foreach (['utf8', 'UTF-8'] as $mode) {
        $c = $connect($mode);
        check($read($c, 'SELECT L9')[1] === '22021', "$mode: a JSON value in LATIN9 gives 22021");
        check($read($c, 'SELECT U8') === ["{\"a\":\"\u{e9} \u{17c}\"}", null], "$mode: a JSON value in UTF-8 reads unchanged");
        check($read($c, 'SELECT 1') === ['1', null], "$mode: the connection works after the 22021");
        $c->close();
    }
    foreach (['latin9', 'Latin-9', 'ISO-8859-15'] as $mode) {
        $c = $connect($mode);
        check($read($c, 'SELECT L9') === ["{\"a\":\"\u{e9}\u{20ac}\"}", null], "$mode: a JSON value in LATIN9 reads as its text");
        check($read($c, 'SELECT U8') === ["{\"a\":\"\u{c3}\u{a9} \u{c5}\u{152}\"}", null], "$mode: UTF-8 bytes are read as LATIN9 characters, as asked");
        $c->close();
    }
} else {
    // The library decodes JSON as UTF-8 only. The driver must not accept a
    // mode that the library cannot give.
    foreach (['auto', 'latin9', 'Latin-9'] as $mode) {
        $n = $logins();
        $msg = null;
        try { $connect($mode)->close(); } catch (SmartWireException $e) { $msg = $e->getMessage(); }
        check($msg !== null && str_contains($msg, 'does not read json_encoding') && $logins() === $n,
              "$mode is refused with this library, and no login is sent");
    }
    foreach ([null, 'utf8', 'UTF-8'] as $mode) {
        $c = $mode === null ? $nz : $connect($mode);
        $m = json_encode($mode);
        check($read($c, 'SELECT L9')[1] === '22021', "$m: a JSON value in LATIN9 gives 22021 with this library, never wrong text");
        check($read($c, 'SELECT U8') === ["{\"a\":\"\u{e9} \u{17c}\"}", null], "$m: a JSON value in UTF-8 reads unchanged");
        if ($mode !== null) $c->close();
    }
}
$nz->close();
fake_stop($pid, $log);
fake_done();
