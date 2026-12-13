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

## Bulk load (CATALOG-AND-LOAD.md section 7)
One external-table INSERT for each call. The rules come from the copy of
`bulk-load.json` (`SmartWireLoad::SHIPPED_JSON`, byte-equal, checked by
`test/bulk_load_b2_test.php`; `--update` copies the master in).
```php
$r = $nz->loadRows('orders', [[1, 'a'], [2, null]], ['id', 'name']);   // new table: types from every value
$r = $nz->loadCsv('orders', '/data/orders.csv', maxErrors: 5);          // header line names the columns
$r->getInserted(); $r->getRejected(); $r->getBadRows();                  // bad rows: row, line, column, type, reason
```
Names fold with `foldName()` (plain names trimmed; a plain dotted name is
refused). `MAXERRORS` is `$maxErrors + 1`. More logged bad rows than
`$maxErrors` throws `SmartWireBadRowsException` (22000); else the server
SQLSTATE. No transaction open: BEGIN, CREATE, INSERT, COMMIT (ROLLBACK on
failure). In the caller's transaction: no COMMIT; a failure after the INSERT marks
the transaction failed (only ROLLBACK runs; `commit()` rolls back, 40000).
Work dir 0700, file 0600, deleted always (WARNING when the delete fails).
Every `--` scanner ends a
comment at CR or LF; for libsmartwire the driver adds an LF after a CR
that ends a `--` comment (`SmartWireCatalog::lineEndsForC()`), refuses an
unterminated literal in SQL with placeholders, and refuses `SET DATESTYLE`
also with a quoted name or comments.
Messages and WARNINGs: fixed text only ("refused by the server", count,
row, line, column, type); no part of the server reason; LATIN9 refusal
gives U+XXXX and the position only.
C limits (libsmartwire 0.2.12, the C batch fixes them):
- maxErrors 0 and one bad row: parser abort ('x'), the connection closes,
  the server error is lost. On NPS 7.2 a client close mid-answer can restart
  the appliance (about 5 min): never do this on 7.2.
- local_data_dir set: `<base>.nzlog` and `<base>.nzbad` (the rejected rows)
  stay at the top of local_data_dir, umask mode; the user must delete them.
  No bad rows are named then.
- The library serves any file that the server names.
Tests: `test/bulk_load_b2_test.php`, `test/line_end_b2_test.php` (offline),
`test/load_c_gaps_b2_test.php` (fails until the C library closes the gaps,
not in CI). Live: `test/bulk_load_b2_live.php` (`SMARTWIRE_TEST_PARSER_ABORT=1`
adds the parser-abort case; never on NPS 7.2).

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
