# SmartAssociates\SmartWire - PHP driver for IBM® Netezza® (no ODBC)

Connect PHP to IBM Netezza (NPS) without the clunky PDO_ODBC bridge: a thin
FFI layer over **smartwire**, our open-source C client library. No ODBC driver
manager, no DSN, no compiled PHP extension - enable `ext-ffi`, install the
`smartassociates-libnz` package, and query.

Verified live against classic **NPS 7.2** (MD5 auth) and current
**NPS 11.2** (SHA-256 auth).

## Requirements
- PHP ≥ 8.0 with `ext-ffi` enabled (`ffi.enable=1` in php.ini, or
  `php -d ffi.enable=1`).
- The `smartassociates-libnz` package installed for your platform (or pass
  an explicit path to `connect()`). See below.

This driver is an FFI binding over `smartwire` — install the
`smartassociates-libnz` package for your platform first. The driver finds the
library automatically at `/usr/local/lib/libsmartwire.{so,dylib}` or
`C:\Program Files\Smart Associates\Netezza\bin\smartwire.dll`. For a
non-standard prefix, set `SMARTWIRE_LIB` to the library's full path.

## Quick start

```php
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
`libPath`, `localDataDir`, `sslVerify` and `sslRootCert`. `connectKerberos()`
takes the same last four.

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
Packagist publication coming soon.

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. Part of our native-drivers programme; the first
FFI consumer of smartwire.

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
