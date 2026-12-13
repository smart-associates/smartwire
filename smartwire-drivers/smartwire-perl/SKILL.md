---
name: smartwire-perl
description: Smart Associates pure-Perl driver for IBM® Netezza® (NPS) — Smart::Wire::Client wire protocol + DBD::SmartWire DBI adapter, no ODBC, no XS. Use when building/continuing the Perl driver or connecting Perl scripts/ETL to Netezza. Driver #4 of the native-drivers program; announces as ODBC (the universal client type).
---
# Netezza Perl Driver (Smart Associates) — `Smart::Wire::Client` + `DBD::SmartWire`

Driver #4 of the native-drivers program. Two layers, both pure Perl (no XS,
no compiler, no CPAN build chain):
- **`Smart::Wire::Client`** — the NPS wire protocol over IO::Socket::INET using
  only core modules (Digest::MD5/SHA, MIME::Base64, Math::BigInt);
  IO::Socket::SSL (an RPM on every distro) for optional TLS.
- **`DBD::SmartWire`** — a thin DBI adapter over it, so existing DBI code and
  tooling work unchanged (`dbi:SmartWire:host=...;database=...`).

## Design decisions (locked)
- **Announce as ODBC (client type 2) — the universal client type.** One code path for
  NPS 7 + NPS 11; `REMOTESOURCE 'odbc'` in external-table SQL.
- Ported from the fully-debugged JDBC/Rust/.NET references — passed the full
  live E2E on the first run.
- **CPAN publication is GATED** — nothing outside our GitHub until the user
  explicitly says. The blog says "coming soon".
- **Kerberos through the CPAN module GSSAPI, loaded only on request** (#984,
  2026-12-11; replaces the 2026-07-29 decision "Kerberos unavailable"). RHEL
  ships it as perl-GSSAPI and Debian/Ubuntu as libgssapi-perl, so no compiler
  is needed on the common systems. `kerberos => 1` loads it; a password login
  still needs only core Perl. Exchange: legacy krb5_sendauth (code 2), as the
  Python and C drivers; mutual authentication is required. Code in
  `lib/Smart/Wire/Kerberos.pm`.

## Status — COMPLETE & live-tested (2026-07-22)
All verified on BOTH the NPS 7.2 lab appliance (NPS 7.2, MD5) and the NPS 11.2 lab appliance (NPS 11.2, SHA-256):
- connect/auth/bootstrap; both result formats (PG 'D' + dbos 'X'/'Y' full
  type matrix, numeric ≤38 via Math::BigInt with manual two's-complement
  sign, LATIN9 char/varchar, UTF-8 n-types); error-drain on 'E'.
