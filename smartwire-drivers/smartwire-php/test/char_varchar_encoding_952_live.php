<?php
/*
 * Live check for #952: char_varchar_encoding against a real appliance.
 *
 * Table I952_ENC: VARCHAR, CHAR and NVARCHAR hold '€uro Š ž œ Ÿ'.
 *   latin9 (and the default): unchanged in all three columns.
 *   latin1: '¤uro ¦ ¸ ½ ¾' in VARCHAR and CHAR; NVARCHAR unchanged.
 *   utf8: the query fails with SQLSTATE 22021 and the column name; then
 *         SELECT 1 works on the same connection.
 * Table I952_UTF8: a VARCHAR with the UTF-8 bytes of 'café ż €', built with
 *   chr(). utf8 reads exactly 'café ż €'.
 * Both tables are dropped at the end. Small queries only (NPS 7.2).
 *
 * Environment: SMARTWIRE_TEST_HOSTS (host list, comma separated),
 * SMARTWIRE_TEST_DB, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD, and
 * SMARTWIRE_LIB (a libsmartwire that reads the option).
 * Run: php -d ffi.enable=1 smartwire-php/test/char_varchar_encoding_952_live.php
 */
require_once __DIR__ . '/../src/SmartWire.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;

$failed = 0;
function check(bool $ok, string $what): void
{
    global $failed;
    if ($ok) {
        echo "ok $what\n";
    } else {
        fwrite(STDERR, "FAIL: $what\n");
        $failed++;
    }
}

$need = ['SMARTWIRE_TEST_HOSTS', 'SMARTWIRE_TEST_DB', 'SMARTWIRE_TEST_USER', 'SMARTWIRE_TEST_PASSWORD'];
foreach ($need as $k) {
    if ((string) getenv($k) === '') {
        fwrite(STDERR, "FAIL: set $k\n");
        exit(1);
    }
}
$lib = getenv('SMARTWIRE_LIB') ?: __DIR__ . '/../../smartwire-c/build/libsmartwire.so';
$db = getenv('SMARTWIRE_TEST_DB');
$user = getenv('SMARTWIRE_TEST_USER');
$pass = getenv('SMARTWIRE_TEST_PASSWORD');

const EURO = '€uro Š ž œ Ÿ';
const EURO_AS_LATIN1 = '¤uro ¦ ¸ ½ ¾';
const CAFE = 'café ż €';

/* chr() of each byte of the UTF-8 text: the server stores these bytes as they are. */
function chr_expr(string $s): string
{
    return implode(' || ', array_map(fn($b) => 'chr(' . ord($b) . ')', str_split($s)));
}

foreach (explode(',', getenv('SMARTWIRE_TEST_HOSTS')) as $n => $host) {
    $tag = 'appliance ' . ($n + 1);
    $conn = fn(?string $enc) => SmartWire::connect($host, $db, $user, $pass, 5480, 0, $lib,
                                                  charVarcharEncoding: $enc);
    $setup = $conn(null);
    foreach (['I952_ENC', 'I952_UTF8'] as $t) {
        try {
            $setup->execute("DROP TABLE $t");
        } catch (SmartWireException $e) {
            // the table does not exist yet
        }
    }
    try {
        $setup->execute('CREATE TABLE I952_ENC (V VARCHAR(20), C CHAR(14), N NVARCHAR(20)) DISTRIBUTE ON RANDOM');
        $setup->execute("INSERT INTO I952_ENC VALUES ('" . EURO . "', '" . EURO . "', '" . EURO . "')");
        $setup->execute('CREATE TABLE I952_UTF8 (V VARCHAR(20)) DISTRIBUTE ON RANDOM');
        $setup->execute('INSERT INTO I952_UTF8 VALUES (' . chr_expr(CAFE) . ')');
        check($setup->query('SELECT LENGTH(V) AS L FROM I952_UTF8')[0]['L'] === (string) strlen(CAFE),
              "$tag: I952_UTF8 holds " . strlen(CAFE) . ' bytes');

        foreach ([null, 'latin9', 'ISO-8859-15'] as $enc) {
            $nz = $conn($enc);
            $r = $nz->query('SELECT V, C, N FROM I952_ENC')[0];
            $label = $enc ?? 'default';
            check($r['V'] === EURO, "$tag $label: VARCHAR [{$r['V']}]");
            check($r['C'] === EURO . '  ', "$tag $label: CHAR [{$r['C']}]");
            check($r['N'] === EURO, "$tag $label: NVARCHAR [{$r['N']}]");
            $nz->close();
        }

        $nz = $conn('latin1');
        $r = $nz->query('SELECT V, C, N FROM I952_ENC')[0];
        check($r['V'] === EURO_AS_LATIN1, "$tag latin1: VARCHAR [{$r['V']}]");
        check($r['C'] === EURO_AS_LATIN1 . '  ', "$tag latin1: CHAR [{$r['C']}]");
        check($r['N'] === EURO, "$tag latin1: NVARCHAR unchanged [{$r['N']}]");
        $nz->close();

        $nz = $conn('utf8');
        $err = null;
        try {
            $nz->query('SELECT V, C, N FROM I952_ENC');
        } catch (SmartWireException $e) {
            $err = $e;
        }
        check($err !== null && $err->getSqlState() === '22021' && str_contains($err->getMessage(), 'column 1 (V)'),
              "$tag utf8: LATIN9 bytes fail: " . ($err ? $err->getSqlState() . ' ' . $err->getMessage() : 'no error'));
        check($nz->query('SELECT 1 AS ONE')[0]['ONE'] === '1', "$tag utf8: SELECT 1 works on the same connection");
        $v = $nz->query('SELECT V FROM I952_UTF8')[0]['V'];
        check($v === CAFE, "$tag utf8: I952_UTF8 reads [$v]");
        $nz->close();

        $err = null;
        try {
            $conn('utf16');
        } catch (SmartWireException $e) {
            $err = $e;
        }
        check($err !== null && str_contains($err->getMessage(), 'invalid char_varchar_encoding'),
              "$tag utf16: refused at connect");
    } finally {
        foreach (['I952_ENC', 'I952_UTF8'] as $t) {
            $setup->execute("DROP TABLE $t");
        }
        $setup->close();
        echo "$tag: tables dropped\n";
    }
}

exit($failed ? 1 : 0);
