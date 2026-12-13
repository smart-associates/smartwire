<?php
/*
 * Offline test of the load rules of batch B2 that libsmartwire must keep,
 * through the PHP load (CATALOG-AND-LOAD.md 7.2 and the B2 brief). The PHP
 * layer cannot keep them alone: libsmartwire reads the protocol and serves
 * the files. This test FAILS with libsmartwire 0.2.12 and is NOT in the CI
 * step yet; it goes there with the C batch that adds the rules:
 *
 *   1. PARSER ABORT: when the bad rows reach MAXERRORS the server sends 'x',
 *      then 'e' (a log), 'E' and 'Z'. The library must read on to 'Z',
 *      raise the server error and keep the connection. libsmartwire 0.2.12
 *      sends a cancel, fails its drain at the 'e' frame and closes the
 *      socket mid-answer (on NPS 7.2 that can restart the appliance).
 *   2. FILE GUARD: during the load the server may read only the load's own
 *      file and write logs only into its work directory. A request for
 *      another file, or an unload, fails the load and serves nothing.
 *   3. SERVED: a load whose file the server never read is an error.
 *
 *     php -d ffi.enable=1 test/load_c_gaps_b2_test.php
 */
require_once __DIR__ . '/fake_nps_985.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireBadRowsException;
use SmartAssociates\SmartWire\SmartWireException;

function thrown(callable $f): ?Throwable
{
    try { $f(); } catch (Throwable $e) { return $e; }
    return null;
}

function fr_load(string $path): string
{
    return 'l' . "\0\0\0\0" . "\0\0\0\0" . $path . "\0" . pack('N', 1) . pack('N', 0) . pack('N', 16384);
}

function fr_log(string $dir, string $name, string $data): string
{
    return 'e' . "\0\0\0\0" . pack('N', strlen($dir) + 1) . $dir . "\0" . $name . "\0" . pack('N', 1)
         . pack('N', strlen($data)) . $data . pack('N', 0);
}

$tmp = sys_get_temp_dir() . '/swp_b2gap_' . getmypid();
@mkdir($tmp, 0700);
$GLOBALS['secret'] = "$tmp/secret.txt";
file_put_contents($GLOBALS['secret'], "SECRET-B2\n");
$GLOBALS['got'] = "$tmp/got";

function answer(string $sql)
{
    switch ($sql) {
        case 'SELECT version() AS version': return fr_select([['VERSION', 1043]], [['Release 11.2.1.10 [Build 300]']]);
        case 'SELECT identifier_case': return fr_select([['IDENTIFIER_CASE', 1043]], [['UPPERCASE']]);
        case 'SELECT CURRENT_SCHEMA': return fr_select([['CURRENT_SCHEMA', 1043]], [['ADMIN']]);
        case 'BEGIN': return fr_cmd('BEGIN');
        case 'COMMIT': return fr_cmd('COMMIT');
        case 'ROLLBACK': return fr_cmd('ROLLBACK');
    }
    if (str_contains($sql, '_v_relation_column')) {
        $cols = [['DATABASE', 1043], ['SCHEMA', 1043], ['RELATION', 1043], ['RELATION_TYPE', 1043], ['ATTNUM', 1043],
                 ['ATTNAME', 1043], ['FORMAT_TYPE', 1043], ['ATTNOTNULL', 1043], ['COLDEFAULT', 1043],
                 ['DESCRIPTION', 1043], ['ATTTYPID', 1043], ['ATTCOLLENG', 1043]];
        preg_match("/AND name = '([^']*)'/", $sql, $m);
        return fr_select($cols, [['DB', 'ADMIN', $m[1], 'TABLE', '1', 'ID', 'INTEGER', 'f', null, null, '23', '4']]);
    }
    if (str_starts_with($sql, 'INSERT INTO')) {
        preg_match("/EXTERNAL '([^']*)'/", $sql, $p);
        preg_match("/LOGDIR '([^']*)'/", $sql, $l);
        preg_match('/INSERT INTO "ADMIN"\."([^"]*)"/', $sql, $t);
        $read = function ($s) {
            fake_read_n($s, 4);
            $u = '';
            for (;;) {
                $k = unpack('N', fake_read_n($s, 4))[1];
                if ($k !== 1) break;
                $u .= fake_read_n($s, unpack('N', fake_read_n($s, 4))[1]);
            }
            file_put_contents($GLOBALS['got'], $u, FILE_APPEND);
        };
        switch ($t[1]) {
            case 'ABORT':
                return [fr_load($p[1]), $read, 'x' . "\0\0\0\0" . "\0\0\0\0",
                        fr_log($l[1], 'ABORT.DB', "Found bad records\n\n  1: 1(1) [1, INT4] bad integer, \"x\"\n"),
                        fr_s('E', "ERROR:  External Table : count of bad input rows reached maxerrors limit\n"), fr_z()];
            case 'OTHERFILE':
                return [fr_load($GLOBALS['secret']), $read, fr_cmd('INSERT 0 1')];
            case 'NOREAD':
                return fr_cmd('INSERT 0 1');
        }
    }
    return fr_select([['A', 1043]], []);
}

$lib = fake_lib();
[$port, $pid, $log] = fake_start('answer');
try {
    /* 1. PARSER ABORT */
    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u', 'pw', $port, 0, $lib);
    $e = thrown(fn() => $nz->loadRows('abort', [['x']]));
    check($e instanceof SmartWireBadRowsException && count($e->getBadRows()) === 1,
          "PARSER ABORT: 'x','e','E','Z' gives the bad-rows error with the logged row (" . ($e ? get_class($e) . ': ' . $e->getMessage() : 'none') . ')');
    check(!in_array('CANCEL ok', fake_lines($log), true), 'PARSER ABORT: no cancel is sent for an answer that ends by itself');
    $after = thrown(fn() => $nz->query('SELECT 1'));
    check($after === null, 'PARSER ABORT: the connection stays usable (' . ($after ? $after->getMessage() : 'ok') . ')');
    $nz->close();

    /* 2. FILE GUARD */
    @unlink($GLOBALS['got']);
    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u', 'pw', $port, 0, $lib);
    $e = thrown(fn() => $nz->loadRows('otherfile', [[1]]));
    check(!str_contains((string) @file_get_contents($GLOBALS['got']), 'SECRET-B2'), 'FILE GUARD: a request for another file serves nothing');
    check($e instanceof SmartWireException, 'FILE GUARD: the load fails (' . ($e ? $e->getMessage() : 'no error: the load read as a success') . ')');
    $nz->close();

    /* 3. SERVED */
    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u', 'pw', $port, 0, $lib);
    $e = thrown(fn() => $nz->loadRows('noread', [[1]]));
    check($e instanceof SmartWireException && str_contains($e->getMessage(), 'did not read'),
          'SERVED: a count from a file that the server never read is an error (' . ($e ? $e->getMessage() : 'no error') . ')');
    $nz->close();
} finally {
    fake_stop($pid, $log);
    exec('rm -rf ' . escapeshellarg($tmp));
}
fake_done();