- `query_params` injection-safe '?' binding (hostile input inert).
- `do()` returns real affected-row counts from command tags.
- External tables both directions + .nzlog/.nzbad; NUL-in-path handled.
- TLS security_level 2/3 via IO::Socket::SSL: TLS 1.2 minimum, @SECLEVEL=1,
  DEFAULT plus the static-RSA AES suites NPS 7.2 needs (#179). A TLS 1.0-only
  server fails with "set enable_tls_v12 = true in postgresql.conf (NPS 7.x)
  and restart".
- DBI layer: prepare/execute/fetchrow/selectall/do/ping, NUM_OF_FIELDS/
  NAME attrs, AutoCommit honesty (refuses AutoCommit=0), DESTROY finishes
  prefetched handles (no "cleared whilst still active" warnings).

## Catalog (`Smart::Wire::Catalog`)
Every query and DDL rule is a row of `lib/Smart/Wire/catalog-queries.json`
(a byte copy of the shared file: never edit the copy). Wrappers: `tables`,
`columns`, `keys`, `ddl`, and `table_sizes`, `sessions`, `running_queries`,
`query_history`, `users`, `groups`, `group_members`, `functions`,
`aggregates`, `objects`, `plain_views`, `external_table`, `export_ddl`.
```perl
my $sizes = Smart::Wire::Catalog::table_sizes($c, schema_pattern => 'ADMIN');
my $stmts = Smart::Wire::Catalog::export_ddl($c, 'ADMIN', objects => ['table', 'view']);
```
`export_ddl` reads its order from the file section `ddl.export`. No such
schema is an error with `->not_found`. A refused object stops the export.
The offline test is `test/catalog_1020_test.pl`; `test/catalog_1020_fixture.py`
rewrites `catalog_1020_expected.json` from `packaging/catalog_queries.py`.

Names (batch B1): a plain name or `LIKE` pattern folds to the server
`identifier_case` (`export_ddl($c, 'admin')` exports ADMIN). A double-quoted
name keeps its case (`'"MixedCase"'`; `""` is one quote). `query()` and the
DBI standard methods (`table_info`, `column_info`, `primary_key_info`,
`foreign_key_info`) do not fold. `fold_name`, `identifier_case` and
`fold_params` are the one name rule; the bulk load reuses them. Raw catalog
text in DDL (default, view definition, procedure body) is refused when it has
a `;` outside a literal, an open literal or comment, a trailing `--`, a NUL,
or `END_PROC`. Block comments nest in every scanner (`_code_positions`,
`_block_comment_end`). A NULL in a `{f:literal}` or `{f:ident}` is an error.
Small API: `$c->transaction(sub {...})`, `$dbh->func(sub {...}, 'sw_transaction')`,
`connect(on_connect => sub {...})`, `$c->status_message`,
`$dbh->{sw_statusmessage}`, `$sth->{sw_statusmessage}`, `$sth->{sw_rownumber}`.
Tests: `test/catalog_names_b1_test.pl`, `test/api_b1_test.pl`.

## Bulk load (`Smart::Wire::Load`, batch B2)
One `INSERT ... SELECT * FROM EXTERNAL '<file>'` from a private client file
(directory 0700, file 0600, inside `local_data_dir` when it is set, deleted
in every case). Every rule is a row of `lib/Smart/Wire/bulk-load.json`, a
byte copy of `smartwire-drivers/bulk-load.json`: never edit the copy.
```perl
my $res = Smart::Wire::Load::load_rows($c, 'orders', [[1, 'a'], [2, 'b']], columns => ['id', 'name']);
my $csv = Smart::Wire::Load::load_csv($c, 'orders', '/data/orders.csv', max_errors => 10);
printf "%d inserted, %d rejected\n", $csv->inserted, $csv->rejected;
```
DBI: `$dbh->func('orders', \@rows, 'sw_load_rows')`, `$dbh->func('orders', $path, 'sw_load_csv')`.
`inserted` comes from the INSERT tag; `MAXERRORS` is `max_errors + 1`. More
bad rows than `max_errors` raise `Smart::Wire::Load::BadRowsError`. The load
never commits a caller transaction (open transaction, `transaction()`, DBI
AutoCommit off). Names go through `Catalog::fold_name`. The client guard
(`_load_expect` in `Client.pm`) serves only the load file (same device and
inode), refuses every unload and any log outside the work directory, and keeps
the `.nzlog` in memory. A parser abort (`x`) is read on to `Z`, so the
connection stays usable. Error texts never hold a field value.
Tests: `test/bulk_load_b2_test.pl` (offline, fake server
`test/fake_nps_b2.pl`), `test/bulk_load_b2_e2e.pl` (live, both appliances).

## Test
```bash
perl test/live_e2e.pl   # full live matrix (Smart::Wire::Client), both gens
perl test/dbi_e2e.pl    # DBI layer, both gens
perl test/tls_e2e.pl    # TLS live, both gens
```

## Acceptance bar (met)
Connect + query + params on NPS 7.2 AND 11.2; multilingual round-trip incl.
LATIN9; external tables both gens; injection-safe params; TLS. Lab: the NPS 7.2 lab appliance / the NPS 11.2 lab appliance, DEVELOPMENT, the lab admin login (local config only); clean up
perl_* test tables after E2E.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
