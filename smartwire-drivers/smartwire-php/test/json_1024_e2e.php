<?php
/*
 * Live E2E for #1024 through the PHP binding: libsmartwire sends
 * SET CLIENT_VERSION = 'Release 12.0.5.0' as the first session statement,
 * so NPS 11.2 gives JSON, JSONB and JSONPATH columns to PHP. Each type gets
 * its own table (three JSON columns in one table exceed the NPS record size
 * limit): I1033_PJ, I1033_PJB and I1033_PJP, two rows each, one NULL. They
 * are dropped at the end. On a server with no JSON type (NPS 7.2) the
 * login and SHOW CLIENT_VERSION are checked, and the JSON part is reported
 * as not applicable.
 *
 * Hosts and the login come from the environment, so no lab address or
 * password is committed:
 *   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
 *   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... \
 *   php -d ffi.enable=1 smartwire-php/test/json_1024_e2e.php
 * SMARTWIRE_LIB selects the library (default: the locally built one).
 */
require __DIR__ . '/../src/SmartWire.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;

$hosts = array_filter(explode(',', (string) getenv('SMARTWIRE_TEST_HOSTS')));
$user = (string) getenv('SMARTWIRE_TEST_USER');
$pass = (string) getenv('SMARTWIRE_TEST_PASSWORD');
$db = (string) getenv('SMARTWIRE_TEST_DB');
if (!$hosts || $user === '' || $pass === '' || $db === '') {
    echo "set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD and _DB\n";
    exit(2);
}
$lib = getenv('SMARTWIRE_LIB') ?: __DIR__ . '/../../smartwire-c/build/libsmartwire.so';

$fail_n = 0;
function check(string $host, bool $ok, string $what): void
{
    global $fail_n;
    if (!$ok) $fail_n++;
    echo "[$host] " . ($ok ? 'ok' : 'FAIL') . " $what\n";
}

$types = [['I1033_PJ', 'JSON', '{"a":1}'], ['I1033_PJB', 'JSONB', '{"a": 1}'],
          ['I1033_PJP', 'JSONPATH', '$."a"']];
foreach ($hosts as $host) {
    try {
        $nz = SmartWire::connect($host, $db, $user, $pass, 5480, 0, $lib);
    } catch (SmartWireException $e) {
        check($host, false, 'login: ' . $e->getMessage());
        continue;
    }
    check($host, true, 'login');
    $nz->queryMulti('SHOW CLIENT_VERSION');
    $n = $nz->notices();
    $last = $n ? end($n) : '';
    check($host, strpos($last, 'Release 12.0.5.0') !== false, "SHOW CLIENT_VERSION: " . trim($last));
    foreach ($types as [$t, $type, $value]) {
        try { $nz->execute("DROP TABLE $t IF EXISTS"); } catch (SmartWireException $e) {}
        try {
            $nz->execute("CREATE TABLE $t (K INT, V $type) DISTRIBUTE ON RANDOM");
        } catch (SmartWireException $e) {
            echo "[$host] n/a  this server has no $type type: " . $e->getMessage() . "\n";
            continue;
        }
        $nz->execute("INSERT INTO $t VALUES (1, '$value')");
        $nz->execute("INSERT INTO $t VALUES (2, NULL)");
        try {
            $rows = $nz->query("SELECT * FROM $t ORDER BY K");
            check($host, count($rows) === 2 && is_string($rows[0]['V']) && $rows[0]['V'] !== ''
                  && $rows[1]['V'] === null, "$type: SELECT * gives [" . ($rows[0]['V'] ?? '') . "] and NULL");
        } catch (SmartWireException $e) {
            check($host, false, "$type: " . $e->getMessage());
        }
        $nz->execute("DROP TABLE $t");
    }
    check($host, $nz->query('SELECT 1 AS ONE')[0]['ONE'] === '1', 'the connection stays usable');
    $nz->close();
}
echo $fail_n ? "json_1024_e2e: $fail_n FAILED\n" : "json_1024_e2e: all passed\n";
exit($fail_n ? 1 : 0);
