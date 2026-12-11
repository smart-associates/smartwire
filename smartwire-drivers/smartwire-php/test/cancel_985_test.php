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

    // A cancel that cannot be sent throws; it never reads as "nothing to
    // cancel". Stop the listener: the CancelRequest connect is refused. The
    // child that serves this connection lives on and ends the statement.
    $err = null;
    $sent = null;
    try {
        foreach ($nz->stream('SELECT N FROM I985_BIG') as $row) {
            if ($sent === null) {
                exec('kill -9 ' . $pid);
                pcntl_waitpid($pid, $status);
                $sent = 'x';
                try { $sent = $nz->cancel(); } catch (SmartWireException $err) { }
            }
        }
    } catch (SmartWireException $e) {
        // the server ends the statement with its cancel text after 5 s
    }
    check($err !== null && str_starts_with($err->getMessage(), 'cancel failed: '),
          'a cancel that cannot be sent throws "cancel failed" (' . ($err ? $err->getMessage() : var_export($sent, true)) . ')');

    $nz->close();
    $e = null;
    try { $nz->cancel(); } catch (SmartWireException $e) { }
    check($e !== null && $e->getMessage() === 'connection closed', 'cancel() after close() throws "connection closed"');
} finally {
    fake_stop($pid, $log);
}
fake_done();
