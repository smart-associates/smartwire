# Changelog

This file lists the unified releases of the SmartWire drivers. Each driver also has its own `CHANGELOG` or release notes in its folder in [`smartwire-drivers/`](smartwire-drivers/). The full notes of each release are on the [releases page](https://github.com/smart-associates/smartwire/releases).

## Version lines

- Most drivers use the unified line 0.2.x.
- The Python async group (`smartwire-async`, `smartwire-arrow`, `smartwire-singer`) uses the 0.3.x line. Version 0.3.30 matches 0.2.15.
- Version 0.2.16 of the Python packages `smartwire`, `smartwire-python`, `smartwire-sqlalchemy` and `smartwire-pyida` is a Python-only release.
- NuGet 0.2.16 is a .NET-only package release. The assembly version stays 0.2.15.

## py-v0.2.16 (2026-12-26)

Python-only release: `smartwire`, `smartwire-python`, `smartwire-sqlalchemy` and `smartwire-pyida`. No other driver changed.

- The garbage collector no longer causes a deadlock on an abandoned connection. It frees the connection and ends its session (#1181).
- A connect that fails after the login closes its session (#1181).
- `smartwire-pyida` drops the temporary views that stayed after a failed column read and after `close()`. `close()` never commits uncommitted work.

## dotnet-v0.2.16 (2026-12-16)

.NET-only release. No other driver changed.

- The .NET driver targets net8.0, net10.0 and net11.0 (#1159).
- The offline .NET tests run on net10.0 and net11.0 in CI.
- The four .NET installers are rebuilt with the new assembly (#1160).
- The commit id is no longer in the .NET assembly.

## 0.2.15 (2026-12-13)

First unified release since 0.2.11. All drivers are at 0.2.15.

New:

- Bulk load in every driver that can read files: one external-table INSERT from a private temporary file, with `maxErrors` and the exact row count. The rules are data (`bulk-load.json`).
- Catalog and DDL functions: table sizes, sessions, running queries, query history, users, groups, functions, aggregates, views, external tables and the DDL export of a schema.
- JDBC: a `PreparedStatement` batch of 1000 rows or more loads through one external table.
- Python: Arrow and pandas load, an optional native decoder, Airbyte and Singer bulk load.
- R: identifier folding like SQL.
- The catalog and load API in C, Elixir, Perl, Julia, Ruby, PHP, Node, .NET, Go, Rust and Python async.
- DBeaver plug-in 0.2.15 (separate release).

Fixed:

- A CR ends a `--` comment in the SQL scanners, as NPS does.
- The drain after a server error frame. A failed load in an open transaction marks the transaction failed.
- Unsafe catalog text in DDL is refused. A NULL name no longer becomes the name "null".
- Python: a drain timeout. C: a transaction left open on a stream.

Faster: JDBC SELECT over many column types (2.0 times); Python, R and Rust row decode.

## 0.2.11 (2026-12-10)

Packaging fix. The drivers did not change.

- Ubuntu and Debian: `dpkg -r smartwire` removes the C package completely.
- Red Hat and Fedora: `rpm -e` removes the package folders.
- macOS: the PHP, .NET and JDBC installers keep the shared setup scripts when the old Rust package is still registered.

## 0.2.10 (2026-12-10)

- C library and PHP over TLS: a broken connection no longer kills the host process with SIGPIPE. The caller gets an error.
- Installers: each package has its own setup folder, so removing one package keeps the setup scripts of the others.

## 0.2.9 (2026-12-10)

First release of the SmartWire drivers on GitHub.

- Installers for the C library, PHP, JDBC and .NET on Linux, Windows and macOS.
- Python wheels: smartwire-python, smartwire-sqlalchemy and smartwire-pyida.
- An unload no longer overwrites an existing client file unless you set the overwrite or timestamp option.
- Python: `ssl=` set to anything but None or False refuses a server that does not offer TLS.
- `executemany` under autocommit is all-or-nothing in one transaction.

Versions 0.2.12 to 0.2.14 have no unified release. Their changes are in 0.2.15 and in the per-driver tags (for example `py-v0.2.13`, `node-v0.2.14`, `rust-v0.2.13`).
