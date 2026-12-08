<?php
/*
 * Offline test for #280: a bound float must reach the server as a text that
 * reads back as the same float, whatever the ini settings are.
 *
 * Before the fix, paramText() used (string) $p. PHP renders a float with the
 * 'precision' ini setting (14 by default), so 1.2345678901234567 was sent as
 * '1.2345678901235' and 0.30000000000000004 as '0.3': a different number was
 * stored with no error. NAN, INF and -INF have no NPS numeric literal, so the
 * driver must refuse them before it sends anything.
 *
 * A forked fake appliance on 127.0.0.1 answers each SQL text with
 * "INSERT 0 1" and writes the text to a log, so the test sees the exact text
 * that went on the wire.
 *
 * Needs ext-ffi, ext-pcntl and a built libsmartwire: SMARTWIRE_LIB, or
 * ../../smartwire-c/build/libsmartwire.so (`make -C smartwire-c all`).
 * Run: php -d ffi.enable=1 smartwire-php/test/float_param_280_test.php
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

$lib = getenv('SMARTWIRE_LIB') ?: __DIR__ . '/../../smartwire-c/build/libsmartwire.so';
if (!is_file($lib)) {
    fwrite(STDERR, "FAIL: libsmartwire not found at $lib; run `make -C smartwire-drivers/smartwire-c all` or set SMARTWIRE_LIB\n");
    exit(1);
}
if (!function_exists('pcntl_fork')) {
    fwrite(STDERR, "FAIL: ext-pcntl is required for the fake server\n");
    exit(1);
}

/* ---- frames: [type][4-byte marker][int32 body length][body] ---- */
function fr(string $type, string $body = ''): string
{
    return $type . "\xFF\xFF\xFF\xFF" . pack('N', strlen($body)) . $body;
}
function read_n($s, int $n): string
{
    $out = '';
    while (strlen($out) < $n) {
        $chunk = fread($s, $n - strlen($out));
        if ($chunk === false || $chunk === '') {
            throw new RuntimeException('client closed');
        }
        $out .= $chunk;
    }
    return $out;
}

/* Fake appliance for one connection; appends each SQL text it receives to $log. */
function fake_server($srv, string $log): void
{
    $s = stream_socket_accept($srv, 10);
    if (!$s) exit(2);
    for (;;) {                                    // handshake: 'N' to each step
        $len = unpack('N', read_n($s, 4))[1];
        $p = read_n($s, $len - 4);
        if (unpack('n', substr($p, 0, 2))[1] === 1000) break;
        fwrite($s, 'N');
    }
    fwrite($s, "R\0\0\0\0" . fr('Z'));            // AUTH_REQ_OK + ready
    try {
        for (;;) {
            read_n($s, 5);                        // 'P' + 4-byte marker
            $sql = '';
            while (($ch = read_n($s, 1)) !== "\0") $sql .= $ch;
            file_put_contents($log, $sql . "\n", FILE_APPEND);
            $answer = str_starts_with($sql, 'INSERT') ? fr('C', "INSERT 0 1\0") : '';
            fwrite($s, $answer . fr('Z'));
        }
    } catch (RuntimeException $e) {
        exit(0);                                  // client closed
    }
}
function log_lines(string $log): array
{
    return is_file($log) ? explode("\n", rtrim(file_get_contents($log), "\n")) : [];
}

$srv = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
if (!$srv) throw new RuntimeException($errstr);
$port = (int) substr(strrchr(stream_socket_get_name($srv, false), ':'), 1);
$log = sys_get_temp_dir() . '/swp280_' . getmypid() . '_' . $port . '.log';
@unlink($log);
$pid = pcntl_fork();
if ($pid === 0) {
    fake_server($srv, $log);
}
fclose($srv);
$nz = SmartWire::connect('127.0.0.1', 'DB', 'u280', 'dummy', $port, 0, $lib);

// The rendering must not depend on these settings: set them low on purpose.
ini_set('precision', '5');
ini_set('serialize_precision', '5');

