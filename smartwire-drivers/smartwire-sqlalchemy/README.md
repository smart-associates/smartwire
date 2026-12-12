# smartwire-sqlalchemy - Smart Associates build for IBM® Netezza® (`0.2.13`)

The SQLAlchemy dialect for IBM Netezza Performance Server (NPS) and IBM
PureData System for Analytics. Install it with `pip install smartwire-sqlalchemy`.
The PyPI page of the package is [`driver-src/PYPI.md`](driver-src/PYPI.md).

A maintained build of **[IBM/nzalchemy](https://github.com/IBM/nzalchemy)**,
the open-source SQLAlchemy dialect for IBM Netezza, brought up to
SQLAlchemy 2.0. Stock 11.1.1 targets the SQLAlchemy 1.3 era and does not
work on 1.4 or 2.0. Verified live against classic **NPS 7.2** and current
**NPS 11.2**, under **SQLAlchemy 2.0 and 1.4**.

Without a working dialect, Netezza is invisible to pandas `read_sql`,
Superset, Airflow and Alembic, all of which speak SQLAlchemy URLs and
nothing else.

## What this build fixes

| Defect | Upstream issue | Symptom |
|---|---|---|
| Dialect will not register | [#15](https://github.com/IBM/nzalchemy/issues/15), [#8](https://github.com/IBM/nzalchemy/issues/8) | `Can't load plugin: sqlalchemy.dialects:netezza.nzpy` |
| Reflection crashes on modern SQLAlchemy | - | Raw SQL needs `text()`, bind parameters need a dict, the inspector was handed an Engine where a Connection is required |
| `has_table` signature | [#11](https://github.com/IBM/nzalchemy/issues/11) | Reported upstream as "returns the wrong result"; it never returned at all, it raised |
| Import-time log file lock | [#14](https://github.com/IBM/nzalchemy/issues/14) | Two processes on one host cannot both use the dialect. Disqualifying for any real deployment |
| Install from sdist | [#4](https://github.com/IBM/nzalchemy/issues/4) | `setup.py` reads a README outside the package and crashes |
| `driver_connection` deprecation | - | Deprecation warnings on 2.0 |

The full reflection matrix now passes on both appliance generations under
SQLAlchemy 2.0 and 1.4, including a multilingual round-trip through the ORM.

## Install

```bash
pip install smartwire-sqlalchemy        # from PyPI, from 0.2.12; installs smartwire too
```

Or install the two wheels in `wheels/`, the driver first:

```bash
pip install wheels/smartwire-0.2.13-py3-none-any.whl
pip install wheels/smartwire_sqlalchemy-0.2.13-py3-none-any.whl
```

From 0.2.12 the version is the SmartWire release number (before:
`11.1.1+smart.N`), and the driver dependency is `smartwire` (before:
`smartwire-python`). Read "Upgrade from a repository wheel" below before you
install 0.2.12 over an old wheel.

```python
from sqlalchemy import create_engine
engine = create_engine("smartwire://user:pass@host:5480/DB")
```

Install both. The dialect is the SQLAlchemy layer; the driver underneath
carries the character set, external table and parameter escaping fixes, so
SQLAlchemy code inherits all of them. See the `smartwire-python` build alongside
this one.

**Migrating from `nzalchemy`:** the dialect behaves identically, but the URL
scheme has changed, because this build is distributed under a Smart Associates
name rather than upstream's (see [`../../NOTICE`](../../NOTICE) for why).
Upstream registered the global `netezza` dialect namespace; this build
registers `smartwire`:

| Was | Now |
|---|---|
| `netezza://…` | `smartwire://…` |
| `netezza+nzpy://…` | `smartwire://…` or `smartwire+python://…` |
| `netezza+pyodbc://…` | `smartwire+pyodbc://…` |

Change the URL and nothing else. Alembic and pandas pick the new scheme up
from the connection string with no further change.

### Upgrade from a repository wheel

Before 0.2.12, the SmartWire repository shipped the wheels
`smartwire_python-1.17.6+smart.N`, `smartwire_sqlalchemy-11.1.1+smart.N` and
`smartwire_pyida-1.2+smart.N`. The old `smartwire-python` and the new
`smartwire` hold the same `smartwire` module files.

**Warning:** if you install `smartwire-python` 0.2.13 while the old
`smartwire-python` is installed, pip removes the `smartwire` module and
reports success. The same occurs if you install `smartwire` and then remove
the old `smartwire-python`. After that, `import smartwire` fails with
`ModuleNotFoundError`.

Do these steps once, in this order:

1. Remove all the old distributions:

   ```
   pip uninstall -y smartwire-python smartwire-sqlalchemy smartwire-pyida
   ```

2. Install the package with the version pinned. pip sorts 0.2.13 below the
   old version numbers, so `pip install --upgrade` keeps an old wheel:

   ```
   pip install "smartwire-sqlalchemy==0.2.13"
   ```

3. Make sure that the import works:

   ```
   python -c "import smartwire; print(smartwire.__version__)"
   ```

If `import smartwire` fails after an upgrade in another order, install the
module files again:

```
pip install --force-reinstall --no-deps smartwire
```

### Kerberos authentication (inherited from smartwire-python `+smart.6`, live-verified)

`create_connect_args` forwards every extra DBAPI keyword straight to
`smartwire.connect()`, so Kerberos needs no dialect code at all. Pass it via
`connect_args` or in the URL query (`?kerberos=true`):

```python
engine = create_engine("smartwire://alice@nps-host:5480/SYSTEM",
                       connect_args={"kerberos": True})
```

Verified live: `engine.connect().execute(text("select current_user"))`
against **both NPS 7.2 and NPS 11.2** with a Kerberos-mapped user returns
the ticket principal, no password anywhere in the call.

### Typed options in the URL query (#277)

A URL query gives strings. The dialect converts each option whose type the
driver's `connect()` gives: a bool option accepts `true`/`false`, `1`/`0`,
`yes`/`no` and `on`/`off`; an int option (for example `securityLevel`,
`tcp_keepalive_idle`) accepts a decimal integer; `timeout` accepts a number.
Any other value raises `sqlalchemy.exc.ArgumentError` with the option name.
The driver checks the range with its own text. SQLAlchemy drops an empty
value (`?securityLevel=`) before the dialect sees it, so the driver default
applies.

```python
engine = create_engine(
    "smartwire://alice:pw@nps-host:5480/SALES?securityLevel=2&tcp_keepalive_idle=30")
```

### Character set of CHAR and VARCHAR: `?char_varchar_encoding=` (#957)

NPS stores CHAR and VARCHAR as bytes in the database character set. The
driver decodes them with `char_varchar_encoding`. The default is `latin9`
(ISO 8859-15), the character set of a standard NPS database. NCHAR and
NVARCHAR use the client encoding of the session (UTF-8). This option does
not change them.

Set the option in the URL query when the bytes have a different encoding.
The value is the name of a Python text codec, for example `latin9`,
`latin1`, `utf8` or `cp1252`. The dialect gives the text to
`smartwire.connect()` unchanged.

```python
engine = create_engine(
    "smartwire://alice:pw@nps-host:5480/SALES?char_varchar_encoding=utf8")
```

| Stored bytes | URL value | Result |
|---|---|---|
| `'€uro Š ž œ Ÿ'` as LATIN9 | none, or `latin9` | `'€uro Š ž œ Ÿ'` |
| `'€uro Š ž œ Ÿ'` as LATIN9 | `latin1` | `'¤uro ¦ ¸ ½ ¾'` |
| `'café ż €'` as UTF-8 bytes | `utf8` | `'café ż €'` |
| `'€uro Š ž œ Ÿ'` as LATIN9 | `utf8` | `DataError` with the column name |

An unknown codec name, or a key that you give twice, makes
`engine.connect()` raise `sqlalchemy.exc.InterfaceError` before a socket
opens. The text names `char_varchar_encoding`. A value that the codec
cannot decode raises `DataError` at the read. It never gives wrong text in
silence. `connect_args={"char_varchar_encoding": "utf8"}` has the same
effect as the URL key.

### JSON values: `?json_encoding=` (#1063)

NPS 11.2 sends a JSON, JSONB or JSONPATH value in LATIN9 or in UTF-8, with
no marker. The driver decodes the value as UTF-8 and, when the bytes are
not valid UTF-8, as LATIN9. `?json_encoding=utf8` or
`?json_encoding=latin9` forces one decode. See "JSON values" in the
smartwire-python README.

## Catalog and DDL (#1019)

The reflection methods read the NPS catalog through `smartwire.catalog`.
Each query comes from the file `catalog-queries.json`, which all SmartWire
drivers share. The dialect holds no catalog SQL of its own.

```python
import sqlalchemy as sa

insp = sa.inspect(engine)
insp.get_table_names()
insp.get_sequence_names()
insp.get_procedure_names()
insp.get_procedures()          # name, arguments, returns, signature, comment
print(insp.get_ddl("table", "orders"))
for statement in insp.get_ddl_statements("procedure", "my_proc",
                                         arguments="(INTEGER)"):
    ...
```

| Method | Result |
|---|---|
| `get_sequence_names(schema=None)` | The sequences of the schema. |
| `get_procedure_names(schema=None)` | The stored procedures of the schema, each name once. |
| `get_procedures(schema=None)` | One dict for each overload. `arguments` is the text that `get_ddl` needs. |
| `get_ddl(kind, name, schema=None, **more)` | The DDL as one text. `kind` is `table`, `view`, `procedure`, `synonym` or `sequence`. |
| `get_ddl_statements(kind, name, schema=None, **more)` | The same DDL as a list of statements, in the order to run them. |
| `get_foreign_table_names(schema=None)` | The external tables of the schema. |

Rules:

- A failed catalog read raises the SQLAlchemy error. It never returns an
  empty list.
- A table, view or other object that is not there raises
  `NoSuchTableError`, also in `get_view_definition()` and in the key
  methods.
- `has_table()` is true for a table and for a view.
- To run reconstructed DDL, execute each statement of
  `get_ddl_statements()` on its own. The body of a procedure holds `;`
  characters.
- **Warning:** review the DDL of an object that another user owns before
  you run it. A column default, a view definition and a procedure body
  are text of the owner, and the DDL runs with your rights. The driver
  refuses such text when it holds a `;` outside a literal, when it does
  not end, or when a procedure body holds `END_PROC`
  (`smartwire.catalog.CatalogError`). See "Catalog API and DDL
  reconstruction" in the smartwire-python README.
- A name with no quotes follows the SQLAlchemy rule: lower case means the
  upper-case name of NPS.

## TLS

The TLS options of the driver work in the URL query or in `connect_args`:

```python
engine = create_engine(
    "smartwire://myuser:pw@nps-host.example.com:5480/MYDB?securityLevel=3",
    connect_args={"ssl": {"ssl_verify": "full", "ca_certs": "/etc/pki/nps-ca.pem"}})
```

`securityLevel` is 0 (prefer cleartext, the default), 1 (cleartext only),
2 (prefer TLS) or 3 (TLS only). `ssl_verify` is `'none'`, `'ca'` or
`'full'`. `require_forward_secrecy=true` refuses a TLS session without
forward secrecy. The driver refuses TLS 1.0 and 1.1 and never falls back to
cleartext after a failed handshake.


## Session settings

Driver session settings apply to every pooled connection:

```python
engine = create_engine("smartwire://myuser:pw@nps-host:5480/MYDB",
                       connect_args={"session": {"time_zone": "Europe/Warsaw",
                                                 "query_timeout": 600}})
```

The settings, the session files and the environment variables are in the
[smartwire documentation](https://github.com/smart-associates/smartwire/blob/main/docs/session-settings.md).


## Errors and transactions

SQLAlchemy wraps the driver errors (`sqlalchemy.exc.DBAPIError`); the
original driver error is in `.orig`, with its `sqlstate`. A failed
transaction must be rolled back. A `TransactionRolledBackError` at commit is
raised with the first statement error in its text. The pool drops a
connection that the driver reports as lost.


## Cancel and timeouts

Set a statement time limit with the `query_timeout` session setting
(seconds). A statement over the limit raises `QueryTimeoutError` (wrapped as
`sqlalchemy.exc.OperationalError`). The `timeout` URL key is the socket
timeout in seconds. TCP keepalive is on by default.


## Links

- PyPI: [smartwire-sqlalchemy](https://pypi.org/project/smartwire-sqlalchemy/)
- Change log: [`driver-src/README-SMART.md`](driver-src/README-SMART.md)
- Driver: [`../smartwire-python`](../smartwire-python/README.md)
- Issues: [github.com/smart-associates/smartwire/issues](https://github.com/smart-associates/smartwire/issues)

## Behaviour changes in 0.2.9

- A NULL in a NUMERIC column returns `None`. Before, it raised `TypeError`
  (#338).
- Reflection works for a normal user. It reads column comments and lowercases
  column names without a read on the system tables that need extra rights
  (#339).

## When to use the dialect, and when to use the driver directly

Reach for **smartwire-sqlalchemy** when a third-party tool is involved (pandas,
Superset, Airflow, Alembic), when an application wants ORM models, when
code must stay portable across databases, or for schema reflection.

Reach for **smartwire-python** directly for bulk data movement through external tables,
for appliance-specific work such as catalogue queries and maintenance
operations, and for minimal-footprint deployments. Most estates use both.

## API reference

Everything below is read from `driver-src/smartwire_sqlalchemy` on `main`. The package is `smartwire_sqlalchemy`. It needs SQLAlchemy 1.4 or 2.0 and `smartwire`.

### URL schemes

| URL | Dialect class | Driver |
|---|---|---|
| `smartwire://` | `NetezzaDialect_smartwire` | `smartwire` |
| `smartwire+python://` | `NetezzaDialect_smartwire` | `smartwire` |
| `smartwire+pyodbc://` | `NetezzaDialect_pyodbc` | `pyodbc`, needs the Netezza ODBC driver |

`create_engine("smartwire://user:pass@host:5480/DB")` makes the engine. The dialect name is `nzdbapi`. This name is the prefix of the table options below.

### Connection options

`create_connect_args` maps the URL to `smartwire.connect()`: host, port, database and password go as given, and the URL user goes as `user`. Every URL query key and every `connect_args` key goes to `smartwire.connect()`. The full list of options is in the "API reference" of [`smartwire-python`](../smartwire-python/README.md#api-reference). See "Typed options in the URL query (#277)" for the conversion of query strings.

| Query key type | Accepted text | Error |
|---|---|---|
| bool option (default is a bool in `connect()`) | `true`, `false`, `1`, `0`, `yes`, `no`, `on`, `off` | `sqlalchemy.exc.ArgumentError` |
| int option (default is an int in `connect()`) | a decimal integer | `ArgumentError` |
| `timeout` | a number | `ArgumentError` |
| any other key | passed as a string | the driver decides |

A key that you give twice raises `ArgumentError` for a typed option. The pyodbc dialect also accepts the DSN form `smartwire+pyodbc://mydsn`.

```python
from sqlalchemy import create_engine
engine = create_engine(
    "smartwire://alice:pw@nps-host:5480/SALES?securityLevel=2&tcp_keepalive_idle=30",
    isolation_level="AUTOCOMMIT")
```

### Engine and dialect settings

| Name | Where | Default | What it does |
|---|---|---|---|
| `isolation_level` | `create_engine()` or `execution_options()` | `None` | `AUTOCOMMIT`, `READ COMMITTED`, `READ UNCOMMITTED`, `REPEATABLE READ` or `SERIALIZABLE` (the spelling with `_` also works). `AUTOCOMMIT` sets `autocommit=True` on the driver connection. Every other level sets `autocommit=False`. NPS runs every transaction as SERIALIZABLE. An unknown value raises `sqlalchemy.exc.ArgumentError`. |
| `engine.dialect.text_length` | attribute | `4000` | Length of `Text`, `UnicodeText` and `String()` with no length. |
| `engine.dialect.binary_length` | attribute | `32000` | Length of `LargeBinary` with no length (rendered as `VARBINARY(n)`). |
| `engine.dialect.supports_native_decimal` | attribute | `True` | A `Numeric` bind value stays a `Decimal` (no float conversion). |
| `engine.dialect.supports_multivalues_insert` | attribute | `False` | `insert().values([...])` with many rows is not rendered as one multi-row statement. |

The dialect reports `get_isolation_level()` as `AUTOCOMMIT` or `SERIALIZABLE`. It treats a closed socket, `ConnectionClosedError` and a driver `InterfaceError` with a disconnect text as a lost connection, so the pool drops it. A `TransactionRolledBackError` at `commit()` is re-raised with the first statement error in the text.

### Table options

Set them on `Table(..., nzdbapi_distribute_on=..., nzdbapi_organize_on=...)`.

| Option | Type | Default | Result |
|---|---|---|---|
| `nzdbapi_distribute_on` | list of column names, a string `"a, b"`, or `"random"` | `None` (NPS default) | `DISTRIBUTE ON (a, b)` or `DISTRIBUTE ON RANDOM` |
| `nzdbapi_organize_on` | list of column names or a string `"a, b"` | `None` | `ORGANIZE ON (a, b)` |

Names are quoted by the dialect, so a mixed-case name stays exact. `inspector.get_table_options()` returns the keys that it finds in `_v_table_dist_map` and the organize catalog.

```python
from sqlalchemy import Table, Column, Integer, MetaData
t = Table("orders", MetaData(), Column("id", Integer),
          nzdbapi_distribute_on=["id"], nzdbapi_organize_on=["id"])
```

### `CreateTableAs`

`CreateTableAs(new_table_name, select_query, temporary=False, distribute_on='random', organize_on='')` is an executable clause. It builds `CREATE [TEMP] TABLE name AS (select) DISTRIBUTE ON ...`. `new_table_name` is a string. A name in double quotes stays as written. `select_query` is a SQLAlchemy `Select`: its bound values go to the driver as parameters. `distribute_on` and `organize_on` are strings of column names. `distribute_clause(preparer=None)` and `organize_clause(preparer=None)` return the clause text.

```python
from smartwire_sqlalchemy import CreateTableAs
conn.execute(CreateTableAs("sales_copy", select(sales), distribute_on="id"))
```

### Types

`from smartwire_sqlalchemy import ...` gives these types for use in `Column(...)`:

| Group | Names |
|---|---|
| Integer | `BOOLEAN`, `BOOL`, `BYTEINT`, `SMALLINT`, `INTEGER`, `INT`, `BIGINT`, `INT1`, `INT2`, `INT4`, `INT8` |
| Character | `CHAR`, `VARCHAR`, `BPCHAR`, `NCHAR`, `NVARCHAR`, `NAME`, `TEXT`, `UNICODE` |
| Number | `FLOAT`, `FLOAT4`, `FLOAT8`, `REAL`, `DOUBLE`, `DOUBLE_PRECISION`, `NUMERIC`, `DECIMAL` |
| Date and time | `DATE`, `TIME`, `TIMETZ(timezone=True, precision=None)`, `TIMESTAMP`, `DATETIME`, `ABSTIME`, `INTERVAL` |
| Other | `VARBINARY`, `BYTEA`, `ST_GEOMETRY(length=None, varying=False)`, `OID` |

The constructor arguments of the other types are those of the SQLAlchemy type of the same family. NPS refuses a `VARCHAR` with no length, so `String()` and `cast(x, String)` render `VARCHAR(text_length)`.

### Alembic

When Alembic is installed, the package registers `NetezzaImpl` for the dialect name `nzdbapi`. It sets `transactional_ddl = False`, renders `DROP COLUMN ... RESTRICT` and `MODIFY COLUMN (name type)`, and raises `NotImplementedError` for `op.create_index()` and `op.drop_index()` (NPS has no indexes). Run migrations on a connection with `isolation_level="AUTOCOMMIT"`, because NPS refuses `ADD COLUMN` inside a transaction block.

## Changes from IBM nzalchemy

Compared with IBM nzalchemy at fork point `a844fbe`. The upstream files are `nzalchemy/__init__.py`, `base.py`, `nzpy.py` and `pyodbc.py`. Rows are verified against `git show a844fbe:sqlalchemy-netezza/nzalchemy/<file>`.

| Kind | Item | IBM nzalchemy | This build |
|---|---|---|---|
| CHANGED | Package and import | `nzalchemy` | `smartwire_sqlalchemy` |
| CHANGED | URL scheme | `netezza://`, `netezza+nzpy://`, `netezza+pyodbc://` | `smartwire://`, `smartwire+python://`, `smartwire+pyodbc://` |
| CHANGED | DBAPI module | `nzpy` | `smartwire` (package `smartwire`) |
| CHANGED | Dialect classes | `NetezzaDialect_nzpy`, `NetezzaExecutionContext_nzpy` (module `nzalchemy.nzpy`) | `NetezzaDialect_smartwire`, `NetezzaExecutionContext_smartwire` (module `smartwire_sqlalchemy.smartwire`) |
| CHANGED | `Dialect.driver` | `'netezza'` | `'smartwire'` |
| CHANGED | URL query values | Passed to `nzpy.connect()` as strings | Converted to bool, int or float by the type of the `connect()` default; a bad value raises `ArgumentError` |
| CHANGED | `has_table()`, `has_sequence()` | `(connection, name, schema=None)`; raised on SQLAlchemy 1.4 and 2.0 | Also accept `**kw` |
| CHANGED | `set_isolation_level()` | `AUTOCOMMIT` set `autocommit=True`; any other level sent `BEGIN` | Any other level sets `autocommit=False`; five levels accepted; an unknown level raises `ArgumentError` |
| CHANGED | `Dialect.supports_multivalues_insert` | `True` | `False` |
| CHANGED | NUMERIC NULL | `decimal.Decimal(None)` raised `TypeError` | Returns `None` |
| CHANGED | NUMERIC bind value | A `Decimal` became a float (digits lost) | Stays a `Decimal` |
| CHANGED | DATE, TIME, TIMESTAMP result | `str_to_*` processors on strings only; a `date` object raised `TypeError` | Converts text, passes `date`, `time`, `datetime` objects through |
| CHANGED | `INTERVAL` result | `str` | `datetime.timedelta`; a year or month interval raises `ValueError` |
| CHANGED | Integer, Float and Numeric binds | Sent untyped (`sum(case(...))` failed on VARCHAR) | Rendered as `CAST(? AS type)` on SQLAlchemy 2.0 |
| CHANGED | `TIMETZ` | Subclass of `TypeEngine` | Subclass of `TIME` with `timezone=True`; constructor `(timezone=True, precision=None)` |
| CHANGED | `Text`, `UnicodeText`, `String()`, `VARCHAR`, `NVARCHAR` with no length | Rendered as `TEXT`, or `VARCHAR` with no length (NPS refuses both) | `VARCHAR(n)` or `NVARCHAR(n)` with `n = dialect.text_length` |
| CHANGED | `LargeBinary` | `BYTEA` (NPS refuses it) | `VARBINARY(binary_length)` |
| CHANGED | `CreateTableAs` | `DDLElement`; the `Select` was put in as text, so bound values failed | `Executable` clause; bound values reach the driver; names are quoted; `distribute_clause()` and `organize_clause()` take an optional `preparer` |
| CHANGED | `Index`, `Column(index=True)`, `to_sql` index | `CREATE INDEX` sent; NPS refused it and the table failed | Compiled to an empty statement and skipped with a warning |
| CHANGED | Disconnect handling | No `is_disconnect()` override | `is_disconnect()` and a socket error become `ConnectionClosedError`; the pool drops the connection |
| CHANGED | Import-time log file | `getFileName()` opened a log file at import | Removed (see REMOVED) |
| NEW | Table options `nzdbapi_distribute_on`, `nzdbapi_organize_on` | Only the undocumented `table.distribute_on` attribute | Documented options; `table.distribute_on` still works |
| NEW | `Dialect.get_table_options()` | None | Returns the distribution and organize keys |
| NEW | `Dialect.text_length`, `Dialect.binary_length` | None | `4000` and `32000` |
| NEW | `NetezzaDialect_smartwire.__init__(isolation_level=None, **kwargs)`, `get_isolation_level_values()`, `get_isolation_level()` | None | Isolation level support |
| NEW | `smartwire.python` and bare `smartwire` registry names | None | Registered in code, so `create_engine` works on a source install |
| NEW | `nzdbapi` registry name | None | Lets SQLAlchemy check `nzdbapi_*` table options |
| NEW | `NetezzaImpl` for Alembic (`smartwire_sqlalchemy.alembic_impl`) | `KeyError: 'nzdbapi'` | Registered when Alembic is installed |
| NEW | `__version__` | `"11.1.1"` | `"0.2.13"`, the SmartWire release number (`"11.1.1+smart.23"` before #941) |
| REMOVED | `nzalchemy.base.getFileName()` and the import-time log file | A log file lock per process | None; the package opens no file at import |
| REMOVED | URL schemes `netezza`, `netezza+nzpy`, `netezza+pyodbc` | Registered | Not registered (change the scheme) |

## Licence and attribution

This is a derivative work of IBM/nzalchemy, used and redistributed under the
**Apache License 2.0**. Upstream copyright and attribution notices are
unmodified. Four files differ from IBM master (`__init__.py`, `base.py`,
`smartwire.py`, `setup.py`); every changed hunk is commented, and
`README-SMART.md` documents each change in full.

> **Packaging note.** Upstream's `setup.py` declares `license="IBM"`, sets
> no `license_files`, and keeps `LICENSE` one directory above `setup.py`
> where setuptools never finds it, so IBM's own distributions ship without
> the licence text. Ours currently inherits that. The wheel is being
> rebuilt with `LICENSE` alongside `setup.py` and `license_files` set,
> before anything is published.

The `+smart.N` local version segment marks this as a modified build and
keeps it distinguishable from any upstream release.

We would rather these fixes were upstream than carried here. See the
Netezza community post for the contribution offer.

---

Built and maintained by [Smart Associates](https://smart-associates.biz) -
IBM Netezza engineering since 2003. Part of our native-drivers programme.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
