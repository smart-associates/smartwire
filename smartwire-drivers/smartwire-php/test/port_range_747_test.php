<?php
/*
 * Offline test for #747 through the PHP binding: a port outside 1..65535
 * is refused before any network I/O. Before the fix 70000 was dialled as
 * 4464 and a port of zero or less became 5480.
 *
 * The check runs before the library loads, so a wrong libPath proves the
 * order: a refused port never reaches the library. A listener on port 4464
 * (where 70000 wraps) must see no connection.
 * Run: php -d ffi.enable=1 smartwire-php/test/port_range_747_test.php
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

$srv = @stream_socket_server('tcp://127.0.0.1:4464', $en, $es);
if ($srv === false) {
    $srv = stream_socket_server('tcp://127.0.0.1:0', $en, $es);
}
stream_set_blocking($srv, false);

// #889: a library path inside a fresh temporary directory that is never created.
$missingLib = sys_get_temp_dir() . '/sw747_' . bin2hex(random_bytes(8)) . '/libsmartwire.so';

foreach ([70000, 65536, 0, -1, -5480] as $port) {
    foreach (['connect', 'connectKerberos'] as $m) {
        try {
            if ($m === 'connect') {
                SmartWire::connect('127.0.0.1', 'D', 'u', 'p', $port, 0, $missingLib);
            } else {
                SmartWire::connectKerberos('127.0.0.1', 'D', 'u', $port, 0, $missingLib);
            }
            check(false, "$m port $port: no error");
        } catch (SmartWireException $e) {
            check(strpos($e->getMessage(), "port must be an integer from 1 to 65535 (got $port)") === 0,
                  "$m port $port refused: " . $e->getMessage());
        } catch (\Throwable $e) {
            check(false, "$m port $port: " . get_class($e) . ': ' . $e->getMessage());
        }
    }
}
usleep(200000);
$c = @stream_socket_accept($srv, 0);
check($c === false, 'the listener saw no connection');
exit($failed ? 1 : 0);
