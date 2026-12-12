# smartwire-async

`smartwire-async` is an asyncio driver for IBM Netezza Performance Server
(NPS) and IBM PureData System for Analytics, from Smart Associates. It
speaks the NPS wire protocol directly on asyncio: no ODBC driver, no vendor
client install, no threads and no dependencies (Python standard library
only).

- Python 3.9 or later. Import name: `smartwire_async`.
- Tested live on NPS 7.2 and NPS 11.2, also with both on one event loop.
- Password (MD5 and SHA-256) and Kerberos login, TLS 1.2 and 1.3.
- Typed values, `?` parameters, transactions, a connection pool, row
  streams with flat memory, external-table load and unload, cancel and
  timeouts.

## Install

```
pip install smartwire-async
```

## Quick start

```python
import asyncio
import smartwire_async

async def main():
    conn = await smartwire_async.connect(
        host="nps-host", database="DEV", user="admin", password="secret")
    try:
        res = await conn.query("SELECT 42 AS answer")
        print(res.rows)                    # [[42]]

        res = await conn.query_params(
            "SELECT * FROM customers WHERE name = ?", ["O'Brien"])

        async with conn.transaction():     # commit, or rollback on error
            await conn.execute("UPDATE customers SET active = false")

        async with conn.stream("SELECT * FROM big_table") as rows:
            async for row in rows:         # memory stays flat
                print(row)
    finally:
        await conn.close()

asyncio.run(main())
```

A connection runs one statement at a time. For concurrency, open more
connections or use the pool:

```python
async with smartwire_async.create_pool(host="nps-host", database="DEV",
                                       user="etl", password=pw,
                                       min_size=1, max_size=10) as pool:
    async with pool.acquire() as conn:
        rows = (await conn.query("SELECT 1")).rows
```

## Connection options

All arguments of `connect()` are keyword-only. The main ones:

| Argument | Default | Purpose |
|---|---|---|
| `host`, `database`, `user` | required | The appliance, the database and the user. |
| `password` | `None` | The password. Not used with `kerberos=True`. |
| `port` | `5480` | The port. |
| `security_level` | `0` | `0` prefer unsecured, `1` only unsecured, `2` prefer TLS, `3` only TLS. |
| `ssl_verify` | `"none"` | `"ca"` checks the certificate chain, `"full"` also the host name. |
| `ssl_root_cert` | `None` | A PEM file with the appliance certificate or its CA. |
| `kerberos` | `False` | Log in with the Kerberos ticket cache (`kinit`). |
| `session` | `None` | NPS session settings, for example `{"query_timeout": 300}`. |

The full list and the rules of each option are in the
[README](https://github.com/smart-associates/smartwire/blob/main/smartwire-drivers/smartwire-python-async/README.md).

## Errors

Every driver error is a `SmartWireError`. It has `sqlstate` for the
transaction errors of the driver (`25P02`, `40000`, `25001`), for value
errors and for the server errors that a rule matches.
`CommitOutcomeUnknownError` (`08007`) means that the connection broke
during COMMIT: read the data again before you run the transaction again.

## Cancel and timeouts

`asyncio.wait_for()` and a task cancel stop the caller at once. The driver
then sends the NPS cancel request and reads the rest of the answer before
the connection is used again. It never closes the socket while a statement
runs.

## Related packages

- [smartwire-arrow](https://pypi.org/project/smartwire-arrow/): query
  results as Apache Arrow tables, Polars and DuckDB.
- [smartwire-singer](https://pypi.org/project/smartwire-singer/): Singer
  tap and target.
- [smartwire](https://pypi.org/project/smartwire/): the DB-API 2.0 driver.

## Links

- Full documentation: [smartwire-python-async README](https://github.com/smart-associates/smartwire/blob/main/smartwire-drivers/smartwire-python-async/README.md)
- Source: [github.com/smart-associates/smartwire](https://github.com/smart-associates/smartwire)
- Issues: [github.com/smart-associates/smartwire/issues](https://github.com/smart-associates/smartwire/issues)
- Smart Associates: [smart-associates.biz](https://smart-associates.biz)

## Licence

MIT. The full licence text is in the wheel.

IBM, Netezza and PureData are trademarks or registered trademarks of
International Business Machines Corporation. The names are used only to
describe compatibility. Not affiliated with or endorsed by IBM.