try {
    /* ---- 1. the exact text that the server receives ---- */
    $cases = [
        [1.2345678901234567, '1.2345678901234567'],
        [0.30000000000000004, '0.30000000000000004'],
        [0.1, '0.1'],
        [-2.5, '-2.5'],
        [3.0, '3'],                               // an integer column accepts '3'
        [1500.0, '1500'],
        [123456789012345.0, '123456789012345'],
        [0.0001, '0.0001'],
        [0.0, '0'],
        [-0.0, '-0'],
        [1e15, '1.0E+15'],
        [1e-5, '1.0E-5'],
        [1.5e300, '1.5E+300'],
        [PHP_FLOAT_MAX, '1.7976931348623157E+308'],
        [-PHP_FLOAT_MIN, '-2.2250738585072014E-308'],
        [5e-324, '5.0E-324'],                     // the smallest subnormal
    ];
    foreach ($cases as [$v, $want]) {
        $before = count(log_lines($log));
        $e = null;
        try {
            $nz->queryParams('INSERT INTO SW280_T VALUES (?)', [$v]);
        } catch (SmartWireException $t) {
            $e = $t;
        }
        $sent = array_slice(log_lines($log), $before);
        // Name the value by its exact text: var_export() obeys the low
        // serialize_precision set above.
        $label = sprintf('%.17e', $v);
        check($e === null && $sent === ["INSERT INTO SW280_T VALUES ('$want')"],
              "float $label is sent as '$want' (sent: " . json_encode($sent) . ($e ? ', ' . $e->getMessage() : '') . ')');
        check((float) $want === $v, "'$want' reads back as $label");
    }
    // An int and a numeric string do not change.
    $before = count(log_lines($log));
    $nz->queryParams('INSERT INTO SW280_T VALUES (?, ?)', [PHP_INT_MAX, '1.23456789012345678901']);
    check(array_slice(log_lines($log), $before)
              === ["INSERT INTO SW280_T VALUES ('9223372036854775807', '1.23456789012345678901')"],
          'an int and a numeric string are sent unchanged');

    /* ---- 2. NAN, INF and -INF are refused before the send ---- */
    foreach (['NAN' => NAN, 'INF' => INF, '-INF' => -INF] as $name => $v) {
        $before = count(log_lines($log));
        $e = null;
        try {
            $nz->queryParams('INSERT INTO SW280_T VALUES (?, ?)', ['x', $v]);
        } catch (\Throwable $t) {
            $e = $t;
        }
        check($e instanceof SmartWireException && str_contains($e->getMessage(), 'parameter 2')
              && str_contains($e->getMessage(), 'finite'),
              "$name is refused (" . ($e ? get_class($e) . ': ' . $e->getMessage() : 'no error') . ')');
        check(array_slice(log_lines($log), $before) === [], "$name sends nothing");
    }
    check($nz->queryParams('INSERT INTO SW280_T VALUES (?)', [0.5]) === [] && $nz->updateCount() === 1,
          'the connection works after a refusal');
} finally {
    $nz->close();
    pcntl_waitpid($pid, $status);
    @unlink($log);
}

/* ---- 3. many random floats read back exactly (the renderer only) ---- */
$render = new \ReflectionMethod(SmartWire::class, 'paramText');
$render->setAccessible(true);
$bad = [];
for ($i = 0; $i < 20000 && count($bad) < 5; $i++) {
    $v = unpack('E', random_bytes(8))[1];
    if (!is_finite($v)) {
        continue;
    }
    $s = $render->invoke(null, $v, 0);
    if ((float) $s !== $v || !preg_match('/^-?\d+(\.\d+)?(E[+-]\d+)?$/', $s)) {
        $bad[] = sprintf("%.17e", $v) . " -> $s";
    }
}
check($bad === [], 'random floats render as a numeric literal that reads back exactly ' . json_encode($bad));

if ($failed) {
    fwrite(STDERR, "$failed check(s) FAILED\n");
    exit(1);
}
echo "ALL OK\n";
