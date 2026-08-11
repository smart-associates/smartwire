<?php
// Live TLS for the PHP driver (via smartwire): security_level 2/3, both gens.
require __DIR__ . '/../src/SmartWire.php';
use SmartAssociates\SmartWire\SmartWire;
$fail = false;
// Hosts come from the environment so no lab address is committed.
//   SMARTWIRE_TEST_HOSTS="hostA,hostB" php tls_e2e.php
$hosts = array_filter(explode(',', (string) getenv('SMARTWIRE_TEST_HOSTS')));
if (!$hosts) {
    echo "set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances\n";
    exit(2);
}
foreach ($hosts as $host) {
    foreach ([2, 3] as $lvl) {
        try {
            $nz = SmartWire::connect($host, 'DEVELOPMENT', 'admin', 'password', 5480, $lvl);
            $r = $nz->query('SELECT 1 AS one');
            $nz->close();
            echo "[$host] security_level=$lvl -> SELECT 1 = {$r[0]['ONE']}\n";
        } catch (Throwable $e) {
            echo "[$host] security_level=$lvl -> [FAIL] " . $e->getMessage() . "\n";
            $fail = true;
        }
    }
}
exit($fail ? 1 : 0);
