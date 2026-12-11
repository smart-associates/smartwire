<?php
/*
 * Live E2E for #985 through the PHP binding: session settings, the
 * transaction methods, prepared statements, batches, streams with
 * parameters, typed values, the PDO classes and cancel(). Objects:
 * I985_T and I985_BIG, dropped at the end.
 *
 * Hosts and the login come from the environment, so no lab address or
 * password is committed:
 *   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
 *   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... \
 *   SMARTWIRE_CANCEL_HOSTS="hostB" \
 *   php -d ffi.enable=1 smartwire-php/test/live_985_e2e.php
 * The cancel part runs only on the hosts in SMARTWIRE_CANCEL_HOSTS: a cancel
 * during row delivery on NPS 7.2 is under investigation (#1045), so never
 * name a 7.2 host there. The PDO part needs ext-pdo.
 */
require __DIR__ . '/../src/SmartWire.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;
use SmartAssociates\SmartWire\SmartWirePDO;

$hosts = array_filter(explode(',', (string) getenv('SMARTWIRE_TEST_HOSTS')));
$cancelHosts = array_filter(explode(',', (string) getenv('SMARTWIRE_CANCEL_HOSTS')));
$user = (string) getenv('SMARTWIRE_TEST_USER');
$pass = (string) getenv('SMARTWIRE_TEST_PASSWORD');
$db = (string) getenv('SMARTWIRE_TEST_DB');
if (!$hosts || $user === '' || $pass === '' || $db === '') {
    echo "set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD and _DB\n";
    exit(2);
}
$lib = getenv('SMARTWIRE_LIB') ?: __DIR__ . '/../../smartwire-c/build/libsmartwire.so';

$fail_n = 0;
function check(string $label, bool $ok, string $what): void
{
    global $fail_n;
    if (!$ok) $fail_n++;
    echo "[$label] " . ($ok ? 'ok' : 'FAIL') . " $what\n";
}
function err(callable $f): ?Throwable
{
    try { $f(); } catch (Throwable $e) { return $e; }
    return null;
}

