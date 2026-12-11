<?php
/*
 * (#985) Offline test of SmartWire::cancel(). PHP runs one call at a time,
 * so a statement runs while PHP code runs only inside a stream: the foreach
 * body of stream() can stop the statement. cancel() sends the NPS
 * CancelRequest through smartwire_cancel() (a new socket, the login key),
 * and the stream then throws the server error with SQLSTATE 57014. The
 * connection stays usable. With no statement running, cancel() sends
 * nothing and returns false.
 * Run: php -d ffi.enable=1 smartwire-php/test/cancel_985_test.php
 */
require_once __DIR__ . '/fake_nps_985.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;

$lib = fake_lib();

if (($argv[1] ?? '') === '--failed-send') {
    // The second process of the failed-send case (see below): open the
    // stream on the fake server of the first process, stop its listener,
    // cancel, and print what cancel() gave.
    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u985', 'pw', (int) $argv[2], 0, $lib);
    $got = null;
    try {
        foreach ($nz->stream('SELECT N FROM I985_BIG') as $row) {
            if ($got === null) {
                exec('kill -9 ' . (int) $argv[3]);
                usleep(200000);
                try {
                    $got = var_export($nz->cancel(), true);
                } catch (SmartWireException $e) {
                    $got = 'threw: ' . $e->getMessage();
                }
            }
        }
    } catch (SmartWireException $e) {
        // the server ends the statement with its cancel text after 5 s
    }
    echo $got ?? 'no row', "\n";
    exit(0);
}
$cols = [['N', 23]];
[$port, $pid, $log] = fake_start(function (string $sql) use ($cols) {
    if ($sql === 'SELECT N FROM I985_BIG') {
        // Two rows, then the server waits for the cancel and ends with
        // the NPS cancel text.
        return [fr_rows($cols, [['1'], ['2']]), null,
                fr_s('E', "ERROR:  Query was cancelled.\n") . fr_z()];
    }
    if ($sql === 'SELECT 42') {
        return fr_select([['V', 23]], [['42']]);
    }
    return fr_z();
});

try {
    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u985', 'pw', $port, 0, $lib);

    check($nz->cancel() === false, 'cancel() with no statement running returns false');
    check(!in_array('CANCEL ok', fake_lines($log), true), 'cancel() with no statement running sends nothing');

    $seen = [];
    $err = null;
    $sent = null;
    try {
        foreach ($nz->stream('SELECT N FROM I985_BIG') as $row) {
            $seen[] = $row['N'];
            if (count($seen) === 1) {
                $sent = $nz->cancel();
            }
        }
    } catch (SmartWireException $e) {
        $err = $e;
    }
    check($sent === true, 'cancel() inside the stream returns true (the request was sent)');
    check(in_array('CANCEL ok', fake_lines($log), true), 'the server got one CancelRequest with the login key');
    check($err !== null && str_contains($err->getMessage(), 'Query was cancelled'),
          'the stream throws the server cancel text (' . ($err ? $err->getMessage() : 'no exception') . ')');
    check($err !== null && $err->getSqlState() === '57014', 'the SQLSTATE is 57014 (' . ($err ? var_export($err->getSqlState(), true) : '-') . ')');
    check($seen === ['1', '2'], 'the rows before the cancel were given (' . implode(',', $seen) . ')');
    check($nz->query('SELECT 42') === [['V' => '42']], 'the connection stays usable after the cancel');

    // A cancel that cannot be sent never reads as "nothing to cancel".
    // Stop the listener: the CancelRequest connect is refused. The child
    // that serves the connection lives on and ends the statement.
    // (#1065, docs/session-settings.md 9.10.1 and 9.9.3) When rows are
    // already received, libsmartwire holds the cancel: cancel() returns
    // true, and the failed send of the held cancel is a WARNING on stderr.
    // When libsmartwire sends at once, cancel() throws "cancel failed".
    // The case runs in a second PHP process, so this test can read the
    // stderr of the library.
    $proc = proc_open([PHP_BINARY, '-d', 'ffi.enable=1', __FILE__, '--failed-send', (string) $port, (string) $pid],
                      [1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $pipes, null,
                      ['SMARTWIRE_LIB' => $lib, 'SMARTWIRE_SESSION_MACHINE_FILE' => '', 'SMARTWIRE_SESSION_USER_FILE' => '',
                       'PATH' => (string) getenv('PATH')]);
    $out = trim(stream_get_contents($pipes[1]));
    $errText = stream_get_contents($pipes[2]);
    proc_close($proc);
    pcntl_waitpid($pid, $status);
    $warned = str_contains($errText, 'WARNING - the cancel of the running statement was not');
    check(str_starts_with($out, 'threw: cancel failed: ') || ($out === 'true' && $warned),
          'a cancel that cannot be sent throws "cancel failed", or it is held and the failed send is a WARNING ('
          . $out . '; ' . trim(substr($errText, 0, 160)) . ')');
    check($out !== 'false', 'a cancel that cannot be sent never reads as "nothing to cancel"');

    // (docs/session-settings.md 9.6.1) A server that sent no cancel key:
    // cancel() while a statement runs must throw. It must never read as
    // "sent" or as "nothing to cancel".
    [$port2, $pid2, $log2] = fake_start(fn(string $sql) => $sql === 'SELECT N FROM I985_BIG'
        ? [fr_rows($cols, [['1'], ['2']]), fr_s('C', 'SELECT') . fr_z()] : fr_z(), false);
    $nk = SmartWire::connect('127.0.0.1', 'DB', 'u985', 'pw', $port2, 0, $lib);
    $got = [];
    foreach ($nk->stream('SELECT N FROM I985_BIG') as $row) {
        if ($got === []) {
            try {
                $got[] = var_export($nk->cancel(), true);
            } catch (SmartWireException $e) {
                $got[] = $e->getMessage();
            }
        }
    }
    check(str_starts_with($got[0] ?? '', 'cancel failed: '), 'cancel() with no cancel key throws "cancel failed" (' . ($got[0] ?? 'no row') . ')');
    check(!in_array('CANCEL ok', fake_lines($log2), true), 'no CancelRequest goes out without a key');
    $nk->close();
    fake_stop($pid2, $log2);

    $nz->close();
    $e = null;
    try { $nz->cancel(); } catch (SmartWireException $e) { }
    check($e !== null && $e->getMessage() === 'connection closed', 'cancel() after close() throws "connection closed"');
} finally {
    fake_stop($pid, $log);
}
fake_done();
