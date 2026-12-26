# smartwire

`smartwire` is a Python DB-API 2.0 (PEP 249) driver for IBM Netezza
Performance Server (NPS) and IBM PureData System for Analytics, from Smart
Associates. It uses the NPS wire protocol directly: you need no ODBC driver
and no vendor client install.

- Tested live on NPS 7.2 and NPS 11.2.
- Pure Python. Python 3.9 or later.
- External tables (load and unload) work on NPS 7.x and 11.x with the same SQL.
- Password, MD5, SHA-256 and Kerberos authentication. TLS with certificate checks.

## Install

```
pip install smartwire
```

The import name is `smartwire`. The package `smartwire-python` is an alias
that installs this package. On a host with no index access, install the
wheel file with `pip install smartwire-<version>-py3-none-any.whl` and add
`--no-deps` when `scramp` and `looseversion` are already installed.

If an old wheel from the SmartWire repository is installed, read
"Upgrade from a repository wheel" first.

## Upgrade from a repository wheel

Before 0.2.12, the SmartWire repository shipped the wheels
`smartwire_python-1.17.6+smart.N`, `smartwire_sqlalchemy-11.1.1+smart.N` and
`smartwire_pyida-1.2+smart.N`. The old `smartwire-python` and the new
`smartwire` hold the same `smartwire` module files.

**Warning:** if you install `smartwire-python` 0.2.16 while the old
`smartwire-python` is installed, pip removes the `smartwire` module and
reports success. The same occurs if you install `smartwire` and then remove
the old `smartwire-python`. After that, `import smartwire` fails with
`ModuleNotFoundError`.

Do these steps once, in this order:

1. Remove all the old distributions:

   ```
   pip uninstall -y smartwire-python smartwire-sqlalchemy smartwire-pyida
   ```

2. Install the package with the version pinned. pip sorts 0.2.16 below the
   old version numbers, so `pip install --upgrade` keeps an old wheel:

   ```
   pip install "smartwire==0.2.16"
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
import smartwire

conn = smartwire.connect(host="nps-host", port=5480, database="MYDB",
                         user="myuser", password="...")
with conn.cursor() as cur:
    cur.execute("SELECT id, name FROM t WHERE id > ?", [10])
    for row in cur:
        print(row)
conn.close()
```

`port` defaults to 5480, the NPS port. The parameter style is `qmark` (`?`).
`apilevel` is `"2.0"` and `threadsafety` is 1: share the module between
threads, not a connection or a cursor.

## Authentication

- **Password.** Give `user` and `password`. The driver answers the
  password, MD5 or SHA-256 request that the server sends. A failed login
  raises `OperationalError` with `sqlstate` 28P01.
- **Kerberos.** Get a ticket with `kinit`, then connect with
  `kerberos=True` and no password:

  ```python
  conn = smartwire.connect(user="alice", host="nps-host.example.com",
                           database="MYDB", kerberos=True)
  ```

  `host` must be the appliance host name exactly as it is in the appliance
  keytab (`netezza/<host>@<REALM>`). The driver loads the system GSSAPI
  library at run time (MIT krb5 or Heimdal on Linux, the GSS framework or
  Homebrew krb5 on macOS). A host without it still runs password
  connections. This driver has no Windows single sign-on (SSPI): on
  Windows, use a password.

## TLS

| Option | Default | Meaning |
|---|---|---|
| `securityLevel` | `0` | 0 prefer cleartext, 1 cleartext only, 2 prefer TLS, 3 TLS only. Any other value raises `ProgrammingError` before a socket opens. |
| `ssl` | `None` | `True` or a dict asks for TLS. Dict keys: `ssl_verify` (`'none'`, `'ca'` or `'full'`), `ca_certs` (path of a CA file), `ciphers` (OpenSSL cipher string). At `securityLevel=0` a TLS request acts as level 2. At level 1 it raises `InterfaceError`. |
| `require_forward_secrecy` | `False` | `True` refuses a TLS session without forward secrecy (NPS 7.2 uses RSA key exchange) and refuses cleartext. |

```python
conn = smartwire.connect(host="nps-host.example.com", database="MYDB",
                         user="myuser", password="...", securityLevel=3,
                         ssl={"ssl_verify": "full", "ca_certs": "/etc/pki/nps-ca.pem"})
```

