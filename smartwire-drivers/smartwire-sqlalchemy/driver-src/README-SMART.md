# smartwire-sqlalchemy — Smart Associates build of IBM/nzalchemy (`0.2.16`)

Fork of [IBM/nzalchemy](https://github.com/IBM/nzalchemy) (the SQLAlchemy
dialect for IBM Netezza) with the fixes IBM never shipped. Pairs with our
internal `nzpy` build (`1.17.6+smart.x`), which carries the driver-level
charset and external-table fixes underneath.

## Why this exists

Stock nzalchemy 11.1.1 targets the SQLAlchemy 1.x API and breaks on modern
SQLAlchemy. Users hit "Can't load plugin", reflection crashes, and a
log-file lock that stops two processes running at once. This build fixes
all of that and is verified live on NPS 7.2 and NPS 11.2.

## What's fixed

**SQLAlchemy 2.0 compatibility (the headline).** Reflection was full of
1.x-only calls that raise on 2.0:
- bare SQL strings passed to `.execute()` (`get_schema_names`) →
  `ObjectNotExecutableError`. Wrapped in `text()`.
- kwarg-style bind parameters (`.execute(stmt, table_oid=x, schema=y)`) →
  2.0 requires a params dict. Converted every call site.
- `NetezzaInspector.get_view_names`/`get_table_oid` passed the Engine to a
  dialect method that calls `connection.execute()` → `'Engine' has no
  attribute 'execute'`. Now use the inspector's connection context.
- `has_table`/`has_sequence` lacked `**kw`, so the 2.0 Inspector's
  `info_cache=` kwarg crashed them. This is also IBM #11 ("has_table
  returns wrong result"): the "wrong result" was the crash. Fixed.

Result: connect, reflect (schemas/tables/views/columns/PK/FK/indexes/
has_table), `MetaData.reflect`, Core DML, multi-row insert, parameterised
queries and the ORM all work on SQLAlchemy 2.0 — verified against NPS 7.2
and NPS 11.2.

**IBM #14 — import-time log-file lock.** The module called
`logging.basicConfig(filename='nzalchemy.log')` at import, writing to the
process working directory. Two processes contended on one file lock, it
polluted every app's CWD, and it hijacked the host app's root logger. Now
a private module logger with a `NullHandler`; file logging is opt-in
(`NZALCHEMY_LOG_FILE`, `NZALCHEMY_LOG_LEVEL`) and PID-suffixed so
concurrent processes never collide.

