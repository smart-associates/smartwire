---
name: smartwire-php
description: PHP driver for IBM® Netezza® (NPS) via FFI over smartwire — no ODBC, no PDO_ODBC bridge, no compiled extension. Use when connecting PHP/Laravel/Symfony apps to Netezza. Phase-2 item built on smartwire; announces as ODBC (the universal client type) through the C library.
---
# SmartWire PHP Driver (Smart Associates) — `SmartAssociates\SmartWire`

Phase-2 driver: a thin PHP layer over **smartwire** (the C library) via PHP's
built-in FFI extension. No ODBC, no PDO_ODBC bridge, no compiled PHP
extension — just `ffi.enable=1` and the `smartwire` C library package
installed for the platform. This is the first consumer proving the
smartwire-as-FFI-foundation thesis.

## Design decisions (locked)
- **All protocol work is in smartwire** (announces ODBC — the universal client type — for
  one code path across NPS 7 + 11); this file only marshals PHP<->C.
- API: `SmartWire::connect(host,db,user,pw[,port,securityLevel,libPath])` →
  `query(sql)` (array of rows keyed by column name, value string|null=NULL),
  `queryParams(sql,[..])` (smartwire's injection-safe `?`; null entry = SQL NULL,
  false = '0', true = '1'; an array param throws), `queryResult(sql[,params])`
  (a SmartWireResult; `getValues()` keeps duplicate column names),
  `execute(sql)` (count), `updateCount()`, `close()`. (#235) query() and
  queryParams() throw on duplicate column names, SQL with a NUL byte throws
  before the send, and every call after close() throws "connection closed".
- **PHP-FFI portability gotcha** (drove the two guards in the code): PHP 8.0
  auto-converts `const char*` returns to PHP `string` (NULL→`null`), and a
  NULL struct-pointer return (failed statement) can arrive as PHP `null`
  rather than a CData NULL. `cstr()` and the `$x === null || FFI::isNull($x)`
  guards handle both representations.
- No vendored binary ships in this repo (a Linux `.so` cannot ride inside a
  macOS `.pkg`/Windows `.msi`). The driver depends on the separate
  `smartwire` C library package and resolves it at runtime from
  `/usr/local/lib/libsmartwire.so` (Linux), `/usr/local/lib/libsmartwire.dylib`
  (macOS), or `C:\Program Files\Smart Associates\Netezza\bin\smartwire.dll`
  (Windows) — see `libraryPath()` in `src/SmartWire.php`. `SMARTWIRE_LIB`
  overrides the search for non-standard prefixes (e.g. pointing at a local
  `make` build in `../smartwire-c/build/`).
- **Packagist publication is GATED** — nothing outside our GitHub until the
  user explicitly says. The blog says "coming soon".

## Status — COMPLETE & live-tested (2026-07-22)
Both the NPS 7.2 lab appliance (NPS 7.2, MD5) and the NPS 11.2 lab appliance (NPS 11.2,
SHA-256): full type matrix (D + dbos, via smartwire), injection-safe params,
update counts, external tables round-trip, TLS levels 2+3, error-drain
(dropping a nonexistent table then continuing).

## Catalog extension (CATALOG-AND-LOAD.md sections 3 to 5)
All of it runs on the SQL path through `catalogQuery()`; no C function is new.
```php
$nz->tableSizes('ADMIN'); $nz->sessions(); $nz->runningQueries(); $nz->queryHistory();
$nz->users(); $nz->groups(); $nz->groupMembers(); $nz->functions('ADMIN'); $nz->aggregates('ADMIN');
$nz->objects('ADMIN', 'ORD%', 'VIEW'); $nz->plainViews('ADMIN'); $nz->externalTable('ADMIN', 'EXT_T');
echo $nz->ddl('external_table', 'ADMIN', 'EXT_T');
$statements = $nz->exportDdl('ADMIN', null, ['table', 'view']); // order comes from ddl.export in the file
```
`exportDdl()` exports six kinds (sequence, table, external_table, view,
procedure, synonym). A missing schema throws `42704`. An empty `objects` list
throws. A refused object stops the export and is named in the error.
Names follow SQL: a plain name folds to the server's `identifier_case`
(`$nz->exportDdl('admin')` exports ADMIN; `columns('admin','orders')` reads
ADMIN.ORDERS); `'"Orders"'` keeps its case. `catalogQuery()` does not fold.
`foldName()` is the one fold function. A raw catalog fragment with a `;`
outside literals, an open literal, a trailing `--` comment, or `END_PROC` in
a body is refused (#944); `/* */` nests and `--` ends at CR or LF.
Small API: `transaction($fn)` refuses nesting and `commit()`, `rollBack()` or
COMMIT/ROLLBACK SQL inside; `connect(..., onConnect: fn)`; `statusMessage()`.
Tests: `test/catalog_952_test.php`, `test/catalog_names_b1_test.php`,
`test/api_b1_test.php` (offline). Live: `test/catalog_ext_live.php`, `test/b1_live.php`.

## Test
```bash
# build smartwire first (once): (cd ../smartwire-c && make)
# then point at it via SMARTWIRE_LIB (or install the smartwire package system-wide)
SMARTWIRE_LIB=$(cd ../smartwire-c && pwd)/build/libsmartwire.so \
  php -d ffi.enable=1 test/live_e2e.php   # both gens
SMARTWIRE_LIB=$(cd ../smartwire-c && pwd)/build/libsmartwire.so \
  php -d ffi.enable=1 test/tls_e2e.php    # TLS both gens
```

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
