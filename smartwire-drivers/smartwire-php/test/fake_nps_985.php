<?php
/*
 * (#985) A shared fake NPS appliance for the offline PHP tests of #985.
 * fake_start($answer) forks a server on 127.0.0.1 that serves each
 * connection in its own child. $answer(string $sql) gives the bytes of the
 * answer (or a list of parts; null in the list = wait until a cancel
 * arrives, at most 5 s; a Closure in the list gets the socket, for an
 * external-table exchange). The server writes each SQL text it receives
 * to the log ("SQL <text>") and each CancelRequest ("CANCEL ok"), so a test
 * can check what was sent and in which order.
 *
 * Needs ext-ffi, ext-pcntl and a built libsmartwire: SMARTWIRE_LIB, or
 * ../../smartwire-c/build/libsmartwire.so (`make -C smartwire-c all`).
 */
require_once __DIR__ . '/../src/SmartWire.php';

const FAKE_PID = 4242;
const FAKE_KEY = 777;

$GLOBALS['failed'] = 0;
function check(bool $ok, string $what): void
{
    if ($ok) {
        echo "ok $what\n";
    } else {
        fwrite(STDERR, "FAIL: $what\n");
        $GLOBALS['failed']++;
    }
}

function fake_lib(): string
{
    $lib = getenv('SMARTWIRE_LIB') ?: __DIR__ . '/../../smartwire-c/build/libsmartwire.so';
    if (!is_file($lib)) {
        fwrite(STDERR, "FAIL: libsmartwire not found at $lib; run `make -C smartwire-drivers/smartwire-c all` or set SMARTWIRE_LIB\n");
        exit(1);
    }
    if (!function_exists('pcntl_fork')) {
        fwrite(STDERR, "FAIL: ext-pcntl is required for the fake server\n");
        exit(1);
    }
    return $lib;
}

/* ---- frames: [type][4-byte marker][int32 body length][body] ---- */
function fr(string $type, string $body = ''): string
{
    return $type . "\xFF\xFF\xFF\xFF" . pack('N', strlen($body)) . $body;
}
function fr_s(string $type, string $s): string { return fr($type, $s . "\0"); }
function fr_z(): string { return fr('Z'); }

/**
 * A row descriptor and data rows. $cols is [[name, oid], ...]; $rows holds
 * lists of ?string (null = SQL NULL). The descriptor has no 'P' frame
 * before it when $withP is false (a later statement of a multi answer).
 */
function fr_rows(array $cols, array $rows, bool $withP = true): string
{
    $t = pack('n', count($cols));
    foreach ($cols as [$name, $oid]) {
        $t .= $name . "\0" . pack('N', $oid) . str_repeat("\0", 7);
    }
    $out = ($withP ? fr_s('P', 'blank') : '') . fr('T', $t);
    foreach ($rows as $row) {
        $bits = '';
        $body = '';
        $n = count($row);
        $bytes = array_fill(0, intdiv($n + 7, 8), 0);
        foreach ($row as $i => $v) {
            if ($v !== null) {
                $bytes[intdiv($i, 8)] |= 0x80 >> ($i % 8);
                $body .= pack('N', strlen($v) + 4) . $v;
            }
        }
        foreach ($bytes as $b) $bits .= chr($b);
        $out .= fr('D', $bits . $body);
    }
    return $out;
}

/** A complete SELECT answer up to and with 'Z'. */
function fr_select(array $cols, array $rows): string
{
    return fr_rows($cols, $rows) . fr_s('C', 'SELECT') . fr_z();
}

/** A command answer ("INSERT 0 1", "BEGIN") up to and with 'Z'. */
function fr_cmd(string $tag): string
{
    return fr_s('C', $tag) . fr_z();
}

function fr_err(string $text): string
{
    return fr_s('E', "ERROR:  $text\n") . fr_z();
}

function fake_read_n($s, int $n): string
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