foreach ($hosts as $hi => $host) {
    $L = 'host' . ($hi + 1);         // no host name in the output
    try {
        $nz = SmartWire::connect($host, $db, $user, $pass, 5480, 0, $lib,
                                 session: ['time_zone' => 'Europe/Warsaw', 'client_application_name' => 'I985']);
    } catch (SmartWireException $e) {
        check($L, false, 'login: ' . $e->getMessage());
        continue;
    }
    check($L, true, 'login with session settings');
    $nz->queryMulti('SHOW CLIENT_VERSION');
    $n = $nz->notices();
    check($L, str_contains((string) end($n), 'Release 12.0.5.0'), 'SHOW CLIENT_VERSION: ' . trim((string) end($n)));
    $nz->queryMulti('SHOW TIME ZONE');
    $n = $nz->notices();
    check($L, stripos((string) end($n), 'Europe/Warsaw') !== false, 'session time_zone applied: ' . trim((string) end($n)));
    $e = err(fn() => SmartWire::connect($host, $db, $user, $pass, 5480, 0, $lib, session: ['no_such' => '1']));
    check($L, $e instanceof SmartWireException && str_contains($e->getMessage(), 'unknown session setting'),
          'an unknown session setting is refused');

    try {
        try { $nz->execute('DROP TABLE I985_T IF EXISTS'); } catch (SmartWireException $e) {}
        $nz->execute('CREATE TABLE I985_T (N INTEGER, S VARCHAR(20)) DISTRIBUTE ON RANDOM');

        /* transactions */
        $nz->beginTransaction();
        $nz->execute("INSERT INTO I985_T VALUES (100, 'rolled back')");
        $nz->rollBack();
        check($L, $nz->query('SELECT COUNT(*) AS C FROM I985_T')[0]['C'] === '0', 'rollBack() undid the INSERT');
        $r = $nz->transaction(fn(SmartWire $c) => $c->execute("INSERT INTO I985_T VALUES (1, 'one')"));
        check($L, $r === 1 && $nz->query('SELECT COUNT(*) AS C FROM I985_T')[0]['C'] === '1', 'transaction() committed');
        $e = err(fn() => $nz->transaction(function (SmartWire $c) {
            $c->execute("INSERT INTO I985_T VALUES (2, 'gone')");
            throw new RuntimeException('boom');
        }));
        check($L, $e instanceof RuntimeException && $nz->query('SELECT COUNT(*) AS C FROM I985_T')[0]['C'] === '1',
              'transaction() rolled back on an exception');
        $nz->beginTransaction();
        $e = err(fn() => $nz->beginTransaction());
        check($L, $e instanceof SmartWireException && $e->getSqlState() === '25001', 'nested BEGIN: 25001');
        err(fn() => $nz->query('SELECT 1/0'));
        check($L, $nz->transactionStatus() === SmartWire::TX_FAILED, 'a server error fails the transaction');
        $e = err(fn() => $nz->commit());
        check($L, $e instanceof SmartWireException && $e->getSqlState() === '40000' && !$nz->inTransaction(),
              'commit() of the failed transaction: 40000, rolled back');
        $e = err(fn() => $nz->commit());
        check($L, $e instanceof SmartWireException && $e->getSqlState() === '25P01', 'commit() with no transaction: 25P01');

        /* prepared statements and batches */
        $counts = $nz->executeBatch('INSERT INTO I985_T VALUES (?, ?)', [[2, "O'Brien"], [3, null], [4, 'four']]);
        check($L, $counts === [1, 1, 1], 'executeBatch() counts ' . json_encode($counts));
        $st = $nz->prepare('SELECT S FROM I985_T WHERE N = ?');
        check($L, $st->query([2]) === [['S' => "O'Brien"]] && $st->query([3]) === [['S' => null]],
              'prepared SELECT reads the batch values (quote, NULL)');
        $e = err(fn() => $nz->executeBatch('INSERT INTO I985_T VALUES (?, ?)', [[5, 'a'], ['x', 'b'], [6, 'c']]));
        check($L, $e instanceof SmartWireException && $e->getFailedSet() === 2
              && $nz->query('SELECT COUNT(*) AS C FROM I985_T')[0]['C'] === '4',
              'a failed set: getFailedSet() = 2, every set rolled back (' . ($e ? $e->getMessage() : 'none') . ')');
        $rows = iterator_to_array($nz->stream('SELECT N FROM I985_T WHERE N > ? ORDER BY N', [2]), false);
        check($L, array_column($rows, 'N') === ['3', '4'], 'stream() with a parameter');

        /* typed values */
        $nz->setTypedFetch(true);
        $t = $nz->query("SELECT 7::INTEGER AS I, 9007199254740993::BIGINT AS B, 3::BYTEINT AS Y, TRUE AS T,"
            . " 1.5::DOUBLE PRECISION AS F, 12.50::NUMERIC(5,2) AS M, '2026-12-11'::DATE AS D,"
            . " '2026-12-11 10:20:30.5'::TIMESTAMP AS TS")[0];
        check($L, $t['I'] === 7 && $t['B'] === 9007199254740993 && $t['Y'] === 3 && $t['T'] === true && $t['F'] === 1.5
              && $t['M'] === '12.50' && $t['D'] instanceof DateTimeImmutable && $t['D']->format('Y-m-d') === '2026-12-11'
              && $t['TS']->format('Y-m-d H:i:s.u') === '2026-12-11 10:20:30.500000',
              'typed values without FROM: ' . json_encode(array_map(fn($v) => $v instanceof DateTimeImmutable ? $v->format('c u') : $v, $t)));
        $tt = $nz->query('SELECT N, S FROM I985_T WHERE N = 2')[0];
        check($L, $tt['N'] === 2 && $tt['S'] === "O'Brien", 'typed values from a table');
        $nz->setTypedFetch(false);

        /* PDO */
        if (class_exists(PDO::class)) {
            $pdo = new SmartWirePDO("smartwire:host=$host;port=5480;dbname=$db", $user, $pass,
                                    [SmartWirePDO::ATTR_LIB_PATH => $lib, PDO::ATTR_EMULATE_PREPARES => false]);
            $q = $pdo->prepare("SELECT N, S FROM I985_T WHERE S = :s OR N = :n ORDER BY N");
            $q->execute(['s' => "O'Brien", 'n' => 4]);
            $all = $q->fetchAll(PDO::FETCH_ASSOC);
            check($L, $all === [['N' => 2, 'S' => "O'Brien"], ['N' => 4, 'S' => 'four']], 'PDO named parameters, typed ints');
            check($L, $pdo->exec("INSERT INTO I985_T VALUES (10, " . $pdo->quote("it's") . ")") === 1, 'PDO exec() and quote()');
            $pdo->beginTransaction();
            $pdo->exec('DELETE FROM I985_T WHERE N = 10');
            $pdo->rollBack();
            check($L, (int) $pdo->query('SELECT COUNT(*) FROM I985_T WHERE N = 10')->fetchColumn() === 1, 'PDO rollBack()');
            $e = err(fn() => $pdo->query('SELECT * FROM I985_NO_SUCH_TABLE'));
            check($L, $e instanceof PDOException && $e->getCode() === '42P01', 'PDO error code 42P01 (' . ($e ? $e->getMessage() : 'none') . ')');
            $u = $pdo->prepare('SELECT N FROM I985_T ORDER BY N', [SmartWirePDO::ATTR_UNBUFFERED => true]);
            $u->execute();
            $first = $u->fetch(PDO::FETCH_NUM);
            $u->closeCursor();
            check($L, $first === [1] && $pdo->query('SELECT 1')->fetchColumn() === 1,
                  'PDO unbuffered: first row, closeCursor() drains, the connection takes the next statement');
            /* (#1057 review) */
            $ver = $pdo->getAttribute(PDO::ATTR_SERVER_VERSION);
            check($L, is_string($ver) && str_starts_with($ver, 'Release '), "PDO ATTR_SERVER_VERSION read at connect ($ver)");
            $pu = new SmartWirePDO("smartwire:host=$host;port=5480;dbname=$db", $user, $pass,
                                   [SmartWirePDO::ATTR_LIB_PATH => $lib, SmartWirePDO::ATTR_UNBUFFERED => true]);
            $ins = $pu->prepare('INSERT INTO I985_T SELECT N + 100, S FROM I985_T WHERE N IN (1, 4)');
            $ins->execute();
            $upd = $pu->prepare('UPDATE I985_T SET S = S WHERE N >= 1');
            $upd->execute();
            $sel = $pu->query('SELECT N FROM I985_T ORDER BY N');
            $sel->fetch();
            $verOpen = $pu->getAttribute(PDO::ATTR_SERVER_VERSION);
            check($L, $ins->rowCount() === 2 && $upd->rowCount() > 2 && $sel->closeCursor() === true && $verOpen === $ver,
                  'PDO unbuffered rowCount() keeps its own count (' . $ins->rowCount() . ', ' . $upd->rowCount()
                  . '); server version with an open result; closeCursor() true');
            $pu->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_SILENT);
            $e = err(fn() => $pu->commit());
            check($L, $e instanceof PDOException && $e->getMessage() === 'There is no active transaction',
                  'PDO commit() with no transaction throws also in ERRMODE_SILENT');
            check($L, $pu->getSmartWire()->queryResult('SELECT N FROM I985_T ORDER BY N')->getValues()[0][0] === '1',
                  'getSmartWire() keeps strings beside the PDO layer');
            $pu->exec('DELETE FROM I985_T WHERE N IN (101, 104)');
            $pu = null;
            $pdo = null;
        } else {
            check($L, false, 'PDO part: ext-pdo is not loaded');
        }

        /* cancel (NPS 11.2 only, see the header) */
        check($L, $nz->cancel() === false, 'cancel() with no statement running returns false');
        if (in_array($host, $cancelHosts, true)) {
            try { $nz->execute('DROP TABLE I985_BIG IF EXISTS'); } catch (SmartWireException $e) {}
            $nz->execute('CREATE TABLE I985_BIG (N INTEGER) DISTRIBUTE ON RANDOM');
            $nz->execute('INSERT INTO I985_BIG SELECT N FROM I985_T');
            for ($k = 0; $k < 6; $k++) {
                $nz->execute('INSERT INTO I985_BIG SELECT N FROM I985_BIG');
            }
            $seen = 0;
            $sent = null;
            $t0 = microtime(true);
            $e = err(function () use ($nz, &$seen, &$sent) {
                foreach ($nz->stream('SELECT A.N FROM I985_BIG A, I985_BIG B, I985_BIG C') as $row) {
                    if (++$seen === 1) {
                        $sent = $nz->cancel();
                    }
                }
            });
            $dt = round(microtime(true) - $t0, 2);
            check($L, $sent === true && $e instanceof SmartWireException && $e->getSqlState() === '57014',
                  "cancel() inside a stream: sent, 57014 after $seen rows in {$dt} s (" . ($e ? $e->getMessage() : 'no exception') . ')');
            check($L, $nz->query('SELECT 42 AS V') === [['V' => '42']], 'the connection stays usable after the cancel');
        } else {
            echo "[$L] skip cancel inside a stream: not in SMARTWIRE_CANCEL_HOSTS (#1045)\n";
        }
    } catch (Throwable $e) {
        check($L, false, 'unexpected ' . get_class($e) . ': ' . $e->getMessage());
    } finally {
        foreach (['I985_T', 'I985_BIG'] as $t) {
            try { $nz->execute("DROP TABLE $t IF EXISTS"); } catch (Throwable $e) { check($L, false, "drop $t: " . $e->getMessage()); }
        }
        $nz->close();
    }
}
echo $fail_n ? "$fail_n FAILED\n" : "ALL OK\n";
exit($fail_n ? 1 : 0);