The driver refuses TLS 1.0 and 1.1. Its own TLS 1.2 cipher list includes the
static-RSA suites that NPS 7.2 needs. When `ssl` is set, a server that
declines TLS is refused. The driver never falls back to cleartext after a
failed handshake.

## Session settings

The driver applies NPS session settings to every new connection, after login.
Give them per connection:

```python
conn = smartwire.connect(..., session={"time_zone": "Europe/Warsaw",
                                       "query_timeout": 600})
```

Or set them once for all connections, from the lowest to the highest source:
the machine file (`/etc/smartwire/session.conf`, on Windows
`%ProgramData%\SmartWire\session.conf`), the user file
(`~/.smartwire/session.conf`, on Windows `%APPDATA%\SmartWire\session.conf`),
the environment variables `SMARTWIRE_SESSION_<NAME>`, and `session=`.
The settings are: `time_zone`, `client_application_name`,
`client_workstation_name`, `client_user_id`, `client_accounting_string`,
`priority` (`LOW`, `NORMAL`, `HIGH`, `CRITICAL`), `query_timeout`,
`inlist_threshold`, `show_deleted_records`, `serializable`,
`max_query_restarts`, `enable_hashjoin`, `enable_mergejoin`,
`enable_nestloop`, `enable_seqscan`, `enable_jit_stats`, `enable_jit_join`,
`enable_factrel_planner` and `factrel_size_threshold`. An unknown name is an
error at connect time. The file format and the rules are in
[session-settings.md](https://github.com/smart-associates/smartwire/blob/main/docs/session-settings.md).

## Type mapping

| NPS type | Python type |
|---|---|
| BYTEINT, SMALLINT, INTEGER, BIGINT | `int` |
| REAL, DOUBLE PRECISION | `float` |
| NUMERIC | `decimal.Decimal` |
| DATE, TIME, TIMESTAMP | `datetime.date`, `datetime.time`, `datetime.datetime` |
| TIME WITH TIME ZONE | `str`, for example `23:59:59+00` |
| INTERVAL | `str`, for example `-3 mons` |
| BOOLEAN | `bool` |
| CHAR, VARCHAR | `str`, decoded with `char_varchar_encoding` (default `'latin9'`) |
| JSON, JSONB, JSONPATH (NPS 11.2) | `str`: the JSON text, decoded as UTF-8, or as LATIN9 when the bytes are not valid UTF-8 (`json_encoding`) |
| NCHAR, NVARCHAR | `str` (UTF-8). NCHAR(n) is padded to n characters. |
| VARBINARY, ST_GEOMETRY | `bytes` |
| NULL | `None` |

`text_values=True` returns NUMERIC, DATE, TIME and TIMESTAMP as strings. A
BC date raises `DateValueError` (`sqlstate` 22008), because Python cannot hold
it. A timezone-aware `datetime` parameter raises `InterfaceError`, so the
offset is never lost without notice.

## Errors and transactions

Every error class of PEP 249 is in the `smartwire` namespace. A server error
has `sqlstate`, `sqlstate_source` and `rule` attributes.

`autocommit` is `True` by default. With `conn.autocommit = False`, the driver
sends `BEGIN` before the first statement of each transaction, and `commit()`
or `rollback()` ends it.

| Error | When |
|---|---|
| `TransactionAbortedError` | A statement ran in a failed transaction (`sqlstate` 25P02). Call `rollback()`. |
| `TransactionRolledBackError` | `commit()` of a failed transaction rolled it back (`sqlstate` 40000). Nothing is committed. |
| `CommitOutcomeUnknownError` | The connection broke during COMMIT (`sqlstate` 08007). Read the data again before you retry. |
| `QueryTimeoutError` | The query timeout ended a statement. |
| `ClientFileError` | An external-table client file failed on the client. |
| `CharacterDecodeError` | A text value does not decode (`sqlstate` 22021). The transaction stays usable. |

`smartwire.session_state(conn.session_id, **connect_options)` tells you
whether a lost session still runs on the server.

## Cancel and timeouts

- `conn.cancel()` and `cursor.cancel()` send a cancel request for the
  running statement. They are safe to call from another thread.
- `conn.query_timeout` and `cursor.query_timeout` (seconds, 0 = no limit)
  end a statement that runs too long with `QueryTimeoutError`. The
  `query_timeout` session setting gives the start value.
- `timeout` in `connect()` is the socket timeout in seconds.
- TCP keepalive is on by default: a dead server of an idle connection is
  found in about 2 minutes (`tcp_keepalive_idle=60`,
  `tcp_keepalive_interval=15`, `tcp_keepalive_count=4`).

## External tables

```python
cur.execute("""CREATE EXTERNAL TABLE '/data/out.dat'
    USING (REMOTESOURCE 'python' DELIMITER '|') AS SELECT * FROM big_table""")
```

The driver sends the `REMOTESOURCE` value that each NPS generation accepts.
`local_data_dir=<dir>` confines every client file to that directory. An
unload never replaces a file that exists unless you connect with
`unload_overwrite=True`.

## Arrow and pandas

pyarrow and pandas are optional. Install `pip install 'smartwire[arrow]'` or
`pip install 'smartwire[pandas]'`. `import smartwire` works without them. A
function that needs a missing package raises `ImportError` with the pip
command.

```python
import smartwire, pyarrow as pa

smartwire.load_arrow(conn, table, "SALES")            # pyarrow Table, RecordBatch or RecordBatchReader
smartwire.load_dataframe(conn, df, "SALES")           # pandas DataFrame

cur.execute("SELECT * FROM SALES")
table = cur.fetch_arrow()                             # pyarrow Table, one typed column per column
cur.execute("SELECT * FROM SALES")
df = cur.fetch_dataframe()                            # pandas DataFrame, Arrow-backed dtypes
```

Both loads use the bulk load of `load_rows()` (same `schema`, `create` and
`max_errors` keywords, same result, same rules). A new table gets the NPS
type of each Arrow type. An existing table keeps its own types.

| Arrow type | NPS type |
|---|---|
| int8, int16, int32, int64 | BYTEINT, SMALLINT, INTEGER, BIGINT |
| float32, float64 | REAL, DOUBLE PRECISION |
| decimal128(p, s) | NUMERIC(p, s), p up to 38, s 0 or more |
| string, large_string | NVARCHAR(n), n from the longest value (NVARCHAR(255) when no value) |
| bool | BOOLEAN |
| date32 | DATE |
| time64[us] | TIME |
| timestamp[us], with or without a time zone | TIMESTAMP (a zone-aware value is stored as its UTC time) |
| timestamp[s], timestamp[ms] | TIMESTAMP (widened to microseconds, no loss) |
| timestamp[ns] | TIMESTAMP only when every value is a whole number of microseconds |
| binary, large_binary | VARBINARY(n) (a 0x00 byte cannot load: the bulk load refuses it) |

Unsupported Arrow types, NaN and lossy timestamps are refused with a `ProgrammingError`. The driver never changes a value to make it fit.

## Links

- Full documentation: [smartwire-python README](https://github.com/smart-associates/smartwire/blob/main/smartwire-drivers/smartwire-python/README.md)
- Change log: [README-SMART.md](https://github.com/smart-associates/smartwire/blob/main/smartwire-drivers/smartwire-python/driver-src/README-SMART.md)
- Source: [github.com/smart-associates/smartwire](https://github.com/smart-associates/smartwire)
- Issues: [github.com/smart-associates/smartwire/issues](https://github.com/smart-associates/smartwire/issues)
- SQLAlchemy dialect: [smartwire-sqlalchemy](https://pypi.org/project/smartwire-sqlalchemy/)
- In-database analytics: [smartwire-pyida](https://pypi.org/project/smartwire-pyida/)
- Smart Associates: [smart-associates.biz](https://smart-associates.biz)

## Licence

This release derives from IBM/nzpy 1.17.6 (commit 76434bb) and is licensed
under the Apache License 2.0. The full licence text is in the wheel.

IBM, Netezza and PureData are trademarks or registered trademarks of
International Business Machines Corporation. The names are used only to
describe compatibility. Not affiliated with or endorsed by IBM.
