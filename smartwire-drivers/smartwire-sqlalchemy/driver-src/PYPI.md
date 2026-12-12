# smartwire-sqlalchemy

`smartwire-sqlalchemy` is a SQLAlchemy dialect for IBM Netezza Performance
Server (NPS) and IBM PureData System for Analytics, from Smart Associates. It
registers the `smartwire://` URL scheme and uses
[smartwire](https://pypi.org/project/smartwire/), the Python driver that
speaks the NPS wire protocol directly: you need no ODBC driver and no vendor
client install.

- SQLAlchemy 2.0 and 1.4. Python 3.9 or later.
- Tested live on NPS 7.2 and NPS 11.2.
- Works with pandas `read_sql`, Alembic, and other tools that
  take a SQLAlchemy URL.

## Install

```
pip install smartwire-sqlalchemy
```

This also installs `smartwire` and SQLAlchemy. If an old wheel from the
SmartWire repository is installed, read "Upgrade from a repository wheel"
first.

## Upgrade from a repository wheel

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

## First connection

```python
from sqlalchemy import create_engine, text

engine = create_engine("smartwire://myuser:password@nps-host:5480/MYDB")
with engine.connect() as conn:
    print(conn.execute(text("SELECT CURRENT_TIMESTAMP")).scalar())
```

## Engine URL

| URL | Driver |
|---|---|
| `smartwire://user:password@host:5480/DB` | `smartwire` |
| `smartwire+python://user:password@host:5480/DB` | `smartwire` (the same) |
| `smartwire+pyodbc://user:password@host:5480/DB` or `smartwire+pyodbc://mydsn` | `pyodbc`, needs the Netezza ODBC driver |

Host, port, database, user and password go to `smartwire.connect()`. Every
URL query key and every `connect_args` key also goes to `smartwire.connect()`,
so every driver option works here. A query value is text: the dialect
converts a bool option (`true`/`false`, `1`/`0`, `yes`/`no`, `on`/`off`), an
int option (for example `securityLevel`) and `timeout`. A bad value raises
`sqlalchemy.exc.ArgumentError` with the option name.

## Authentication

- **Password.** Put it in the URL. Quote special characters with
  `urllib.parse.quote_plus`.
- **Kerberos.** Get a ticket with `kinit`, then give no password:

  ```python
  engine = create_engine("smartwire://alice@nps-host.example.com:5480/MYDB",
                         connect_args={"kerberos": True})
  ```

  The host must be the appliance host name as it is in its keytab. Kerberos
  runs on Linux and macOS through the system GSSAPI library. There is no
  Windows single sign-on (SSPI): on Windows, use a password.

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

## Dialect options

| Name | Where | Default | What it does |
|---|---|---|---|
| `isolation_level` | `create_engine()` or `execution_options()` | `None` | `AUTOCOMMIT` sets autocommit on the driver connection. `READ COMMITTED`, `READ UNCOMMITTED`, `REPEATABLE READ` and `SERIALIZABLE` turn it off. NPS runs every transaction as SERIALIZABLE. |
| `engine.dialect.text_length` | attribute | `4000` | Length of `Text`, `UnicodeText` and `String()` with no length. NPS refuses `VARCHAR` with no length. |
| `engine.dialect.binary_length` | attribute | `32000` | Length of `LargeBinary` with no length (`VARBINARY(n)`). |
| `?char_varchar_encoding=` | URL query | `latin9` | Python codec of CHAR and VARCHAR bytes, for example `utf8` or `cp1252`. |
| `?json_encoding=` | URL query | `auto` | Decode of JSON, JSONB and JSONPATH values: `auto` (UTF-8, then LATIN9), `utf8` or `latin9`. |

## Types

`from smartwire_sqlalchemy import ...` gives the NPS types: `BYTEINT`,
`SMALLINT`, `INTEGER`, `BIGINT`, `BOOLEAN`, `CHAR`, `VARCHAR`, `NCHAR`,
`NVARCHAR`, `REAL`, `DOUBLE_PRECISION`, `NUMERIC`, `DATE`, `TIME`, `TIMETZ`,
`TIMESTAMP`, `INTERVAL`, `VARBINARY`, `ST_GEOMETRY` and others. A row value
has the Python type that the driver gives: `int`, `float`,
`decimal.Decimal`, `datetime.date`, `datetime.time`, `datetime.datetime`,
`bool`, `str` or `bytes`. A NULL is `None`.

## Reflection and DDL

- The inspector reads schemas, tables, temporary tables, views and view
  definitions, columns with comments, primary keys, foreign keys, unique
  constraints, table comments and table options (`DISTRIBUTE ON`,
  `ORGANIZE ON`). A normal user can reflect: no system table that needs
  extra rights is read. NPS has no indexes, so `get_indexes()` is empty.
- `Table(..., nzdbapi_distribute_on=["id"], nzdbapi_organize_on=["id"])`
  renders `DISTRIBUTE ON (id)` and `ORGANIZE ON (id)`. Use
  `nzdbapi_distribute_on="random"` for `DISTRIBUTE ON RANDOM`.
- `CreateTableAs("sales_copy", select(sales), distribute_on="id")` renders
  `CREATE TABLE ... AS (SELECT ...) DISTRIBUTE ON (id)`.
- Alembic: the package registers an Alembic implementation. Run migrations
  with `isolation_level="AUTOCOMMIT"`, because NPS refuses `ADD COLUMN`
  inside a transaction block. `op.create_index()` raises
  `NotImplementedError`.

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

- Full documentation: [smartwire-sqlalchemy README](https://github.com/smart-associates/smartwire/blob/main/smartwire-drivers/smartwire-sqlalchemy/README.md)
- Change log: [README-SMART.md](https://github.com/smart-associates/smartwire/blob/main/smartwire-drivers/smartwire-sqlalchemy/driver-src/README-SMART.md)
- Driver: [smartwire on PyPI](https://pypi.org/project/smartwire/)
- Source: [github.com/smart-associates/smartwire](https://github.com/smart-associates/smartwire)
- Issues: [github.com/smart-associates/smartwire/issues](https://github.com/smart-associates/smartwire/issues)
- Smart Associates: [smart-associates.biz](https://smart-associates.biz)

## Licence

This release derives from IBM/nzalchemy master commit a844fbe (after release
11.1.1) and is licensed under the Apache License 2.0. The full licence text
is in the wheel.

IBM, Netezza and PureData are trademarks or registered trademarks of
International Business Machines Corporation. The names are used only to
describe compatibility. Not affiliated with or endorsed by IBM.
