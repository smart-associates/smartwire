<?php
/*
 * Live E2E for #286 through the PHP binding: the real NPS answer to the
 * COMMIT of a transaction that the server aborted gives getSqlState()
 * '40000', and nothing is committed.
 *
 * NPS answers that COMMIT with the tag COMMIT and the notice "transaction
 * is aborted, COMMIT ignored; now accepting queries" (C #282). libsmartwire
 * normally sees the failed statement first and refuses the COMMIT itself.
 * To let a raw COMMIT reach the server, this test hides the failure from
 * the library, as smartwire-c/test/issue264_e2e.c does. It needs a TEST
 * build of the library with one extra function:
 *
 *   cat > hook.c <<'C'
 *   #include "<repo>/smartwire-drivers/smartwire-c/src/smartwire.c"
 *   void sw286_hide_failure(void *c) { ((smartwire_conn *)c)->tx_failed = 0; }
 *   C
 *   gcc -O2 -fPIC -shared -I<repo>/smartwire-drivers/smartwire-c/include \
 *       -o libsmartwire_hook.so hook.c -lssl -lcrypto -ldl
 *
 * Never ship that build. Run:
 *   SMARTWIRE_LIB=/path/libsmartwire_hook.so SMARTWIRE_TEST_HOSTS="hostA,hostB" \
 *   SMARTWIRE_TEST_USER=... SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... \
 *   php -d ffi.enable=1 smartwire-php/test/commit_sqlstate_286_e2e.php
 * Creates only SW286_T and drops it; the last check proves that it is gone.
 */
require __DIR__ . '/../src/SmartWire.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;

$hosts = array_filter(explode(',', (string) getenv('SMARTWIRE_TEST_HOSTS')));
$user = (string) getenv('SMARTWIRE_TEST_USER');
$pass = (string) getenv('SMARTWIRE_TEST_PASSWORD');
$db = getenv('SMARTWIRE_TEST_DB') ?: 'SWTEST';
$lib = (string) getenv('SMARTWIRE_LIB');
if (!$hosts || $user === '' || $pass === '' || $lib === '') {
    echo "set SMARTWIRE_LIB (the test build), SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n";
    exit(2);
}
$hook = \FFI::cdef('void sw286_hide_failure(void *c);', $lib);

$pass_n = 0;
$fail_n = 0;
function check(string $host, bool $ok, string $what): void
{
    global $pass_n, $fail_n;
    if ($ok) { $pass_n++; echo "[$host] ok $what\n"; }
    else { $fail_n++; echo "[$host] FAIL $what\n"; }
}
function raises(callable $fn): ?SmartWireException
{
    try { $fn(); } catch (SmartWireException $e) { return $e; }
    return null;
}
function msg(?SmartWireException $e): string
{
    return $e === null ? 'no error' : $e->getMessage() . ' [state ' . var_export($e->getSqlState(), true) . ']';
}
/* Make a statement fail on the server, then hide the failure from the library. */
function abort_hidden(SmartWire $nz, $hook): void
{
    raises(fn() => $nz->query('SELECT * FROM SW286_NOSUCH'));
    $conn = (fn() => $this->conn)->call($nz);
    $hook->sw286_hide_failure($conn);
}

foreach ($hosts as $host) {
    try {
        $nz = SmartWire::connect($host, $db, $user, $pass, 5480, 0, $lib);
        $nz2 = SmartWire::connect($host, $db, $user, $pass, 5480, 0, $lib);
        $count = fn() => $nz2->query('SELECT COUNT(*) AS N FROM SW286_T')[0]['N'];
        raises(fn() => $nz->execute('DROP TABLE SW286_T'));
        $nz->execute('CREATE TABLE SW286_T (A INTEGER) DISTRIBUTE ON RANDOM');
        try {
            // 1. The real "COMMIT ignored" answer of NPS.
            $nz->query('BEGIN');
            $nz->query('INSERT INTO SW286_T VALUES (1)');
            abort_hidden($nz, $hook);
            $e = raises(fn() => $nz->query('COMMIT'));
            check($host, $e !== null && stripos($e->getMessage(), 'COMMIT ignored') !== false
                  && $e->getSqlState() === '40000', 'COMMIT ignored by NPS gives 40000: ' . msg($e));
            check($host, $nz->transactionStatus() === SmartWire::TX_IDLE, 'the state is TX_IDLE');
            check($host, $count() === '0', 'second session: 0 rows (nothing committed)');

            // 2. The same through queryMulti(), COMMIT first. (A statement
            // before the COMMIT gets "*ABORT STATE*", and that first error,
            // 25P02, is the one that the call reports.)
            $nz->query('BEGIN');
            $nz->query('INSERT INTO SW286_T VALUES (2)');
            abort_hidden($nz, $hook);
            $e = raises(fn() => $nz->queryMulti('COMMIT; SELECT 2'));
            check($host, $e !== null && $e->getSqlState() === '40000', 'queryMulti with the ignored COMMIT gives 40000: ' . msg($e));
            check($host, $nz->transactionStatus() === SmartWire::TX_IDLE, 'the state is TX_IDLE');
            check($host, $count() === '0', 'second session: 0 rows');

            // 3. The library guard (no hook): COMMIT of a failed transaction.
            $nz->query('BEGIN');
            $nz->query('INSERT INTO SW286_T VALUES (3)');
            raises(fn() => $nz->query('SELECT * FROM SW286_NOSUCH'));
            $e = raises(fn() => $nz->query('INSERT INTO SW286_T VALUES (4)'));
            check($host, $e !== null && $e->getSqlState() === '25P02', 'a statement in the failed transaction gives 25P02: ' . msg($e));
            $e = raises(fn() => $nz->query('COMMIT'));
            check($host, $e !== null && $e->getSqlState() === '40000', 'the guard COMMIT gives 40000: ' . msg($e));
            check($host, $count() === '0', 'second session: 0 rows');

            // 4. A good COMMIT still commits.
            $nz->query('BEGIN');
            $nz->query('INSERT INTO SW286_T VALUES (5)');
            $nz->query('COMMIT');
            check($host, $count() === '1', 'a good COMMIT commits (1 row)');
        } finally {
            raises(fn() => $nz->query('ROLLBACK'));
            $nz->execute('DROP TABLE SW286_T');
        }
        $r = $nz->query("SELECT COUNT(*) AS N FROM _V_TABLE WHERE TABLENAME = 'SW286_T'");
        check($host, $r === [['N' => '0']], 'SW286_T is dropped');
        $nz2->close();
        $nz->close();
    } catch (\Throwable $e) {
        check($host, false, 'run: ' . get_class($e) . ': ' . $e->getMessage());
    }
}
echo "passed $pass_n, failed $fail_n\n";
exit($fail_n ? 1 : 0);
