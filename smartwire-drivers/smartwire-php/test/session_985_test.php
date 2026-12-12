<?php
/*
 * (#985) Offline test of the session settings parameter of connect():
 * SmartWire::connect(..., session: ['client_application_name' => 'x']).
 * libsmartwire (#981) checks every name and value against the catalog
 * session-settings.json before any network I/O, and runs one SET for each
 * setting after the login bootstrap. SET CLIENT_VERSION stays the first
 * statement of the session (#1024). A library older than 0.2.12 would
 * ignore the field in silence, so the binding refuses it.
 * Run: php -d ffi.enable=1 smartwire-php/test/session_985_test.php
 */
require_once __DIR__ . '/fake_nps_985.php';

use SmartAssociates\SmartWire\SmartWire;
use SmartAssociates\SmartWire\SmartWireException;

$lib = fake_lib();
[$port, $pid, $log] = fake_start(fn(string $sql) => fr_z());

function logins(string $log): int
{
    return count(array_keys(fake_lines($log), 'LOGIN'));
}

try {
    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u985', 'pw', $port, 0, $lib, session: [
        'client_application_name' => "O'Brien app",
        'show_deleted_records' => false,
        'inlist_threshold' => 7,
        'query_timeout' => 30,
    ]);
    $all = fake_sql($log, true);
    check(($all[0] ?? '') === "SET CLIENT_VERSION = 'Release 12.0.5.0'",
          'SET CLIENT_VERSION is the first statement of the session (' . ($all[0] ?? 'none') . ')');
    $sets = fake_sql($log);
    sort($sets);
    check($sets === ["SET CLIENT_APPLICATION_NAME TO 'O''Brien app'", 'SET INLIST_THRESHOLD TO 7',
                     'SET SHOW_DELETED_RECORDS TO FALSE'],
          'one SET per setting, the quote doubled, false as FALSE, no SET for query_timeout ('
          . implode(' | ', $sets) . ')');
    $nz->close();

    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u985', 'pw', $port, 0, $lib);
    check(count(fake_sql($log)) === 3, 'no session parameter: no extra statement');
    $nz->close();

    // Refusals before any network I/O: the server sees no new login.
    $before = logins($log);
    $cases = [
        'unknown name' => [['no_such_setting' => '1'], 'unknown session setting'],
        'bad value' => [['priority' => 'TOP'], 'priority'],
        'NUL in a value' => [['client_user_id' => "a\0b"], 'NUL byte'],
        'list, not names' => [['client_user_id'], 'session'],
        'array value' => [['client_user_id' => ['a']], 'session'],
        'infinite float' => [['factrel_size_threshold' => INF], 'session'],
    ];
    foreach ($cases as $what => [$session, $needle]) {
        $e = null;
        try {
            SmartWire::connect('127.0.0.1', 'DB', 'u985', 'pw', $port, 0, $lib, session: $session);
        } catch (SmartWireException $e) {
        }
        check($e !== null && stripos($e->getMessage(), $needle) !== false,
              "$what: connect() throws (" . ($e ? $e->getMessage() : 'no exception') . ')');
    }
    usleep(100000);
    check(logins($log) === $before, 'the refused connects opened no session');

    // A float value binds with the exact float text.
    $nz = SmartWire::connect('127.0.0.1', 'DB', 'u985', 'pw', $port, 0, $lib,
                             session: ['factrel_size_threshold' => 1500.5]);
    $sent = fake_sql($log);
    $last = (string) end($sent);
    check(str_starts_with($last, 'SET FACTREL_SIZE_THRESHOLD TO ')
          && (float) substr($last, strlen('SET FACTREL_SIZE_THRESHOLD TO ')) === 1500.5,
          "a float value reaches the server exactly ($last)");
    $nz->close();
} finally {
    fake_stop($pid, $log);
}

/* A 0.2.11 library has no smartwire_begin() and ignores smartwire_opts.session.
 * The stub exports every other CDEF name; FFI only resolves the symbols. The
 * binding must refuse it with the error that names 0.2.12. */
$cdef = (new ReflectionClassConstant(SmartWire::class, 'CDEF'))->getValue();
preg_match_all('/\b(smartwire_[a-z0-9_]+)\s*\(/', $cdef, $fm);
$src = 'const char *smartwire_libversion(void) { return "0.2.11"; }' . "\n";
foreach (array_unique($fm[1]) as $n) {
    if ($n !== 'smartwire_libversion' && $n !== 'smartwire_begin') {
        $src .= "void $n(void) {}\n";
    }
}
$stubDir = sys_get_temp_dir() . '/swp985_stub_' . getmypid();
@mkdir($stubDir, 0700);
file_put_contents("$stubDir/stub.c", $src);
exec('cc -shared -fPIC -o ' . escapeshellarg("$stubDir/lib0211.so") . ' ' . escapeshellarg("$stubDir/stub.c") . ' 2>&1', $out, $rc);
check($rc === 0, 'build the 0.2.11 stub');
// A new process: this one has already bound the real library.
$php = escapeshellarg(PHP_BINARY);
$code = 'require ' . var_export(__DIR__ . '/../src/SmartWire.php', true) . ';'
      . 'try { SmartAssociates\SmartWire\SmartWire::connect("127.0.0.1", "DB", "u", "p", 1, 0, '
      . var_export("$stubDir/lib0211.so", true) . ', session: ["client_user_id" => "x"]); echo "CONNECTED"; }'
      . ' catch (Throwable $e) { echo $e->getMessage(); }';
$msg = shell_exec("$php -d ffi.enable=1 -r " . escapeshellarg($code) . ' 2>&1');
check(str_contains($msg, 'is too old') && str_contains($msg, 'version 0.2.11')
      && str_contains($msg, 'no smartwire_begin()') && str_contains($msg, '0.2.12 or later'),
      "a 0.2.11 library is refused before it can ignore the session settings ($msg)");
@unlink("$stubDir/lib0211.so");
@unlink("$stubDir/stub.c");
@rmdir($stubDir);

fake_done();
