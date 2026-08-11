<?php
/*
 * Live Kerberos E2E for the PHP FFI binding: connect with NO password using
 * the ambient ticket cache (whatever KRB5CCNAME/kinit populated) and prove
 * the session really is the Kerberos principal by selecting CURRENT_USER
 * and comparing it against the ticket cache's own principal name.
 *
 * Host/database/user/ticket-cache come from argv/env (not baked in) so this
 * test carries no site-specific realm/principal/appliance names in source:
 *     php kerberos_e2e.php <appliance-fqdn> [database] [user]
 * The FQDN matters: it is the host component of the SPN netezza/<host>@<REALM>
 * smartwire requests from the KDC.
 */
require __DIR__ . '/../src/SmartWire.php';
use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;

$host = $argv[1] ?? null;
$db   = $argv[2] ?? 'SYSTEM';
$user = $argv[3] ?? '';

if ($host === null) {
    fwrite(STDERR, "usage: php kerberos_e2e.php <appliance-fqdn> [database] [user]\n");
    exit(2);
}

// The expected identity comes from `klist`, not a hardcoded string — this
// keeps the test honest against whatever ticket happens to be in the cache
// at run time, and works regardless of which realm/user the caller is using.
$klist = shell_exec('klist 2>&1');
if (!preg_match('/Default principal:\s*(\S+)/', $klist ?? '', $m)) {
    fwrite(STDERR, "[KRB5-PHP] [FAIL] could not read default principal from klist:\n$klist\n");
    exit(1);
}
$expectedPrincipal = $m[1];
$expectedUser = strtoupper(explode('@', $expectedPrincipal)[0]);

try {
    $nz = SmartWire::connectKerberos($host, $db, $user);
    $rows = $nz->query('SELECT CURRENT_USER');
    $got = $rows[0]['CURRENT_USER'] ?? null;
    $nz->close();
    if ($got === null) {
        fwrite(STDERR, "[KRB5-PHP] [FAIL] SELECT CURRENT_USER returned no rows\n");
        exit(1);
    }
    if (strtoupper($got) !== $expectedUser) {
        fwrite(STDERR, "[KRB5-PHP] [FAIL] CURRENT_USER=$got does not match ticket principal $expectedPrincipal\n");
        exit(1);
    }
    echo "[KRB5-PHP] [OK] CURRENT_USER=$got matches ticket principal $expectedPrincipal\n";
    exit(0);
} catch (Throwable $e) {
    fwrite(STDERR, "[KRB5-PHP] [FAIL] " . $e->getMessage() . "\n");
    exit(1);
}