function fake_serve($s, callable $answer, string $log, string $flag, bool $sendKey = true): void
{
    $h = fake_read_n($s, 4);
    if (unpack('N', $h)[1] === 16) {                     // CancelRequest
        $v = unpack('Ncode/Npid/Nkey', fake_read_n($s, 12));
        $ok = $v['code'] === 80877102 && $v['pid'] === FAKE_PID && $v['key'] === FAKE_KEY;
        if ($ok) touch($flag);
        file_put_contents($log, 'CANCEL ' . ($ok ? 'ok' : 'badkey') . "\n", FILE_APPEND);
        return;                                          // close = the cancel is applied
    }
    $len = unpack('N', $h)[1];
    for (;;) {                                           // login: 'N' to each step
        $p = fake_read_n($s, $len - 4);
        if (unpack('n', substr($p, 0, 2))[1] === 1000) break;
        fwrite($s, 'N');
        $len = unpack('N', fake_read_n($s, 4))[1];
    }
    fwrite($s, "R\0\0\0\0" . ($sendKey ? fr('K', pack('N2', FAKE_PID, FAKE_KEY)) : '') . fr_z());
    file_put_contents($log, "LOGIN\n", FILE_APPEND);
    for (;;) {
        fake_read_n($s, 5);                              // 'P' + 4-byte marker
        $sql = '';
        while (($ch = fake_read_n($s, 1)) !== "\0") $sql .= $ch;
        file_put_contents($log, 'SQL ' . str_replace("\n", '\n', $sql) . "\n", FILE_APPEND);
        $a = $answer($sql);
        foreach (is_array($a) ? $a : [$a] as $part) {
            if ($part instanceof \Closure) {              // (B2) a step that reads from the client too
                $part($s);
                continue;
            }
            if ($part === null) {                        // wait for a cancel, at most 5 s
                $end = microtime(true) + 5;
                while (microtime(true) < $end && !file_exists($flag)) usleep(5000);
                @unlink($flag);
                continue;
            }
            fwrite($s, $part);
        }
    }
}

/**
 * Start the fake appliance. Returns [port, server pid, log path]. Call
 * fake_stop() at the end. With $sendKey false the login sends no cancel key
 * ('K'), so the client cannot cancel.
 */
function fake_start(callable $answer, bool $sendKey = true): array
{
    $dir = sys_get_temp_dir() . '/swp985_' . getmypid() . '_' . mt_rand();
    @mkdir($dir, 0700);
    $log = "$dir/log";
    $flag = "$dir/cancel";
    touch($log);
    $srv = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
    if (!$srv) throw new RuntimeException($errstr);
    $port = (int) substr(strrchr(stream_socket_get_name($srv, false), ':'), 1);
    $pid = pcntl_fork();
    if ($pid === 0) {
        pcntl_alarm(60);
        for (;;) {
            $s = @stream_socket_accept($srv, 60);
            if (!$s) exit(0);
            if (pcntl_fork() === 0) {
                fclose($srv);
                try { fake_serve($s, $answer, $log, $flag, $sendKey); } catch (RuntimeException $e) { }
                exit(0);
            }
            fclose($s);
        }
    }
    fclose($srv);
    return [$port, $pid, $log];
}

function fake_stop(int $pid, string $log): void
{
    exec('kill -9 ' . $pid . ' 2>/dev/null');     // a test may have stopped it already
    pcntl_waitpid($pid, $status);
    $dir = dirname($log);
    @unlink($log);
    @unlink("$dir/cancel");
    @rmdir($dir);
}

/** The SQL texts that the server received, in order, without the session bootstrap. */
function fake_sql(string $log, bool $all = false): array
{
    $out = [];
    foreach (file($log, FILE_IGNORE_NEW_LINES) as $l) {
        if (str_starts_with($l, 'SQL ')) {
            $sql = substr($l, 4);
            // The library bootstrap after each login: CLIENT_VERSION, the
            // encoding and the date style.
            if (!$all && (str_starts_with($sql, 'SET CLIENT_VERSION')
                          || stripos($sql, 'set nz_encoding') === 0
                          || stripos($sql, 'set datestyle') === 0)) continue;
            $out[] = $sql;
        }
    }
    return $out;
}

function fake_lines(string $log): array
{
    return file($log, FILE_IGNORE_NEW_LINES);
}

function fake_done(): void
{
    if ($GLOBALS['failed']) {
        fwrite(STDERR, $GLOBALS['failed'] . " FAILED\n");
        exit(1);
    }
    echo "ALL OK\n";
}
