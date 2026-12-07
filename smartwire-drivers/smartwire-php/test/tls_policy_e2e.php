<?php
/*
 * Live TLS policy test for the PHP binding (#134 forward secrecy, #179 TLS
 * floor). Light on purpose: per host three connections, each runs only
 * SELECT 1. No object is created. The password is never printed.
 *
 *   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
 *   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... \
 *   php -d ffi.enable=1 smartwire-php/test/tls_policy_e2e.php
 *
 * Per host: the default connect gives TLS 1.2 or later and exactly one
 * stderr WARNING when the session is not forward secret (none when it is);
 * requireForwardSecrecy refuses a non-forward-secret session (NPS 7.2) and
 * connects to a forward-secret one (NPS 11.2).
 */
require_once __DIR__ . '/../src/SmartWire.php';

use SmartAssociates\SmartWire\SmartWire;

$lib = getenv('SMARTWIRE_LIB') ?: null;
$user = (string) getenv('SMARTWIRE_TEST_USER');
$pass = (string) getenv('SMARTWIRE_TEST_PASSWORD');
$db = (string) getenv('SMARTWIRE_TEST_DB');

/* child mode: one default connect; JSON on stdout, the WARNING on stderr */
if (($argv[1] ?? '') === '--child') {
    $out = ['ok' => false, 'tls' => null, 'error' => null];
    try {
        $nz = SmartWire::connect($argv[2], $db, $user, $pass, 5480, 3, $lib);
        $out['tls'] = $nz->tlsInfo();
        $out['ok'] = $nz->query('SELECT 1 AS one') === [['ONE' => '1']];
        $nz->close();
    } catch (Throwable $e) {
        $out['error'] = $e->getMessage();
    }
    echo json_encode($out), "\n";
    exit(0);
}

$hosts = array_filter(explode(',', (string) getenv('SMARTWIRE_TEST_HOSTS')));
if (!$hosts || $user === '' || $pass === '' || $db === '') {
    echo "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB\n";
    exit(2);
}
$fail = false;
function check(string $host, bool $ok, string $what): void
{
    global $fail;
    echo "[$host] " . ($ok ? 'ok   ' : 'FAIL ') . "$what\n";
    if (!$ok) $fail = true;
}

foreach ($hosts as $host) {
    $p = proc_open([PHP_BINARY, '-d', 'ffi.enable=1', __FILE__, '--child', $host],
                   [1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $pipes);
    $r = json_decode(stream_get_contents($pipes[1]), true) ?? [];
    $stderr = stream_get_contents($pipes[2]);
    proc_close($p);
    $tls = $r['tls'] ?? null;
    check($host, ($r['ok'] ?? false) && $tls !== null,
          'default connect, SELECT 1: ' . json_encode($tls) . ' ' . ($r['error'] ?? ''));
    if ($tls === null) continue;
    check($host, in_array($tls['protocol'], ['TLSv1.2', 'TLSv1.3'], true), "protocol {$tls['protocol']}");
    $warnings = substr_count($stderr, 'TLS session without forward secrecy');
    check($host, $warnings === ($tls['forward_secret'] ? 0 : 1), "stderr warnings: $warnings");

    try {
        $nz = SmartWire::connect($host, $db, $user, $pass, 5480, 3, $lib, null, null, null, true);
        $ok = $nz->query('SELECT 1 AS one') === [['ONE' => '1']];
        $nz->close();
        check($host, $tls['forward_secret'] && $ok, 'requireForwardSecrecy connects, SELECT 1');
    } catch (Throwable $e) {
        $m = $e->getMessage();
        check($host, !$tls['forward_secret'] && str_contains($m, $tls['protocol'])
                     && str_contains($m, $tls['cipher']),
              "requireForwardSecrecy refuses: $m");
    }
}
echo $fail ? "tls_policy_e2e: FAILED\n" : "tls_policy_e2e: all ok\n";
exit($fail ? 1 : 0);