**IBM #4 — source install crash.** `setup.py` read `../README.md`, which
is absent from the sdist, so `open(readme).read()` raised
`FileNotFoundError` and aborted the install (which also skips entry-point
registration, feeding the #15/#8 "Can't load plugin" reports). Read
defensively now.

**IBM #15 / #8 — "Can't load plugin".** Belt-and-braces: the bare
`netezza://` name is registered as a dialect (defaulting to the pure-Python
nzpy driver) via both entry points and `registry.register`, so
`create_engine` resolves even on an odd install. `netezza+nzpy://` and
`netezza+pyodbc://` keep working.

**SQLAlchemy 2.0 deprecation.** `nzpy.py` used the deprecated
`_ConnectionFairy.connection` (removed in 2.1) in `do_begin` /
`set_isolation_level`. Now prefers `driver_connection` with a 1.4 fallback.

**Packaging.** `install_requires` pins tested floors:
`SQLAlchemy>=1.4`, `nzpy>=1.17` (our smart build).

## Performance & tuning (reviewed, already correct)

- `supports_statement_cache = True` — the main SQLAlchemy 2.0 performance
  lever (compiled-statement cache). On, and verified engaging.
- `supports_multivalues_insert = True` — batched `INSERT ... VALUES (...)`.
- Reflection is `@reflection.cache` + info_cache backed.
- For genuine bulk load/unload, use Netezza external tables through the
  smart `nzpy` driver — orders of magnitude faster than row inserts, and
  charset-correct across NPS generations.

## Install

```bash
pip install smartwire-sqlalchemy        # from PyPI, from 0.2.12; installs smartwire too
# or the wheel files: the driver first
pip install smartwire-0.2.16-py3-none-any.whl
pip install smartwire_sqlalchemy-0.2.16-py3-none-any.whl
```

```python
from sqlalchemy import create_engine
engine = create_engine("smartwire://user:pass@host:5480/DB")
```

## Verified E2E (July 2026)

SQLAlchemy 2.0.51 AND 1.4.54, on NPS 7.2.1.11 (the NPS 7.2 lab appliance) and NPS 11.2.1.10 (the NPS 11.2 lab appliance):
full reflection matrix, Core + ORM DML, and a multilingual round-trip
(Cyrillic, Arabic, Hebrew, Chinese simplified + traditional, Japanese,
Korean, Greek, Danish æøå, emoji) through parameterised inserts and
`WHERE` lookups — byte-exact, carried by the smart nzpy charset fixes.

## smart.2 (July 2026) — packaging compliance only, no code change

The smart.1 wheel shipped without the Apache-2.0 LICENSE file — inherited
from upstream's packaging, where LICENSE sits one directory above setup.py
and `license="IBM"` is declared despite the Apache licence. The wheel now
carries `dist-info/licenses/LICENSE`, declares `license="Apache-2.0"`, and
every modified file carries a "Modified by Smart Associates" notice
(Apache-2.0 §4(b)). Fork base unchanged: IBM master a844fbe (Nov 2025),
which already supersedes the 11.1.1 and 11.1.2 PyPI releases.

## smart.3 (September 2026) — distribution renamed; pyodbc dialect loads on 2.0

- **Renamed off upstream's identity.** The wheel had shipped as `nzalchemy`,
  registered the global `netezza` SQLAlchemy dialect namespace (an IBM
  product mark), and declared a dependency on upstream's `nzpy` — which pip
  would resolve to IBM's own package, silently bypassing every fix in the
  paired driver fork. Now: distribution `smartwire-sqlalchemy`, import
  `smartwire_sqlalchemy`, URL scheme `smartwire://` (+ `smartwire+python`,
  `smartwire+pyodbc`), depending on `smartwire-python`. BREAKING:
  `netezza://` URLs become `smartwire://`; nothing else changes.
- **`smartwire+pyodbc` now imports on SQLAlchemy 2.0.** Upstream's pyodbc
  module did `from sqlalchemy import processors`, removed in SQLAlchemy 2.0,
  so the advertised pyodbc entry point could never load there. It now uses
  the package's own `processors` module, the same way the pure-Python
  dialect always has.

## smart.4 (September 2026) — typed results actually work

- **Every typed date/time/float-numeric fetch crashed as shipped** (upstream
  defect carried through smart.3): processors.py defined str_to_datetime /
  str_to_date / str_to_time / to_float / to_decimal_processor_factory inside
  py_fallback() but never exported them — upstream SQLAlchemy's
  `globals().update(py_fallback())` fallback call was lost when the module
  was derived — so building the result processor for any DateTime / Date /
  Time / float-Numeric column raised AttributeError. Now exported; verified
  by driving the dialect's result_processor path directly.
- **Fraction digits are now scaled correctly:** "12:00:00.5" parsed as 5 µs
  instead of 500000 µs (the regex captures digits, not microseconds, and the
  driver trims trailing zeros). Right-padded to 6 digits before conversion.
- pyodbc.py carries its Apache-2.0 §4(b) modification header (it was
  modified in smart.3 — URL scheme + the SQLAlchemy 2.0 processors import —
  but the header was missed).


## Transactions (#157, December 2026) — needs smartwire-python with #146

- The dialect sends no `BEGIN` text. `set_isolation_level` sent `BEGIN` on
  connect and on every pool return. The next user of the pooled
  connection inherited that open transaction; AUTOCOMMIT writes in it were
  rolled back at the next pool return.
- `do_begin` sends nothing and keeps the mode. It set `autocommit=False`,
  so `execution_options(isolation_level="AUTOCOMMIT")` was undone and the
  work was rolled back.
- `create_engine(isolation_level=...)` is used. The base dialect dropped it.
- Isolation levels: `AUTOCOMMIT` sets the driver's `autocommit=True`; every
  other valid level sets `autocommit=False`. NPS runs every transaction as
  SERIALIZABLE, so `get_isolation_level()` reports `AUTOCOMMIT` or
  `SERIALIZABLE`. An unknown level raises `ArgumentError`.
- The driver (#146, #154) sends `BEGIN` before the first statement of each
  transaction. Its `TransactionAbortedError` and `TransactionRolledBackError`
  are not disconnects: the pool keeps the connection.
- Tests: `test/transactions_157_test.py` (offline) and
  `test/transactions_157_live.py` (NPS 7.2 and 11.2, SQLAlchemy 1.4 and 2.0).
- #186: `is_disconnect` is True for the driver's `ConnectionClosedError` and
  for the `InterfaceError` texts of a lost socket ("communication error",
  "malformed server message", "connection closed"). SQLAlchemy then drops
  the dead connection; before, the pool gave it out again. Failed
  transactions and other `InterfaceError`s ("Cursor closed") are not
  disconnects. The raw socket errors that the driver can raise first
  (`ConnectionResetError`, `BrokenPipeError`, `ConnectionAbortedError`,
  `socket.timeout`) are disconnects too: the dialect raises them as
  `ConnectionClosedError`, because SQLAlchemy asks `is_disconnect` only for
  DBAPI errors. File errors of `local_data_dir` and "connection busy" are
  not disconnects. `do_close` skips a connection the driver closed already.
  Tests: `test/transactions_157_driver_test.py` (the real
  driver on a scripted server) and the DROP SESSION check in
  `test/transactions_157_live.py`.

## Unreleased (December 2026) - String and Unicode get a default length (#851)

- NPS refuses `VARCHAR` and `NVARCHAR` without a length. `String()`,
  `Unicode()`, `VARCHAR()` and `NVARCHAR()` with no length now compile to
  `VARCHAR(n)` or `NVARCHAR(n)`, in DDL and in `CAST`. n is
  `dialect.text_length` (default 4000, the same default as `Text`). A given
  length wins. Set `engine.dialect.text_length` to change it. NPS limits a
  row to 65535 bytes, and the NPS maximum is 64000 for `VARCHAR` and 16000
  for `NVARCHAR`.
- `Unicode()` with no length raised `TypeError`. It compiles now.

## Unreleased (December 2026) - indexes are skipped (#850)

- NPS has no indexes and refuses `CREATE INDEX`. The dialect now compiles
  `CreateIndex` and `DropIndex` to nothing, sends nothing, and logs a
  WARNING on the `smartwire_sqlalchemy` logger. This covers `create_all`,
  `Column(index=True)`, `Index(...)` and the pandas `to_sql` default
  `index=True`. The table is created without the index.
- `UNIQUE` constraints (`Column(unique=True)`, `UniqueConstraint`) are not
  indexes. They stay in `CREATE TABLE`. A `UNIQUE` `Index(...)` is skipped
  with a louder WARNING, because it no longer keeps uniqueness. NPS does not
  enforce `UNIQUE` in any case.

## 0.2.16 (December 2026) - follows the SmartWire driver release

- No change of the dialect after 0.2.15. The version follows smartwire 0.2.16,
  which fixes abandoned connections (#1181).

## 0.2.15 (December 2026) - the unified SmartWire release

- The version is 0.2.15, the version of every SmartWire driver in this release.
  No change of the dialect after 0.2.14.

## 0.2.14 (December 2026) - the dialect needs the name fold of smartwire 0.2.14

- The dialect quotes every stored name that it passes to `smartwire.catalog.ddl_statements`, so a mixed-case name stays exact. That needs the fold of smartwire 0.2.14 (a plain name folds, a quoted name keeps its case). The dependency is now `smartwire>=0.2.14`. smartwire 0.2.13 is on PyPI with no fold: it reads the quotes as part of the name and reports a table that is there as missing.
- The import of `smartwire_sqlalchemy` fails with a clear error when the installed smartwire has no `fold_name`.
- The version follows the SmartWire release: the four SmartWire Python packages have one version, and the driver 0.2.14 adds the bulk load.
- No other change of the dialect.

## 0.2.13 (December 2026) - the catalog queries come from the shared catalog file (#1019)

- #1019: every reflection method of the dialect reads the catalog through `smartwire.catalog`, which takes each query from the file `catalog-queries.json` that all SmartWire drivers share. Before, each method held its own SQL text. The dependency is now `smartwire>=0.2.14`.
- New: `Inspector.get_sequence_names()`, and on the SmartWire inspector `get_procedure_names()`, `get_procedures()`, `get_ddl(kind, name, schema=None, **more)` and `get_ddl_statements(...)` for a table, a view, a procedure, a sequence or a synonym.
- `get_view_definition()` of a view that is not there raises `NoSuchTableError`. Before, it returned `None`.
- `has_table()` is also true for a view, as SQLAlchemy 2.0 defines it.
- `Inspector.get_foreign_table_names()` returns the external tables. Before, its query read a column that `_v_table` does not have, so every call failed.
- A URL option `?json_encoding=auto|utf8|latin9` reaches the driver (#1063).

## 0.2.12 (December 2026) - on PyPI, the driver dependency is `smartwire` (#941)

- The version is now the SmartWire release number, the same for every SmartWire Python package. PyPI refuses a local version such as `11.1.1+smart.23`. The IBM base (nzalchemy master a844fbe, after 11.1.1) is named in the package description. The code is the code of `11.1.1+smart.23`.
- The dependency is now `smartwire>=0.2.12`, the new name of the driver distribution. Before, it was `smartwire-python>=1.17.6`, which no new driver version can satisfy.
- `Requires-Python` is now `>=3.9`, as for the driver. Before, no limit was declared.
- The PyPI page is `PYPI.md` in this folder.

## smart.23 (December 2026) - star import works (#891)

- `__all__` had a missing comma (`"UNICODE" "ARRAY"` became one string) and
  names that the module never defines (`ARRAY`, `dialect`, `HSTORE`, `JSON`
  and others). `from smartwire_sqlalchemy import *` raised `AttributeError`.
  `__all__` now lists only names the module defines. Test:
  `test/star_import_891_test.py`. The upstream nzalchemy has the same defect.

## smart.22 (December 2026) - commit error keeps the server reason, more quoted keywords (#806, #807)

- `DataFrame.to_sql` swallowed the server error of a failed statement and then
  committed. The driver `commit()` of a failed transaction raised
  `TransactionRolledBackError` with no reason. The dialect now keeps the first
  server error of the transaction and chains it as `__cause__`; its text is in
  the message. Tests: `test/commit_error_806_test.py`.
- `NPS_EXTRA_RESERVED_WORDS` (`base.py`) adds the words that NPS refuses as a
  bare column name and the PostgreSQL list lacks (`dec`, `first`, `last`,
  `rows`, `range`, `partition`, `nulls`, `minus`, `exclude` and more),
  measured on NPS 11.2 and 7.2. Tests: `test/reserved_words_807_test.py`,
  live `test/bulk_806_807_live.py`.

## smart.21 (December 2026) - Interval gives timedelta (#679)

- An `Interval` column gave the text `'3 days 04:00:00'`. It now gives
  `datetime.timedelta`, also for negative parts and for a reflected
  `INTERVAL` column. An interval with a year or a month has no fixed length
  in a `timedelta`: the read raises `ValueError`, it does not guess.
  Upstream: nzalchemy a844fbe has the same defect. Tests:
  `test/interval_read_679_test.py`, `test/interval_read_679_live.py`.

## smart.20 (December 2026) - Decimal binds stay exact (#678)

- A `Decimal` bound to a `Numeric` column was sent as a float, so
  NUMERIC(18,0) and NUMERIC(38,10) values with more than 15 to 17 digits
  lost digits on INSERT with no error. The dialect now sets
  `supports_native_decimal = True` and the Numeric type keeps the `Decimal`.
  Upstream: nzalchemy a844fbe has the same defect. Tests:
  `test/decimal_bind_678_test.py`, `test/decimal_bind_678_live.py`.

## smart.19 (December 2026) — table options and CreateTableAs binds (#500)

- Table options `nzdbapi_distribute_on` and `nzdbapi_organize_on` (#500).
  Each takes a list of column names; `nzdbapi_distribute_on="random"`
  gives `DISTRIBUTE ON RANDOM`. Example:
  `Table("t", md, ..., nzdbapi_distribute_on=["k"], nzdbapi_organize_on=["d"])`.
  `get_table_options` returns both keys, so reflected metadata keeps them.
  The package registers the dialect name `nzdbapi`, so SQLAlchemy checks
  these options and refuses an unknown `nzdbapi_*` option.
- `CreateTableAs` compiles its Select with the dialect. Bound values reach
  the driver as parameters; before, the SQL held the text `:nm_1`. The
  dialect quotes the table name and the key columns when they need quotes;
  a name in double quotes stays as written. Tests:
  `test/table_options_500_test.py`, `test/table_options_500_live.py`.

## smart.18 (December 2026) — Alembic support (#497)

- Alembic works with the dialect (#497). The package registers an Alembic
  impl for the dialect name `nzdbapi` when Alembic is installed. Before,
  Alembic raised `KeyError: 'nzdbapi'`. `op.drop_column` renders
  `DROP COLUMN c RESTRICT`. `op.alter_column(type_=...)` renders
  `MODIFY COLUMN (c type)`; NPS allows only a longer VARCHAR or NVARCHAR.
  `op.create_index` and `op.drop_index` raise `NotImplementedError`: NPS
  has no indexes. NPS refuses `ADD COLUMN` in a transaction block, so run
  migrations with AUTOCOMMIT. In `env.py`, `run_migrations_online()`:

  ```python
  with connectable.connect() as connection:
      connection = connection.execution_options(isolation_level="AUTOCOMMIT")
      context.configure(connection=connection, target_metadata=target_metadata)
      with context.begin_transaction():
          context.run_migrations()
  ```

  NPS cannot change the nullability of a column (`ALTER COLUMN ... SET NOT
  NULL` is refused). Tests: `test/alembic_497_test.py`,
  `test/alembic_497_live.py`.

## smart.17 (December 2026) — typed numeric bind parameters (#499)

- Integer, BigInteger, SmallInteger, Float and a Numeric with a precision
  bind as `CAST(? AS <type>)` on SQLAlchemy 2.0 (#499). The driver sends
  parameters untyped and NPS reads them as VARCHAR, so
  `sum(case((c > 1, 1), else_=0))` and `literal(0.1) + literal(0.2)`
  failed. A Numeric with no precision has no cast: NPS reads `NUMERIC` as
  `NUMERIC(18,0)` and a cast would cut the decimals. Tests:
  `test/bind_casts_499_test.py`, `test/bind_casts_499_live.py`.

## smart.16 (December 2026) — distinct(col) refused (#498)

- `select().distinct(col)` raises `CompileError` (#498). NPS has no
  `DISTINCT ON`. Before, the compiler gave a plain `DISTINCT` and returned
  other rows with no error. Tests: `test/distinct_on_498_test.py`,
  `test/distinct_on_498_live.py`.

## smart.15 (December 2026) — TIMETZ reflection and Enum (#435)

- A `TIMETZ` column reflects as `TIMETZ`, a `TIME` with `timezone=True`.
  Before, it reflected as `TIMESTAMP`. The duplicate `"time with time
  zone"` key of `ischema_names` is gone. `sqlalchemy.Enum` works as a
  non-native `VARCHAR`; before, every use raised `TypeError ... '_enums'`
  (#435). Tests: `test/timetz_enum_435_test.py`,
  `test/timetz_enum_435_live.py`.

## smart.14 (December 2026) — no multi-row VALUES (#434)

- `supports_multivalues_insert` is False (#434). NPS refuses a multi-row
  `VALUES` list. `insert().values([...])` and pandas
  `to_sql(method="multi")` now raise a clear `CompileError` before they
  reach the appliance. The default `to_sql` (executemany) inserts every
  row. Tests: `test/multivalues_434_test.py`, `test/multivalues_434_live.py`.

## smart.13 (December 2026) — generic types give valid NPS DDL (#433)

- Generic types compile to DDL that NPS accepts (#433). `Float(p)` with
  p > 15 (pandas float64 gives `Float(53)`) is `DOUBLE PRECISION`. `Text`
  is `VARCHAR(n)` and `UnicodeText` is `NVARCHAR(n)`, with n the given
  length or `dialect.text_length` (default 4000). `LargeBinary` is
  `VARBINARY(n)`, with n the given length or `dialect.binary_length`
  (default 32000). NPS limits a row to 65535 bytes; change the defaults on
  `engine.dialect` when a table needs other lengths. Tests:
  `test/types_ddl_433_test.py`, `test/types_433_live.py`.

## smart.12 (December 2026) — reflected names match the columns (#432)

- Reflection returns every name in the case of `get_columns` (#339):
  table, view, primary key, foreign key and unique constraint names and
  columns. Before, the keys were upper case and the columns lower case, so
  an autoloaded table had no primary key and no foreign keys, `automap`
  mapped no class, and `reflect(only=...)` and `pandas.read_sql_table`
  failed. The primary key keeps its key order, and a composite foreign key
  is one constraint (#432). Tests: `test/reflection_names_432_test.py`,
  `test/reflection_432_live.py`.

## smart.11 (December 2026) — typed results from smartwire-python #342

- smartwire-python 1.17.6+smart.36 gives date, time and datetime objects.
  The DATE, TIME and TIMESTAMP result processors now convert only text
  (the driver option `text_values=True` gives text). Before, SQLAlchemy
  2.x raised `TypeError: fromisoformat: argument must be str` for an
  object, also for a DATE from a query with no table.

## smart.10 (December 2026) — error classes keep ProgrammingError for one release

- smartwire-python 1.17.6+smart.29 (#337) raises IntegrityError, DataError
  and OperationalError for server errors. This dialect maps them to
  `sqlalchemy.exc.ProgrammingError` for one release, so that code that
  catches `ProgrammingError` keeps working. The next release removes the
  map: then SQLAlchemy raises `sqlalchemy.exc.IntegrityError`,
  `DataError` or `OperationalError` for these errors. Change your except
  clauses now; `sqlalchemy.exc.DBAPIError` catches all of them.

## smart.9 (December 2026) - reflection for a normal user (#339)

- `get_table_comment` reads the user view `_v_object_data`, not the system
  table `_t_description`, so `autoload_with` works for a normal user.
- `get_columns` returns names through `normalize_name` (lower case for a
  case-insensitive name). Test: `test/reflection_339_test.py`.

## smart.7 (December 2026) - NULL in a NUMERIC column (#338)

- The result processor for NUMERIC (OID 1700) was `decimal.Decimal`, which
  raises TypeError for None. It now returns None for a NULL.
  Test: `test/null_numeric_338_test.py`.


## smart.6 (December 2026) — typed options in the URL query (#277)

- `?securityLevel=2` in a URL reached `smartwire.connect()` as the string
  `'2'`, and the driver refused it (#231). `?kerberos=false` and
  `?tcp_keepalive=false` read as true (a non-empty string).
  `create_connect_args` now converts each option by the type of its default
  in `smartwire.connect()` (bool or int; `timeout` is a number), and raises
  `ArgumentError` for a value that is not of that type.
- Built against smartwire-python 1.17.6+smart.23.

Verified live on NPS 11.2 and 7.2: `?securityLevel=2&tcp_keepalive_idle=30`
gives a TLS session with keepalive idle 30 s; `?securityLevel=1&tcp_keepalive=false`
gives a cleartext session with keepalive off.

## smart.5 (December 2026) — release 0.2.8 (#220)

- `Session` and `engine.begin()` rollback undoes the work after the first commit (#157). `do_begin` sends nothing and keeps the mode, so `isolation_level="AUTOCOMMIT"` is honoured; the driver sends `BEGIN` itself before the first statement.
- The dialect detects a dead connection (`is_disconnect`, #186), so the pool drops it.
- Built against smartwire-python 1.17.6+smart.21.
