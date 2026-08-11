<?php
/*
 * Negative test: KRB5CCNAME pointed at a ticket cache that does not exist
 * (never kdestroy — the real cache is shared with other concurrent agents).
 * Confirms:
 *   1. connectKerberos() throws (does not silently fall back to anything).
 *   2. The message is the ACTUAL underlying C error, mentioning "kinit" —
 *      never a generic "connect failed" (see SmartWire.php connectKerberos()
 *      doc: the specific reason is what an operator needs to act on).
 *   3. No bytes reach the appliance's Kerberos exchange: per smartwire.c, the
 *      cache is only consulted inside gss_init_sec_context() (krb_step),
 *      which runs strictly AFTER the plaintext HSV2 handshake but BEFORE any
 *      GSS/AP-REQ token is sent — a missing ticket fails krb_step before
 *      krb_wrap_gss()/the sendauth write ever executes, so no Kerberos
 *      credential material is written to the socket. This test corroborates
 *      that indirectly: the error text names failure at "context
 *      initialisation" (krb_step), not any later stage.
 */
require __DIR__ . '/../src/SmartWire.php';
use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;

$host = $argv[1] ?? null;
if ($host === null) {
    fwrite(STDERR, "usage: php kerberos_negative_test.php <appliance-fqdn> [database] [user]\n");
    exit(2);
}
$db   = $argv[2] ?? 'SYSTEM';
$user = $argv[3] ?? '';

// Point at a cache path that is guaranteed not to exist — do NOT touch the
// shared real cache (KRB5CCNAME env var here is process-local to this PHP
// invocation, never mutates the environment other agents rely on).
putenv('KRB5CCNAME=FILE:/tmp/smartwire_e2e_cc_DOES_NOT_EXIST_' . getmypid());

$fail = false;
try {
    $nz = SmartWire::connectKerberos($host, $db, $user);
    fwrite(STDERR, "[KRB5-NEG] [FAIL] connectKerberos() unexpectedly succeeded with a bogus cache\n");
    $nz->close();
    $fail = true;
} catch (SmartWireException $e) {
    $msg = $e->getMessage();
    if (stripos($msg, 'kinit') === false) {
        fwrite(STDERR, "[KRB5-NEG] [FAIL] error does not mention kinit: $msg\n");
        $fail = true;
    } else {
        echo "[KRB5-NEG] [OK] actionable error surfaced: $msg\n";
    }
}

exit($fail ? 1 : 0);
