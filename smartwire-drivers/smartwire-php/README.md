# SmartAssociates\SmartWire - PHP driver for IBM® Netezza® (no ODBC)

Connect PHP to IBM Netezza (NPS) without the clunky PDO_ODBC bridge: a thin
FFI layer over **smartwire**, our open-source C client library. No ODBC driver
manager, no DSN, no compiled PHP extension - enable `ext-ffi`, install the
`smartwire` C library package, and query.

Verified live against classic **NPS 7.2** (MD5 auth) and current
**NPS 11.2** (SHA-256 auth).

## Requirements
- PHP 8.0 or later with `ext-ffi` (`ffi.enable=1` in php.ini, or
  `php -d ffi.enable=1`).
- libsmartwire 0.2.12 or later: the SmartWire C client library. The driver
  calls it through FFI. Composer does not install it. See
  [Install the C library](#install-the-c-library-libsmartwire).
- `ext-pdo` only for the class `SmartWirePDO`. The class `SmartWire` works
  without it.

## Install

### With Composer

```bash
composer require smart-associates/smartwire
```

Packagist reads the package from the mirror repository
[smart-associates/smartwire-php](https://github.com/smart-associates/smartwire-php).
A release workflow fills the mirror from the folder `smartwire-drivers/smartwire-php`
of [smart-associates/smartwire](https://github.com/smart-associates/smartwire).
Report an issue in smart-associates/smartwire.

For a tagged version, Composer installs the dist archive by default. It
holds `src/SmartWire.php`, `README.md`, `LICENSE` and `composer.json` only.
`vendor/autoload.php` loads every class of the driver (`SmartWire`,
`SmartWirePDO`, `SmartWireCatalog` and the others), so your script needs no
`require` of `SmartWire.php`.

### With the OS package

Install the `smartwire-php` package from the
[installers](https://github.com/smart-associates/smartwire/tree/main/installers)
(see [INSTALL.md](https://github.com/smart-associates/smartwire/blob/main/smartwire-drivers/smartwire-php/INSTALL.md)).
It puts the file at `/usr/local/lib/smartwire/SmartWire.php`. Start your
script with `require '/usr/local/lib/smartwire/SmartWire.php';`. The rpm and
deb packages also require the C library package.

### Install the C library (libsmartwire)

Composer installs PHP code only. Install libsmartwire with the `smartwire`
package of the platform installers. The files are in the
[installers](https://github.com/smart-associates/smartwire/tree/main/installers)
folder. `<version>` is the version in the file name.

| Platform | Command | Library file |
|---|---|---|
| RHEL, Rocky, Alma, Fedora | `sudo dnf install ./redhat_fedora-smartwire-<version>.rpm` | `/usr/local/lib/libsmartwire.so` |
| Ubuntu, Debian | `sudo apt install ./ubuntu_debian-smartwire-<version>.deb` | `/usr/local/lib/libsmartwire.so` |
| macOS 11 or later | `sudo installer -pkg macos-smartwire-<version>.pkg -target /` | `/usr/local/lib/libsmartwire.dylib` |

No Windows build of libsmartwire exists: the C library uses POSIX sockets
only.

The driver finds the library in this order:

1. The `libPath` argument of `SmartWire::connect()` or
   `SmartWire::connectKerberos()`, or the option `SmartWirePDO::ATTR_LIB_PATH`.
2. The environment variable `SMARTWIRE_LIB`, when it is set and not empty.
3. The first of these files that exists: `/usr/local/lib/libsmartwire.so`,
   `/usr/local/lib/libsmartwire.dylib`,
   `C:\Program Files\Smart Associates\Netezza\bin\smartwire.dll`.

When no file is found, `connect()` throws `SmartWireException` with the text
`libnz not found` and the list of paths. The first connect of a PHP process
loads the library. Later connects of the same process use that library and
ignore `libPath`. The driver binds every C function that it uses when it
loads the library. If the library has no such function, the first connect
throws `SmartWireException`. The text names the library path, the version
that the library reports (or "an unknown version"), the missing function and
the minimum version 0.2.12. The driver does not compare version numbers: an
older library that has every function loads.

## Quick start

```php
<?php
// Without Composer: require '/usr/local/lib/smartwire/SmartWire.php';
// With Composer:    require 'vendor/autoload.php';
use SmartAssociates\SmartWire\SmartWire;

$nz = SmartWire::connect('nps-host', 'DEVELOPMENT', 'admin', 'secret');

foreach ($nz->query('SELECT id, name FROM customers') as $row) {
    echo $row['ID'], ' ', $row['NAME'] ?? 'NULL', "\n";  // null = SQL NULL
}

// injection-safe '?' parameters (null entry = SQL NULL)
$nz->queryParams('SELECT * FROM customers WHERE name = ?', ["O'Brien"]);

$n = $nz->execute('UPDATE customers SET active = false');  // affected rows

$nz->close();
```

`connect()` takes an optional `securityLevel` (0 prefer unsecured, 2/3 TLS),
`libPath`, `localDataDir`, `sslVerify`, `sslRootCert`,
`requireForwardSecrecy`, `drainTimeoutMs` and `charVarcharEncoding`.
`connectKerberos()` takes the same options.

`localDataDir` turns on external-table file containment. The appliance names
the client file for each external-table load, unload and log transfer. With
`localDataDir` set, the driver refuses any such path that resolves outside
that directory. Set it when the network path to the appliance is not
trusted:

```php
$nz = SmartWire::connect('nps-host', 'DEVELOPMENT', 'admin', 'secret',
                         localDataDir: '/srv/nz-exchange');
```

`sslVerify` turns on TLS certificate verification (#88). The default (`null`,
or `'none'`) encrypts but does not verify, so an on-path attacker can present
any certificate. `'ca'` verifies the chain against `sslRootCert` or the system
trust store. `'full'` also checks the hostname. A stock appliance certificate
has no subjectAltName, so use `'ca'` with the appliance certificate from
`<data-dir>/security/server-cert.pem`. `'ca'`, `'full'` and `sslRootCert` also
require TLS: a cleartext answer to the TLS request fails the connect.

```php
$nz = SmartWire::connect('nps-host', 'DEVELOPMENT', 'admin', 'secret',
                         securityLevel: 3, sslVerify: 'ca',
                         sslRootCert: '/etc/smartwire/appliance.pem');
```

Offline test: `php -d ffi.enable=1 test/ssl_verify_test.php`.

## Encoding of CHAR and VARCHAR (#952)

NPS keeps CHAR, VARCHAR and VARFIXEDCHAR values in one byte per character.
The driver decodes these bytes as LATIN9 (ISO 8859-15) by default. Some
sites keep LATIN1 text, or the raw UTF-8 bytes of an application, in these
types. Set `charVarcharEncoding` to the encoding of your data. The driver
always returns PHP strings in UTF-8.

| Value (case is ignored) | Decode |
|---|---|
| `null` (default), `'latin9'`, `'latin-9'`, `'iso-8859-15'` | LATIN9 |
| `'latin1'`, `'latin'`, `'iso-8859-1'` | LATIN1 |
| `'utf8'`, `'utf-8'` | UTF-8 |

```php
$nz = SmartWire::connect('nps-host', 'DEVELOPMENT', 'admin', 'secret',
                         charVarcharEncoding: 'utf8');
```

- NCHAR and NVARCHAR are always UTF-8. The option does not change them.
  (#1005) Since 0.2.12, a value of these types whose bytes are not valid
  UTF-8 fails the statement under every option value. The message names
  the column, and `getSqlState()` gives `'22021'`. Before, the driver
  returned the bytes as they came, with no error.
- JSON, JSONB and JSONPATH follow `jsonEncoding`: see
  [Encoding of JSON, JSONB and JSONPATH](#encoding-of-json-jsonb-and-jsonpath-1063).
- Text rows of a statement with no FROM come in the session encoding,
  UTF-8. The option does not change them. (#1005) A text-row value that is
  not valid UTF-8 fails in the same way, with `'22021'`.
- An untyped literal with FROM (`SELECT 'abc' AS x FROM t`) comes in the
  database encoding, as VARCHAR does. The option decodes it.
- The decode error alone does not fail an open transaction. A server error
  that follows does.
- An unknown value throws at connect, before any network I/O.
- With `'utf8'`, a CHAR or VARCHAR value that is not valid UTF-8 fails the
  statement. The message names the column. `getSqlState()` gives `'22021'`.
  The value never becomes null, an empty string or a replacement character.
  The driver reads the server answer to its end first, so the connection
  stays usable. In `stream()`, the rows before the bad row arrive first.
- The option needs a libsmartwire that reads it. An older library would
  decode LATIN9 in silence, so the driver refuses the connect with an error
  that names the library.

Offline test: `php -d ffi.enable=1 test/char_varchar_encoding_952_test.php`.

## Encoding of JSON, JSONB and JSONPATH (#1063)

NPS 11.2 has no fixed encoding for JSON, JSONB and JSONPATH values. When every character of a value exists in LATIN9, the server sends the value in LATIN9. When one character does not, the server sends the UTF-8 bytes of the whole value. The bytes carry no marker. NPS 7.2 has no JSON types.

The connection option `jsonEncoding` selects the decode. The PDO DSN key is `json_encoding`.

| Value | Decode |
|---|---|
| `null`, `'auto'` (default) | UTF-8 when the bytes are valid UTF-8, else LATIN9. Never an error. |
| `'utf8'`, `'utf-8'` | UTF-8 only. A value that is not valid UTF-8 fails the statement with SQLSTATE `22021`. |
| `'latin9'`, `'latin-9'`, `'iso-8859-15'` | LATIN9 only. Never an error. |

```php
$nz = SmartWire::connect('nps-host', 'DEVELOPMENT', 'admin', 'secret', jsonEncoding: 'latin9');
```

- The match ignores case. An unknown value throws before any network I/O.
- The returned PHP strings are UTF-8.
- Limit of the server under `'auto'`: a LATIN9 value whose bytes are also valid UTF-8 reads as the UTF-8 character. For example, the two LATIN9 characters of the bytes `c3 a9` read as `é`. The bytes cannot show this case. If the database holds only LATIN9 text, use `'latin9'`.
- libsmartwire does the decode. A libsmartwire that does not read the option decodes these types as UTF-8 only. Then `null` behaves as `'utf8'`, and `'auto'` and `'latin9'` throw before any network I/O. `SmartWire::libraryReadsJsonEncoding()` tells which library is bound.

## Session settings from files and the environment (#981)

Since 0.2.12, libsmartwire applies NPS session settings (time zone, client
name, priority, query timeout and more) to EVERY PHP connect. Four sources
give settings, lowest first (the `session` parameter of `connect()` is the
fourth, see [Session settings per connection](#session-settings-per-connection-985)):

1. The machine file `/etc/smartwire/session.conf`.
2. The user file `~/.smartwire/session.conf` (of the user that runs PHP,
   for example the web server user).
3. The environment variables `SMARTWIRE_SESSION_<NAME>`, for example
   `SMARTWIRE_SESSION_TIME_ZONE=Europe/Warsaw`.

`SMARTWIRE_SESSION_MACHINE_FILE` and `SMARTWIRE_SESSION_USER_FILE` replace
the file paths. An empty value switches the file off.
`smartwire-drivers/session-settings.json` lists the settings, and
`docs/session-settings.md` is the contract.

```ini
# /etc/smartwire/session.conf
[default]
time_zone = Europe/Warsaw

[nps-host:5480/DEVELOPMENT]
client_application_name = Finance ETL
```

- A bad source fails EVERY connect, before any network I/O, with a
  `SmartWireException` that names the file or the variable. This applies to
  an unknown name, a bad value, or a file that is not safe.
- A file is not safe when it or its folder is a symbolic link, when it is
  group-writable or world-writable, or when its owner is wrong. The machine
  file must be owned by root. Thus a group-writable
  `/etc/smartwire/session.conf` stops every PHP connect on the machine.
- After the login, the library runs one `SET` statement for each setting.
  A failed `SET` fails the connect, and the message gives the setting name
  and the server text.
- The file format is the Python `configparser` format: `[section]`
  headers, `key = value`, `#` and `;` comments. An indented line continues
  the value of the key above it.

The library also sends `SET CLIENT_VERSION = 'Release 12.0.5.0'` first at
each login (#1024). Without it, NPS 11.2 refuses JSON, JSONB and JSONPATH
columns ("Client does not support JSON datatype").

## TLS forward secrecy (#134) and the TLS floor (#179)

NPS 7.2 picks TLS 1.2 `AES256-SHA256`: a static RSA key exchange. Anyone who
records such a session and later gets the appliance's RSA private key can
decrypt it. NPS 11.2 picks `ECDHE-RSA-AES256-GCM-SHA384`, which is forward
secret.

```php
$nz = SmartWire::connect($host, 'DB', $user, $password, securityLevel: 3,
                         requireForwardSecrecy: true);
// NPS 7.2: SmartWireException "TLS session has no forward secrecy (protocol
// TLSv1.2, cipher AES256-SHA256); require_forward_secrecy refuses it. ..."
print_r($nz->tlsInfo());   // ['protocol' => 'TLSv1.2', 'cipher' => ..., 'forward_secret' => true]
```

- Default (`requireForwardSecrecy: false`): the driver connects, and
  libsmartwire writes ONE warning per connection to stderr. `tlsInfo()` gives
  the same fact (`forward_secret`), or `null` on a cleartext connection.
- `requireForwardSecrecy: true`: libsmartwire closes a non-forward-secret
  session after the TLS handshake, BEFORE it sends the user name, the
  password or a Kerberos token. The option also demands TLS. At
  `securityLevel: 0` it asks for TLS like level 2. When the server declines
  TLS, connect() throws before any login byte, and `securityLevel: 1` throws
  before any network I/O.
- libsmartwire offers TLS 1.2 and later only, at OpenSSL security level 1
  (#179). An appliance that offers only TLS 1.0/1.1 fails the connect.
- These calls need libsmartwire 0.2.12 or later (`SmartWire::MIN_LIBRARY_VERSION`,
  #985), which has `smartwire_connect_opts_flags` (#134) and the API of #981. With an older library,
  every connect throws a `SmartWireException` that names the library path,
  its version and the missing function.

## Query timeout (#188)

```php
$nz->setQueryTimeout(30000);   // ms; 0 = none (default)
$nz->query('CALL long_job()'); // after 30 s: SmartWireException
// "query timed out after 30000 ms and was cancelled: ERROR:  Query was cancelled."
$nz->query('SELECT 42');       // the connection stays usable
```

NPS 7.2 restarts the whole system when a client closes its socket while a
query runs. So libsmartwire sends the NPS cancel request on a new socket,
reads the rest of the answer (at most 10 s), and closes the connection only
if that fails. A transaction that the cancelled call itself opened is rolled
back; one that you opened earlier stays `TX_FAILED` until your ROLLBACK.
PHP runs one call at a time, so no PHP code can run while a `query()` call
waits: the timeout is the way to stop such a statement. Inside a stream,
`cancel()` stops it (see [Cancel](#cancel-985)).

## Multi-statement results, notices and transactions (#175)

These methods need libsmartwire 0.2.9 or later (#153). An older library
fails at the first connect with an FFI error that names the missing
function.

`queryMulti()` returns one `SmartWireResult` per statement, in order. Each
result has `getRows()`, `getColumns()`, `getTag()` (for example `"INSERT 0 5"`;
null for comment-only SQL) and `getUpdateCount()` (-1 when the tag has no
count). When statement k fails, NPS runs no later statement. The
`SmartWireException` then holds the results of statements 1 to k-1 in
`getResults()`:

```php
foreach ($nz->queryMulti('SELECT 1 AS a; SELECT 2 AS b') as $r) {
    var_dump($r->getTag(), $r->getRows());
}
```

`notices()` returns the notices of the last query call, oldest first. NPS
sends EXPLAIN plans, SHOW answers, GROOM progress and warnings such as
"already a transaction in progress" as notices, not as rows. The driver
keeps the newest 100 notices of a call, at most 1 MiB. `setNoticeHandler(fn)`
calls `fn(string $notice)` for each notice, after the call has read the whole
answer and updated the transaction state. The driver logs an exception from
the handler at WARNING with `error_log()` and drops it. A handler exception
never replaces the server error.

`transactionStatus()` returns `SmartWire::TX_IDLE`, `TX_ACTIVE` (after
`BEGIN`) or `TX_FAILED` (a statement failed in the open transaction). NPS
ignores every statement in a failed transaction but answers it with a success
tag, so the driver does not send it:

- Any statement except `ROLLBACK` throws a `SmartWireException` with
  `getSqlState() === '25P02'`.
- `COMMIT` sends `ROLLBACK` in its place and throws with
  `getSqlState() === '40000'`. The transaction is then closed (`TX_IDLE`).

With libsmartwire 0.2.9 or later (#251, #282, #286), `getSqlState()` also
names the outcome of a `COMMIT` that the driver sent:

- `'40000'`: the server answered `COMMIT` with `ROLLBACK`, or answered it
  with the notice "COMMIT ignored". Nothing was committed.
- `'08007'`: the answer to `COMMIT` broke off. The `COMMIT` may or may not
  have taken effect, and the library can close the connection. Check the data before a
  retry.

`getSqlState()` is null for other errors: NPS sends no SQLSTATE in its error
messages.

Behaviour changes that came with libsmartwire 0.2.8 (#153):

- `query()` of a multi-statement text returns the rows of the LAST statement
  that returns rows (a SELECT, also with 0 rows). If no statement returns
  rows, it returns the result of the last statement. `updateCount()` and
  `execute()` give the TOTAL of the row counts of the INSERT, UPDATE and
  DELETE statements (#635): `INSERT 3 rows; UPDATE 2 rows; SELECT 1` gives
  5. A text with none of them gives the last non-negative row count of any
  statement. Before #635 it was the last count only (here 2). `INSERT ...
  (1 row); SELECT ...` gives the SELECT rows and `updateCount() === 1`. The change: two
  row-returning statements (`SELECT 1; SELECT 2`) failed before with "row
  descriptor 'T' after 1 row(s)" and left the connection out of step. Now
  `query()` returns the rows of the last SELECT only. Use `queryMulti()` to
  get every result.
- `query('')` and SQL of only white space throw. Nothing is sent.
- A statement in a failed transaction, and `COMMIT` of a failed
  transaction, throw (see above). Before, they returned success.

Offline test: `php -d ffi.enable=1 test/multi_result_test.php`. Live test:
`test/multi_result_e2e.php` with `SMARTWIRE_TEST_HOSTS`, `SMARTWIRE_TEST_USER`,
`SMARTWIRE_TEST_PASSWORD` and `SMARTWIRE_TEST_DB`.

## BOOLEAN and VARBINARY with no FROM (#664)

A query with no FROM clause gives the same value as the table path: BOOLEAN
is `'true'` or `'false'`, VARBINARY is the raw byte string. The fix is in
libsmartwire (#663), so it needs a libsmartwire with that fix.

## Errors instead of lost data (#235)

- Every call after `close()` throws `SmartWireException: connection closed`.
  Only `close()`, `tlsInfo()` (null), `transactionStatus()` (`TX_IDLE`) and
  `notices()` give a value.
- SQL text with a NUL byte is refused before the send. libsmartwire reads
  the text only to the first NUL, so the rest of the statement would be
  lost. A parameter value with a NUL byte is refused for the same reason.
- `query()` and `queryParams()` key each row by column name. When two
  columns have the same name (`SELECT 1 AS a, 2 AS a`), they throw: a row
  keyed by name can hold only one value. Use `queryResult()` for such a
  statement. Its `getValues()` gives each row as a list in column order,
  and `getColumns()` gives the names:

```php
$r = $nz->queryResult('SELECT 1 AS a, 2 AS a');
var_dump($r->getColumns());   // ["A", "A"]
var_dump($r->getValues());    // [["1", "2"]]
```

`getRows()` of a `queryMulti()` result throws in the same case;
`getValues()` always works. `execute()` discards the rows, so duplicate
names are no error there.

`queryParams()` and `queryResult()` take a list of parameters (keys 0, 1,
2, ...). `null` binds as SQL NULL, `true` as `'1'` and `false` as `'0'`.
NPS accepts both for a boolean and an integer column. An object with
`__toString()` binds as its string. An array, any other object, a resource
and a params array with other keys throw before anything is sent: there is
no array binding.

A float binds as the shortest text that reads back as the same float, for
example `1.2345678901234567` and `0.30000000000000004` (#280). The `precision`
and `serialize_precision` ini settings do not change it. A whole float such as
`3.0` binds as `'3'`, so an integer column accepts it. `NAN`, `INF` and `-INF`
throw before anything is sent: NPS has no literal for them, and NPS stores
the text `'-Infinity'` as `Infinity`.

## Large results: stream() (#816)

`query()` holds the WHOLE result in PHP memory. 1,000,000 one-column rows fail at the default `memory_limit` of 128M. For a large result, use `stream()`. It reads one row from the socket for each row that the `foreach` takes, so the memory stays flat:

```php
foreach ($nz->stream('SELECT id, name FROM big_table') as $row) {
    echo $row['ID'], "\n";
}
```

- `stream()` is a generator. The SQL is sent when the `foreach` starts.
- A `break` out of the `foreach` reads the rest of the answer and drops it. The driver never closes the socket mid-answer (NPS 7.2 restarts when a client does that). It sends no cancel, so a `break` out of a large result takes the time to read the rest. To stop a long statement, use `setQueryTimeout()`. A server that sends no data for the drain timeout during that read (connect parameter `$drainTimeoutMs` or `setDrainTimeout()`, default 60 s, counted again from each read) ends it: the driver closes the connection, with no cancel, and the next call throws. The error says that the server may still run the statement and rolls back an open transaction.
- While a stream is open, every other query call on the connection throws "a stream is open on this connection".
- `stream()` gives the rows of one statement. Since 0.2.12 it takes `'?'` parameters as `queryParams()` does: `$nz->stream('SELECT * FROM t WHERE id > ?', [5])` (#985).
- When the connection is closed with `close()` before the end of a stream, the next step of the `foreach` throws "the connection was closed before the end of the stream". The dropped rows never read as a complete result.
- A fatal error inside the `foreach` (for example `max_execution_time`) skips the generator's `finally` block. A shutdown function of the driver then reads the rest of each open stream. **Limit:** after a `memory_limit` fatal error, PHP 8.0 runs no shutdown function and no `atexit()` handler (measured), so no code can read the rest. Size `memory_limit` so that the loop body cannot exhaust it.

## Cancel (#985)

`cancel()` sends the NPS cancel request for the statement that runs on the connection (libsmartwire `smartwire_cancel()`: a new socket, the login key). PHP runs one call at a time, so a statement runs while PHP code runs only inside a stream. Call `cancel()` in the `foreach` body to stop a statement whose other rows you do not need:

```php
foreach ($nz->stream('SELECT * FROM big_table') as $row) {
    if (found($row)) {
        $nz->cancel();   // true: the request was sent, or libsmartwire holds it
    }
}
// a later row read throws SmartWireException, getSqlState() === '57014'
```

- `cancel()` returns `false` when no statement runs or the end of the answer is already read, and sends nothing.
- A cancel request that reaches NPS after the end of the statement aborts an open transaction (#1065). So libsmartwire holds the request while rows of the answer are already received, and reads on. It sends the held request when the server sends no more for 5 ms, after 8 MiB or 1 s of reading, or after 30 s. When the end of the answer comes first, nothing is sent, and the stream gives its last rows and ends with no error.
- It throws when the server sent no cancel key, or when a request that goes out at once cannot be sent. A failed cancel never reads as "nothing to cancel". When a held request cannot be sent later, libsmartwire writes a WARNING to stderr, and the statement runs on.
- libsmartwire never closes the socket of the connection. It reads the answer to its end, and the connection stays usable.
- The cancel key goes in plaintext, also on a TLS session (NPS has no TLS cancel).
- A cancel during row delivery on NPS 7.2 is under investigation (#1045).

## Transactions (#985)

```php
$nz->beginTransaction();
$nz->execute("INSERT INTO t VALUES (1)");
$nz->commit();                    // or $nz->rollBack()

$id = $nz->transaction(function (SmartWire $c) {
    $c->execute("INSERT INTO t VALUES (2)");
    return 2;                     // COMMIT, then transaction() returns 2
});                               // an exception: ROLLBACK, then the same exception
```

The methods call the C transaction API (`smartwire_begin()`, `smartwire_commit()`, `smartwire_rollback()`):

- `beginTransaction()` with a transaction open throws SQLSTATE `25001` and sends nothing. NPS answers a second BEGIN with a notice only.
- `commit()` with no transaction open throws `25P01` and sends nothing. NPS answers such a COMMIT with a success tag. In a failed transaction (`TX_FAILED`) libsmartwire sends ROLLBACK and `commit()` throws `40000`. A COMMIT whose answer breaks off throws `08007`: check the data before a retry.
- `rollBack()` sends ROLLBACK also with no transaction open, so it is safe in a clean-up path.
- `inTransaction()` is true for `TX_ACTIVE` and `TX_FAILED`.
- `transaction($fn)` commits when `$fn` returns and rolls back when it throws. A failed roll-back is logged at WARNING and never hides the exception of `$fn`.
- A client decode error (SQLSTATE `22021`) does not fail the transaction. A server error does.
- `transaction($fn)` needs a clean start. A nested `transaction()`, and a call with a transaction already open (also a failed one), throw `25001` and run nothing, because NPS has no savepoints. Inside `$fn`, `commit()`, `rollBack()`, `beginTransaction()` and a `COMMIT`, `END`, `ROLLBACK` or `ABORT` in the SQL text throw and send nothing: only the end of the block ends the transaction. If a statement of the block failed and `$fn` caught the error, the commit at the end sends ROLLBACK and throws `40000`.

### On connect and the status message

```php
$nz = SmartWire::connect($host, $db, $user, $pw, onConnect: function (SmartWire $c) {
    $c->query('SELECT CURRENT_SCHEMA');                // runs after the login, before connect() returns
});
echo $nz->statusMessage();                            // the command tag of the last statement, e.g. "INSERT 0 5"
```

- `onConnect` gets the new connection. If it throws, the driver closes the connection and the exception goes to the caller. If it leaves a transaction open, the driver closes the connection and throws `25001`: call `commit()` or `rollBack()` in it. A value that is not callable throws a `TypeError` before any network I/O.
- `statusMessage()` is the tag of the last statement (the tag of the last one of several). It is `null` before the first statement, after a failed statement and after a stream.
- PHP has no cursor object and no connection pool in this driver, so `callproc`, `rownumber` and pool statistics do not apply.

## Session settings per connection (#985)

```php
$nz = SmartWire::connect($host, 'SALES', $user, $password, session: [
    'time_zone' => 'Europe/Warsaw',
    'client_application_name' => 'billing',
    'query_timeout' => 600,        // seconds; the default of setQueryTimeout()
]);
```

libsmartwire checks every name and value against `session-settings.json` before any network I/O. An unknown name or a bad value throws, and no socket opens. After the login, libsmartwire runs one SET per setting, after `SET CLIENT_VERSION`. A failed SET fails the connect. These values replace the values of the files and the environment, setting by setting. `true` and `false` go as true and false; a float as its shortest exact text. A key that is not a name, a value that is not a scalar and a NUL byte throw before any I/O. `connectKerberos()` takes the same parameter.

## Prepared statements and batches (#985)

```php
$st = $nz->prepare('SELECT name FROM t WHERE id = ?');   // checked once, nothing sent
$st->query([1]);                     // rows by name
$st->execute([2])->getValues();      // a SmartWireResult
foreach ($st->stream([3]) as $row) { ... }

$counts = $nz->executeBatch('INSERT INTO t VALUES (?, ?)', [[1, 'a'], [2, 'b'], [3, null]]);
// [1, 1, 1]; updateCount() is the total
```

- NPS has no server-side prepare on this protocol. `prepare()` (libsmartwire `smartwire_prepare()`) checks the SQL text and finds the placeholders once; each execute binds the values on the client, as `queryParams()` does.
- `executeBatch()` sends many sets in one message (at most 1000 sets or 64 KiB of SQL text). With no transaction open, it runs in its own transaction: a failure rolls back every set. In an open transaction, a failed set fails the transaction. `getFailedSet()` on the exception names the set that failed (1 = the first).
- Each set must hold one value per placeholder. A set with too few or too many values throws before anything is sent.
- The statement must be one INSERT, UPDATE or DELETE. NPS runs each set as its own statement; for a bulk load, use an external table.

## Typed values (#985)

`setTypedFetch(true)` gives PHP types in every result and stream of the connection:

| NPS type | PHP value |
|---|---|
| BYTEINT, SMALLINT, INTEGER, BIGINT, OID (the object ids of the catalog views) | `int` |
| REAL, DOUBLE PRECISION | `float` |
| BOOLEAN | `bool` |
| DATE, TIMESTAMP | `\DateTimeImmutable` in UTC (DATE at 00:00:00); the year is astronomical (44 BC is -43) |
| NUMERIC | `string`, exact decimal text |
| TIME, TIME WITH TIME ZONE, INTERVAL, character and binary types | `string` |

libsmartwire converts each value (`smartwire_get_int64()` and so on). A value that does not convert exactly throws; it is never a zero. The default is strings. `SmartWireResult::getColumnTypes()` gives the type OID of each column.

## PDO: SmartWirePDO (#985)

```php
use SmartAssociates\SmartWire\SmartWirePDO;

$pdo = new SmartWirePDO('smartwire:host=nps.example.com;port=5480;dbname=SALES', $user, $password);
$st = $pdo->prepare('SELECT id, name FROM customers WHERE region = :region');
$st->execute(['region' => 'EU']);
foreach ($st->fetchAll(PDO::FETCH_ASSOC) as $row) { ... }
```

`SmartWirePDO` extends `\PDO`, and `SmartWirePDOStatement` extends `\PDOStatement`. Code that type-hints `\PDO` (a framework, or the PDO connection wrapper of Doctrine DBAL) accepts them.

Why not `new PDO('smartwire:...')`: a real PDO driver is a compiled PHP extension. It must be built for each PHP minor version, each thread-safety build and each platform, and installed with root rights next to PHP. The SmartWire packages install one PHP file over libsmartwire. The userland classes keep the PDO contract (the methods, the fetch modes, the attributes, the error modes and `PDOException` with the SQLSTATE as its code) with no build step. They need ext-pdo, which every common PHP build has (RHEL: the `php-pdo` package). Without ext-pdo, the classes do not exist, and the `SmartWire` API still works.

- DSN keys: `host`, `port`, `dbname` (also `database`), `security_level`, `kerberos` (1 = Kerberos login), `ssl_verify`, `ssl_root_cert`, `local_data_dir`, `char_varchar_encoding`, `json_encoding`, `require_forward_secrecy`, `drain_timeout_ms`. An unknown key and a key given twice throw.
- The DSN cannot name the library: `lib=` throws. A DSN often comes from configuration that a less-trusted party can edit, and loading a native library runs its code. Give the path in the option `SmartWirePDO::ATTR_LIB_PATH` or in `SMARTWIRE_LIB`.
- The password, the DSN and the options are `#[\SensitiveParameter]`: on PHP 8.2 and later a stack trace does not show them.
- Options: the PDO attributes, `SmartWirePDO::ATTR_LIB_PATH`, `SmartWirePDO::ATTR_SESSION` (session settings), `SmartWirePDO::ATTR_UNBUFFERED`, `SmartWirePDO::ATTR_QUERY_TIMEOUT_MS`. `ATTR_PERSISTENT` throws `IM001`: SmartWire keeps no connection between requests.
- The connect reads `SELECT VERSION()` once and keeps it for `ATTR_SERVER_VERSION`. A later read sends nothing, so it works while an unbuffered result is open and in a failed transaction.
- `prepare()` options: `SmartWirePDO::ATTR_UNBUFFERED`, `ATTR_CURSOR => CURSOR_FWDONLY`, `ATTR_EMULATE_PREPARES` and `ATTR_STATEMENT_CLASS`. Every other option throws `IM001`, for example `ATTR_CURSOR => CURSOR_SCROLL`: NPS gives forward-only cursors.
- `ATTR_STATEMENT_CLASS`: the class must extend `SmartWirePDOStatement`. The methods of a class that extends `\PDOStatement` directly belong to the native PDO drivers and cannot read a SmartWire result, so such a class throws with a clear error. As in PDO, the constructor of the class can be protected, and `[class, [arguments]]` gives the arguments to it; the statement is ready before the constructor runs.
- Placeholders: `?` or `:name`, not both (`HY093`). The driver finds them with the lexer rules of libsmartwire: literals, quoted identifiers and comments are skipped, and `::` is a cast. The values are bound on the client (quotes doubled). `ATTR_EMULATE_PREPARES` is accepted and always reads true.
- Values: `int`, `float` and `bool` by column type; NUMERIC and the date and time types are strings, as in other PDO drivers. `ATTR_STRINGIFY_FETCHES` gives strings. `ATTR_CASE` and `ATTR_ORACLE_NULLS` apply. These settings apply only to the PDO statements: `getSmartWire()` keeps its own value mode (strings, or `setTypedFetch()`).
- Fetch modes: `FETCH_ASSOC`, `NUM`, `BOTH`, `OBJ`, `NAMED`, `COLUMN`, `CLASS` (also with `FETCH_PROPS_LATE`), `INTO`, `BOUND`, `KEY_PAIR`, `FUNC`, `GROUP`, `UNIQUE`. `FETCH_LAZY`, `FETCH_CLASSTYPE` and scrollable cursors throw `IM001`. `FETCH_COLUMN` with `FETCH_GROUP` or `FETCH_UNIQUE` follows the rules of PDO: `UNIQUE` keys by column 0 and gives column `$n` (default 1); `GROUP` alone gives column 1 by column 0, and with an explicit `$n` it keys by column `$n` and gives column 0.
- Errors: `ERRMODE_EXCEPTION` (default), `ERRMODE_WARNING` and `ERRMODE_SILENT`. The exception is a `SmartWirePDOException` (a `PDOException`); `getCode()` is the SQLSTATE, `HY000` when libsmartwire names none. A difference from PDO: `ERRMODE_WARNING` raises `E_USER_WARNING`, not `E_WARNING`, because PHP lets PHP code raise only the `E_USER_*` levels. An error handler that filters by level must include `E_USER_WARNING`.
- Transactions: `beginTransaction()`, `commit()`, `rollBack()` and `inTransaction()` use the C transaction API. As in PDO, `commit()` and `rollBack()` with no transaction open ("There is no active transaction") and a nested `beginTransaction()` ("There is already an active transaction") throw a `PDOException` in every error mode, and send nothing. `ATTR_AUTOCOMMIT` false throws `IM001`: use `beginTransaction()`.
- `ATTR_UNBUFFERED` (connection or `prepare()` option): the rows stream from the socket, one per `fetch()`. The connection takes no other statement until the last row or `closeCursor()`. `closeCursor()` reads the rest with no cancel; `$pdo->getSmartWire()->cancel()` between two `fetch()` calls stops the statement. When that read fails, or the connection was closed under the result, `closeCursor()` reports the error by the error mode (it throws, or gives false). `rowCount()` of an unbuffered INSERT, UPDATE or DELETE is the count of that statement, also after later statements ran.
- `nextRowset()` reads each rowset of a multi-statement text without parameters.
- `quote()` doubles single quotes and refuses a NUL byte. `lastInsertId()` throws `IM001`: NPS has no last-insert id. Read `NEXT VALUE FOR` a sequence.
- `getSmartWire()` gives the native connection, for `cancel()`, `executeBatch()`, `stream()` and `notices()`.
- PHP 8.0 makes `queryString` read-only for a subclass, so it is unset there; `getQueryString()` works on every version.

## Catalog and DDL (#952)

The connection reads the NPS catalog and builds the CREATE statement of an object:

```php
$nz->databases();                          // every database
$nz->schemas();                            // the schemas of the current database
$nz->tables('ADMIN', 'ORD%');              // rows: database, schema, tablename, objtype, owner, description, objid
$nz->views('ADMIN');
$nz->columns('ADMIN', 'ORDERS');           // attnum, attname, format_type, attnotnull, coldefault, description, ...
$nz->keys('ADMIN', 'ORDERS');              // ['primary_key' => [...], 'unique_keys' => [...], 'foreign_keys' => [...], 'referencing_keys' => [...]]
$nz->procedures('ADMIN');
$nz->synonyms('ADMIN');
$nz->sequences('ADMIN');

echo $nz->ddl('table', 'ADMIN', 'ORDERS'); // CREATE TABLE ... DISTRIBUTE ON ... ; COMMENT ON ...
echo $nz->ddl('view', 'ADMIN', 'V_ORDERS');
echo $nz->ddl('procedure', 'ADMIN', 'P', null, '(INTEGER, CHARACTER VARYING(20))');
echo $nz->ddl('synonym', 'ADMIN', 'S');
echo $nz->ddl('sequence', 'ADMIN', 'SEQ', 'SALES');   // a sequence needs the database name
echo $nz->ddl('external_table', 'ADMIN', 'EXT_ORDERS');   // CREATE EXTERNAL TABLE ... USING ( DATAOBJECT (...) ... )
foreach ($nz->ddlStatements('table', ['schema' => 'ADMIN', 'relation' => 'ORDERS']) as $statement) {
    $other->execute($statement);           // run the statements one by one
}
```

More lists and a whole-schema export (CATALOG-AND-LOAD.md sections 3 to 5):

```php
$nz->tableSizes('ADMIN');                  // schema, tablename, objtype, owner, reldistmethod, allocated_bytes, used_bytes, skew, objid
$nz->sessions('ADM%');                     // id, pid, username, dbname, status, command, ...
$nz->runningQueries();                     // the queries that run now
$nz->queryHistory('ADM%');                 // the recent queries, newest first
$nz->users();  $nz->groups();  $nz->groupMembers('DEV%');
$nz->functions('ADMIN');  $nz->aggregates('ADMIN');
$nz->objects('ADMIN', 'ORD%', 'VIEW');     // a search across object types
$nz->plainViews('ADMIN');                  // OBJTYPE 'VIEW' only
$nz->externalTable('ADMIN', 'EXT_ORDERS'); // one row: dataobject and each option of the USING clause

$statements = $nz->exportDdl('ADMIN');                         // every object of the schema, in the order of the file
$statements = $nz->exportDdl('ADMIN', null, ['table', 'view']); // only these kinds
```

- Each row is an array keyed by lower-case column names. An integer, an object id and a BOOLEAN column give `int` and `bool`; `null` is SQL NULL.
- A name follows the SQL rule. A plain name folds to the `identifier_case` of the server (upper case on both lab appliances): `$nz->columns('admin', 'orders')` reads ADMIN.ORDERS, and `$nz->exportDdl('admin')` exports ADMIN. A name in double quotes keeps its case, and `""` inside is one quote: `'"Orders"'` is `Orders`, `'"O\'Brien"'` is `O'Brien`. A quoted name that is not complete (`'"abc'`) is an error, and so is an `identifier_case` that the file does not know. A LIKE pattern follows the same rule; the escape character stays. A number, an object type and the `$arguments` of a procedure stay as given. `catalogQuery()` does not fold: it takes a name as NPS stores it. The driver quotes each name itself, so do not add SQL quotes. `$nz->foldName($name)` gives the folded name, and `$nz->identifierCase()` the value that the server reported, read once for each connection. The fold keeps a character that has no one-character upper case (NPS stores `icx_straße` as `ICX_STRAßE`). A plain name with a character that is not ASCII needs the PHP extension mbstring: without it the call throws, and a quoted name still works.
- A pattern is an NPS LIKE pattern. `_` matches any one character, and backslash is the escape character: `'ORD\_1'` matches only `ORD_1`. No pattern (or `null`) matches every name.
- The last argument `$database` of each method reads the catalog of another database.
- The table DDL has the columns, types, NOT NULL, DEFAULT, primary, unique and foreign keys, DISTRIBUTE ON and ORGANIZE ON, then one COMMENT ON statement for each comment. `ddl()` gives one text. `ddlStatements()` gives the list of statements. For a procedure, give the `arguments` text of `procedures()`.
- A failed read throws. `columns()`, `keys()`, `ddl()` and `ddlStatements()` throw with SQLSTATE `42704` when the object does not exist. They never give an empty result for it. A TEMP TABLE has no DDL rule: `ddl()` throws with SQLSTATE `0A000`. An external table has its own kind, `external_table`. Its rule refuses (`0A000`) a fixed-length or compressed table and a table with an option that the rule does not render, because the DDL would lose it.
- `sessions()`, `users()` and `queryHistory()` show only some rows to a user without the ADMIN privilege. That is a valid answer, not an error. `tableSizes()` gives `null`, not 0, for a table with no data on disk.
- `exportDdl($schema, $database = null, $objects = null)` gives the statements of one schema in the order of the `ddl.export` section of the file. It exports six kinds: sequence, table, external_table, view, procedure and synonym. It does not export functions, aggregates, libraries or materialized views, and a schema that holds them is not an error. A schema that does not exist, or a name in the wrong case, throws with SQLSTATE `42704`. An empty `$objects` list, a value that is not a list of text and an unknown kind throw. A rule that refuses a listed object, or a listed object that is gone, throws an error that names the object. The export never skips an object and never gives a partial list.
- NPS records primary, unique and foreign keys and does not enforce them.
- The lists leave out the system objects (object id up to 200000). `catalogQuery('tables', ['min_objid' => 0])` lists them too.

The DDL text of an object comes from the catalog, and another user can own the object. The renderer refuses what would break out of its statement (#944): a `;` outside a literal, a quoted name or a comment in a default or a view definition; a literal, name or block comment that does not end; a `--` comment at the end of a fragment; and the word `END_PROC` in a procedure body. NPS block comments nest (`/* a /* b */ c */` is one comment), and a `--` comment ends at CR or LF; every scanner of the driver follows both rules. A NULL value in a `{field:literal}` or `{field:ident}` placeholder of a rule is an error, never an empty text.

Every catalog query and every DDL rule is data: the driver carries a copy of `smartwire-drivers/catalog-queries.json`, the same file for every SmartWire driver. The driver holds no catalog SQL of its own. It picks the row for the version of the server (NPS 7.2 or 11.2), binds each value as a literal with the quotes doubled, and quotes each identifier. `catalogQuery($key, $params)` runs any query of the file by its key, with the parameter names of the file. `catalogQuery($key, $params, true)` reads the view of every database for the keys that have one; the user needs the right to read that view. `setCatalog($json)` gives one connection another document, for a site that adds or changes a row; `setCatalog(null)` goes back to the shipped copy.

## Bulk load: loadRows() and loadCsv() (CATALOG-AND-LOAD section 7)

`loadRows()` loads rows from memory, and `loadCsv()` loads a CSV file. Each call sends ONE external-table INSERT. It is much faster than one INSERT for each row.

```php
use SmartAssociates\SmartWire\SmartWireValue;

// Rows from memory. A new table gets its column types from the values.
$r = $nz->loadRows('orders', [
    [1, 'Anna', SmartWireValue::decimal('19.99'), SmartWireValue::date('2024-02-29')],
    [2, 'Ben',  SmartWireValue::decimal('5.00'),  null],
], ['id', 'name', 'amount', 'due']);
echo $r->getInserted(), ' rows; table created: ', $r->isCreated() ? 'yes' : 'no';

// A CSV file with a header line. Allow 10 bad rows, and read them after the load.
$r = $nz->loadCsv('orders', '/data/orders.csv', maxErrors: 10);
foreach ($r->getBadRows() as $bad) {
    echo "line {$bad['line']}, column {$bad['column']}: {$bad['reason']}\n";
}
```

- **Values.** A value is `null`, `bool`, `int`, `float`, `string`, a `\DateTimeInterface` in UTC (TIMESTAMP), or a `SmartWireValue`: `bytes()`, `decimal()`, `date()` or `time()`. Another value is an error before the load starts. A float goes as its shortest exact text; a NUMERIC column gets positional digits.
- **Rows.** A row is a list (one value for each column) or an array keyed by column name. Every keyed row must have the keys of the first row.
- **Columns.** `$columns` holds names or `[name, type]` pairs. For a new table, a pair gives the type. A bare name takes its type from the type rules of `bulk-load.json`, and the driver reads EVERY value for it. For an existing table, the types of the table decide. Two names that fold to the same name are an error.
- **Names.** A plain name folds to the `identifier_case` of the server (`'orders'` loads ORDERS), with the same fold function as the catalog API. Blanks around a plain name are not part of it. A name in double quotes keeps its case and its blanks. The load refuses an empty name, a name with a double quote that is not a complete quoted name, and a plain name with a `.`: give `$schema`, or quote the name. `$schema` null is the current schema.
- **Create.** `$create` is `'if_missing'` (the default) or `'never'`. With `'never'`, a missing table throws SQLSTATE `42704`. The target must be a table; a view is refused. An empty load of a new column with no given type is an error.
- **CSV.** The file is UTF-8. An unquoted empty field is NULL, and a quoted empty field (`""`) is the empty string. CR LF, LF and CR end a record; a quoted field can hold a line break. The rules for a BOM and for empty lines come from `csv_rules` of `bulk-load.json` (the shipped file removes a BOM and skips empty lines). `$header` true reads the column names from the first record, and `$columns` replaces them. `$quote` null reads no quotes. A bad row names its line in the file.
- **Bad rows.** `$maxErrors` is the number of bad rows that the load may leave out; 0 means one bad row fails the load. The driver sends `MAXERRORS` as `$maxErrors + 1` so that the server reports the first row too many. When the server logs more bad rows than `$maxErrors`, the load throws `SmartWireBadRowsException` (SQLSTATE `22000`). Another failure throws `SmartWireLoadException` with the SQLSTATE of the server. `getBadRows()` of the result or of the exception gives the row number (`row`), the CSV line (`line`), the column (`column`), its type (`type`) and the full server text (`reason`), which can quote the field value. The exception message and the WARNING log hold only fixed driver text: "refused by the server", the count of bad rows, the row, the line, the column and its type. They hold no part of the server reason, because the reason can quote the field value. The exception keeps the SQLSTATE. A value that LATIN9 cannot hold gives its character as U+XXXX and its position, and no other part of the value. A row that the server leaves out with no error is an error, never a silent drop.
- **Transactions.** With no transaction open, the load runs CREATE TABLE and the INSERT in a transaction of its own, and rolls it back after a failure. Inside your transaction, the load never commits. When the load fails after its INSERT was sent, the server can have inserted rows, so the driver marks your transaction failed: `transactionStatus()` gives `TX_FAILED`, only ROLLBACK runs (other SQL throws `25P02` and sends nothing), and `commit()` or the end of `transaction()` rolls back and throws `40000`. Call `rollBack()`. When the load created the table in a healthy transaction, it drops the table again.
- **Files.** The rows go through a private work directory (mode 0700, file mode 0600) in the system temporary directory, or inside `local_data_dir` when it is set. The driver deletes the directory in every case, also after a cancel or a timeout. When the delete fails, it writes a WARNING.
- **The rules are data.** Every statement, USING option, type rule, text rule and escape rule comes from the driver's copy of `smartwire-drivers/bulk-load.json`. The driver refuses a key or a value of an active row that it does not know.

Limits of libsmartwire 0.2.12. The C library does the file transfer, so these limits stay until the C library changes:

- A load with `$maxErrors` 0 and one bad row closes the connection. The server stops the parse of the file (a parser abort), the library cannot read the answer to its end, and the server error is lost. WARNING: on NPS 7.2, a client that closes its connection in the middle of an answer can restart the appliance (about 5 minutes). Until the C library is fixed, do not load data with bad rows and `$maxErrors` 0 on NPS 7.2. Give `$maxErrors` 1 or more, or check the data first.
- With `local_data_dir` set, the library writes the server log files `<base>.nzlog` and `<base>.nzbad` to the top of `local_data_dir`, not to the work directory of the load. The `.nzbad` file holds the rejected rows. The files get the mode of the umask (0666 minus the umask, often 0644), and they stay after the load. Delete them yourself until the C library is fixed. With `local_data_dir` set, `getBadRows()` is empty, and the load throws the server error.
- The library serves a file that the server names in each statement, not only the file of the load. Set `local_data_dir` to limit the files that the server can read.

Tests: `test/bulk_load_b2_test.php` and `test/line_end_b2_test.php` (offline, fake appliance). Live: `test/bulk_load_b2_live.php`.

## Async (#985)

There is no async API. A fiber (Amp, ReactPHP, Revolt) can only wait without a block when the driver gives the event loop a socket to watch. libsmartwire has no such API: each call reads the socket to its end in C, so a fiber would block the whole event loop. An async PHP API needs a non-blocking libsmartwire API first.

## SQLSTATE of a server error (#817)

`SmartWireException::getSqlState()` gives the SQLSTATE of a server error, for example `42P01` for a missing table. NPS sends no SQLSTATE, so libsmartwire maps the server text with the rows of `error-rules.json`. A text that matches no row gives `null`. The message keeps the server text unchanged. The driver codes `25P02`, `40000` and `08007` work as before.

## API reference

All classes are in the namespace `SmartAssociates\SmartWire`. The source is `src/SmartWire.php`. Rows hold strings. A PHP `null` is SQL NULL. For the behaviour of each area, see the linked sections of this README.

| Class | Purpose |
|---|---|
| `SmartWire` | A connection. Created with `SmartWire::connect()` or `SmartWire::connectKerberos()`. |
| `SmartWireResult` | The result of one statement, by column position. |
| `SmartWireStatement` | A prepared statement (#985). Created with `SmartWire::prepare()`. |
| `SmartWireException` | Every error of the driver. Extends `\RuntimeException`. |
| `SmartWireCatalog` | The reader of `catalog-queries.json` and the DDL renderer (#952). The catalog methods of `SmartWire` use it. |
| `SmartWirePDO`, `SmartWirePDOStatement`, `SmartWirePDOException` | The PDO classes (#985). They exist when ext-pdo is loaded. |

### Connect

`SmartWire` has a private constructor. Use one of the two static methods.

```php
public static function connect(string $host, string $database, string $user,
    string $password, int $port = 5480, int $securityLevel = 0,
    ?string $libPath = null, ?string $localDataDir = null,
    ?string $sslVerify = null, ?string $sslRootCert = null,
    bool $requireForwardSecrecy = false, int $drainTimeoutMs = 60000,
    ?string $charVarcharEncoding = null, array $session = [], ?string $jsonEncoding = null,
    ?callable $onConnect = null): SmartWire

public static function connectKerberos(string $host, string $database,
    string $user = '', int $port = 5480, int $securityLevel = 0,
    ?string $libPath = null, ?string $localDataDir = null,
    ?string $sslVerify = null, ?string $sslRootCert = null,
    bool $requireForwardSecrecy = false, int $drainTimeoutMs = 60000,
    ?string $charVarcharEncoding = null, array $session = [], ?string $jsonEncoding = null,
    ?callable $onConnect = null): SmartWire
```

Both throw `SmartWireException` when the connect fails. The message holds the reason from libsmartwire. `connectKerberos()` uses the ticket cache (`KRB5CCNAME`) and has no `$password`. `$host` must be the fully qualified name in the appliance keytab.

| Parameter | Type | Default | Meaning |
|---|---|---|---|
| `$host` | `string` | required | Appliance host name. |
| `$database` | `string` | required | Database name. |
| `$user` | `string` | required (`''` for Kerberos) | User name. |
| `$password` | `string` | required (`connect()` only) | Password. |
| `$port` | `int` | `5480` | TCP port. An integer from 1 to 65535. Anything else throws before any network I/O. |
| `$securityLevel` | `int` | `0` | `0` prefer unsecured, `1` only unsecured, `2` prefer TLS, `3` only TLS. |
| `$libPath` | `?string` | `null` | Path of `libsmartwire.so`, `.dylib` or `smartwire.dll`. When `null`, the driver uses the `SMARTWIRE_LIB` environment variable, then the install location of the libnz package. The library loads once per process. |
| `$localDataDir` | `?string` | `null` (no limit) | The driver refuses an external-table file path outside this directory. |
| `$sslVerify` | `?string` | `null` (same as `'none'`) | `'none'` encrypts and does not verify. `'ca'` validates the chain against `$sslRootCert` or the system store. `'full'` adds a host name check. `'ca'` and `'full'` require TLS. |
| `$sslRootCert` | `?string` | `null` | PEM file with the appliance certificate or its CA. Setting it implies `'ca'`. |
| `$requireForwardSecrecy` | `bool` | `false` | Refuse a TLS session without forward secrecy, before the login. See [TLS forward secrecy](#tls-forward-secrecy-134-and-the-tls-floor-179). |
| `$drainTimeoutMs` | `int` | `60000` | Drain timeout in ms for an early end of `stream()`. `0` is no limit. Allowed 0 to 2147483647. |
| `$charVarcharEncoding` | `?string` | `null` (LATIN9) | Decode of CHAR and VARCHAR: `'latin9'`, `'latin1'` or `'utf8'`, with the spellings in [Encoding of CHAR and VARCHAR](#encoding-of-char-and-varchar-952). An unknown value throws before any network I/O. |
| `$session` | `array` | `[]` | Session settings of this connection. See [Session settings per connection](#session-settings-per-connection-985). |
| `$jsonEncoding` | `?string` | `null` (auto) | Decode of JSON, JSONB and JSONPATH: `'auto'`, `'utf8'` or `'latin9'`. See [Encoding of JSON, JSONB and JSONPATH](#encoding-of-json-jsonb-and-jsonpath-1063). An unknown value throws before any network I/O. |
| `$onConnect` | `?callable` | `null` | Called with the new connection after the login. See [On connect and the status message](#on-connect-and-the-status-message). |

TCP keepalive has no PHP option. The driver leaves it at the libsmartwire default, which is on.

```php
$nz = SmartWire::connect('nps-host', 'DEVELOPMENT', 'admin', 'secret',
    securityLevel: 3, sslVerify: 'ca', sslRootCert: '/etc/smartwire/appliance.pem',
    requireForwardSecrecy: true);
$nz2 = SmartWire::connectKerberos('nps.example.com', 'DEVELOPMENT');
```

### Constants

| Constant | Value | Meaning |
|---|---|---|
| `SmartWire::VERSION` | `'0.2.12'` | Version string that the installer reads. |
| `SmartWire::MIN_LIBRARY_VERSION` | `'0.2.12'` | Oldest libsmartwire that has every function the driver binds. |
| `SmartWire::TX_IDLE` | `0` | No transaction is open. |
| `SmartWire::TX_ACTIVE` | `1` | A `BEGIN` is open. |
| `SmartWire::TX_FAILED` | `2` | A statement failed in the open transaction. Only `ROLLBACK` is sent. |

### SmartWire: run SQL

| Method | Returns | Purpose and errors |
|---|---|---|
| `query(string $sql): array` | `list<array<string,?string>>`, rows keyed by column name | Run SQL. Empty for DDL and DML. A multi-statement text gives the rows of the last statement that returns rows. Throws `SmartWireException` on a server error, empty SQL, a SQL text with a NUL byte, a statement in a failed transaction, and two columns with the same name. |
| `queryParams(string $sql, array $params): array` | as `query()` | Run SQL with `?` placeholders. The driver quotes each value on the client. `null` is SQL NULL, `true` is `'1'`, `false` is `'0'`, a float is the shortest text that reads back equal. An array, a resource, NAN or INF throws before anything is sent. |
| `queryResult(string $sql, array $params = []): SmartWireResult` | one `SmartWireResult` | Run SQL and return the whole result by column position. Use it when two columns can have the same name. |
| `queryMulti(string $sql): array` | `list<SmartWireResult>` | One result per statement, in order. When a statement fails, the exception carries the earlier results in `getResults()`. |
| `stream(string $sql): \Generator` | rows keyed by column name, one per `foreach` step | Read rows one at a time, with flat memory. See [Large results: stream()](#large-results-stream-816). |
| `execute(string $sql): int` | affected rows, `0` when the tag has none | Run DDL or DML and discard the rows. |
| `updateCount(): int` | affected rows, `-1` when none | Row count of the last call. For a multi-statement text, the total of the INSERT, UPDATE and DELETE counts. |
| `close(): void` | none | Close the connection. A later call throws `connection closed`. |

```php
foreach ($nz->query('SELECT id, name FROM customers') as $row) { echo $row['NAME'] ?? 'NULL'; }
$nz->queryParams('SELECT * FROM customers WHERE name = ?', ["O'Brien"]);
$n = $nz->execute("DELETE FROM t WHERE id < 10");
foreach ($nz->stream('SELECT id FROM big_table') as $row) { /* flat memory */ }
$results = $nz->queryMulti('SELECT 1; SELECT 2');   // two SmartWireResult
```

### SmartWire: settings, state and TLS

| Method | Returns | Purpose |
|---|---|---|
| `setQueryTimeout(int $milliseconds): void` | none | Statement timeout. `0` (default) is none. Allowed 0 to 2147483647. On timeout the call throws `query timed out after N ms and was cancelled` and the connection stays usable. PHP has no `cancel()` method. See [Query timeout](#query-timeout-188). |
| `setDrainTimeout(int $milliseconds): void` | none | Drain timeout for an early end of `stream()`. Default 60000. `0` is no limit. |
| `setUnloadOverwrite(bool $on): void` | none | `true` lets an unload replace an existing client file. Default off. |
| `setUnloadTimestamp(bool $on): void` | none | `true` writes `NAME.YYYYMMDD-HHMMSS` when the name is taken. Default off. Overwrite wins when both are on. |
| `transactionStatus(): int` | `TX_IDLE`, `TX_ACTIVE` or `TX_FAILED` | Transaction state. A closed connection is `TX_IDLE`. |
| `statusMessage(): ?string` | the tag, or `null` | The command tag of the last statement, for example `INSERT 0 5`. |
| `identifierCase(): string` | `'UPPERCASE'` | The `identifier_case` of the server, read once for each connection. |
| `foldName(string $name): string` | the folded name | Read a name like SQL: plain folds, `"quoted"` keeps its case. |
| `notices(): array` | `list<string>` | Notices of the last query call, oldest first. The driver keeps the newest 100, at most 1 MiB. |
| `setNoticeHandler(?callable $handler): void` | none | Call `$handler(string $notice)` once for each notice after each query call. An exception from the handler is logged and dropped. `null` removes it. |
| `tlsInfo(): ?array` | `['protocol' => string, 'cipher' => string, 'forward_secret' => bool]`, or `null` without TLS | The TLS session of this connection. |
| `SmartWire::drainOpenStreams(): void` | none | Internal. The shutdown function that reads the rest of every open stream. Do not call it. |

Details: [Multi-statement results, notices and transactions](#multi-statement-results-notices-and-transactions-175).

### SmartWire: catalog and DDL (#952)

Unreleased: the catalog lists `tableSizes()` to `plainViews()`, `externalTable()`, the DDL kind `external_table` and `exportDdl()` are new. The named methods now fold a plain name to the `identifier_case` of the server (`exportDdl('admin')` exports ADMIN; use `'"admin"'` for an exact lower-case name). `keys()` of a table that does not exist throws `42704`. The DDL renderer refuses unsafe catalog text (#944). `transaction()` refuses nesting and an early commit. `connect()` takes `onConnect`, and `statusMessage()` is new. No C function changed.

Every method returns `list<array<string, string|int|float|bool|null>>` unless the table says otherwise, and throws `SmartWireException` when the read fails. See [Catalog and DDL](#catalog-and-ddl-952).

| Method | Purpose |
|---|---|
| `databases(?string $pattern = null)` | The databases. |
| `schemas(?string $pattern = null, ?string $database = null, ?int $minSchemaId = null)` | The schemas. |
| `tables(?string $schemaPattern = null, ?string $tablePattern = null, ?string $database = null, ?string $objtypePattern = null)` | The tables. `objtype` is `TABLE`, `EXTERNAL TABLE` or `TEMP TABLE`. |
| `views(?string $schemaPattern = null, ?string $viewPattern = null, ?string $database = null)` | The views. |
| `columns(string $schema, string $relation, ?string $database = null)` | The columns of one table, view or sequence. Throws `42704` when it does not exist. |
| `procedures(?string $schemaPattern = null, ?string $procedurePattern = null, ?string $database = null)` | The stored procedures, one row for each overload. |
| `synonyms(?string $schemaPattern = null, ?string $synonymPattern = null, ?string $database = null)` | The synonyms. |
| `sequences(?string $schemaPattern = null, ?string $sequencePattern = null, ?string $database = null)` | The sequences. |
| `keys(string $schema, string $relation, ?string $database = null): array` | `['primary_key' => rows, 'unique_keys' => rows, 'foreign_keys' => rows, 'referencing_keys' => rows]` of one table. |
| `tableSizes(?string $schemaPattern = null, ?string $tablePattern = null, ?string $database = null, ?int $minObjId = null)` | The storage of each table. |
| `sessions(?string $userPattern = null, ?string $databasePattern = null)` | The sessions. |
| `runningQueries()` | The queries that run now. |
| `queryHistory(?string $userPattern = null, ?string $databasePattern = null)` | The recent queries, newest first. |
| `users(?string $userPattern = null)`, `groups(?string $groupPattern = null)` | The users and the groups. |
| `groupMembers(?string $groupPattern = null, ?string $userPattern = null)` | The (groupname, username) pairs. |
| `functions(...)`, `aggregates(...)` | The user-defined functions and aggregates: `(?string $schemaPattern, ?string $namePattern, ?string $database, ?int $minObjId)`. |
| `objects(?string $schemaPattern = null, ?string $objectPattern = null, ?string $objtypePattern = null, ?string $database = null, ?int $minObjId = null)` | A search across object types. |
| `plainViews(?string $schemaPattern = null, ?string $viewPattern = null, ?string $database = null)` | The plain views only. |
| `externalTable(string $schema, string $relation, ?string $database = null)` | The options of one external table. Throws `42704` when it does not exist. |
| `exportDdl(string $schema, ?string $database = null, ?array $objects = null): array` | The DDL of one schema as `list<string>`, in the order of the file. |
| `ddl(string $kind, string $schema, string $name, ?string $database = null, ?string $arguments = null): string` | The DDL of a `table`, `external_table`, `view`, `procedure`, `synonym` or `sequence` as one text. |
| `ddlStatements(string $kind, array $params): array` | The DDL as `list<string>`, one statement in each entry, with the parameter names of the file. |
| `catalogQuery(string $key, array $params = [], bool $allDatabases = false): array` | Run a query of `catalog-queries.json` by its key. |
| `npsVersion(): array` | The version numbers of the server, for example `[11, 2, 1, 10]`. Read once for each connection. |
| `setCatalog(?string $json): void` | Use another catalog document on this connection; `null` is the shipped copy. |

### SmartWire: bulk load (CATALOG-AND-LOAD section 7)

| Method | Purpose |
|---|---|
| `loadRows(string $table, iterable $rows, ?array $columns = null, ?string $schema = null, string $create = 'if_missing', int $maxErrors = 0): SmartWireLoadResult` | Load rows from memory with one external-table INSERT. |
| `loadCsv(string $table, string $path, bool $header = true, string $delimiter = ',', ?string $quote = '"', ?array $columns = null, ?string $schema = null, string $create = 'if_missing', int $maxErrors = 0): SmartWireLoadResult` | Load a UTF-8 CSV file with one external-table INSERT. |

`SmartWireLoadResult` has `getTable()`, `getSent()`, `getInserted()`, `getRejected()`, `isCreated()` and `getBadRows()`. `SmartWireLoadException` (and `SmartWireBadRowsException`, SQLSTATE `22000`) has `getBadRows()` and `getRowsSent()`.

### SmartWireResult

Created by `queryResult()` and `queryMulti()`. Final class.

| Method | Returns | Purpose |
|---|---|---|
| `getRows(): array` | `list<array<string,?string>>` | Rows keyed by column name. Throws `SmartWireException` when two columns have the same name. |
| `getValues(): array` | `list<list<?string>>` | Rows as lists in column order: `$values[$row][$col]`. Works with duplicate names. |
| `getColumns(): array` | `list<string>` | Column names in order. `[]` for DDL and DML. |
| `getTag(): ?string` | command tag, or `null` | For example `"INSERT 0 5"`. `null` for comment-only SQL. |
| `getUpdateCount(): int` | count, `-1` when none | Affected rows of this statement. |

The constructor `new SmartWireResult(array $values, array $columns, ?string $tag, int $updateCount)` is public, but the driver creates the objects.

### SmartWireException

| Member | Returns | Purpose |
|---|---|---|
| `__construct(string $message = '', ?string $sqlState = null, array $results = [], ?\Throwable $previous = null)` | | The driver calls it. |
| `getSqlState(): ?string` | 5-character code, or `null` | SQLSTATE of a server error. NPS sends none, so the driver maps the server text. `null` when no rule matches. See [SQLSTATE of a server error](#sqlstate-of-a-server-error-817). |
| `getResults(): array` | `list<SmartWireResult>` | The results of the statements before the failed one in a `queryMulti()` call. |
| `getMessage()` | `string` | The server text, unchanged. Inherited. |

```php
try {
    $nz->query('SELECT * FROM no_such_table');
} catch (SmartWireException $e) {
    echo $e->getSqlState(), ' ', $e->getMessage();   // 42P01 ...
}
```

## Feature matrix (all live-tested on NPS 7.2 and 11.2, via smartwire)

| Capability | Status |
|---|---|
| Connect + authenticate (MD5 / SHA-256, negotiated) | ✅ |
| Full type decoding incl. real-table scans (dbos tuples) | ✅ |
| Injection-safe `?` parameters | ✅ |
| Affected-row counts | ✅ |
| External tables (bulk load AND unload) | ✅ |
| TLS (`securityLevel` 2/3, incl. NPS 7 self-signed certs) | ✅ |
| Multilingual correctness (€, accented, CJK, quotes) | ✅ |

Because the wire protocol lives in smartwire (a well-tested C library shared
with our other drivers), this PHP layer stays small and stable.

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. Part of our native-drivers programme; the first
FFI consumer of smartwire.

IBM®, Netezza® and PureData® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
