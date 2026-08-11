# smartwire_async - async-native Python driver for IBM® Netezza®

What asyncpg is to PostgreSQL, **smartwire_async** is to Netezza: the NPS wire
protocol implemented directly on asyncio - no threads, no thread-pool
bottleneck, no ODBC, and **zero dependencies** (pure standard library,
Python ≥ 3.9). Built for FastAPI/Quart/aiohttp services that need to
stream warehouse data at high concurrency.

Verified live against classic **NPS 7.2** (MD5 auth) and current
**NPS 11.2** (SHA-256 auth) - with both exercised concurrently on a single
event loop, because that is the point.

## Quick start

```python
import smartwire_async

async def main():
    conn = await smartwire_async.connect(host="nps-host", database="DEVELOPMENT",
                                    user="admin", password="secret")

    res = await conn.query("SELECT id, name FROM customers")
    for row in res.rows:          # values are str; None = SQL NULL
        print(row)

    # injection-safe '?' parameters
    res = await conn.query_params(
        "SELECT * FROM customers WHERE name = ?", ["O'Brien"])

    n = await conn.execute("UPDATE customers SET active = false")

    await conn.close()
```

One in-flight statement per connection (the protocol is request/response);
open a connection per task, or several, and `asyncio.gather` them - the
asyncpg model.

## Kerberos authentication

```python
conn = await smartwire_async.connect(host="nps-host.example.com", database="SYSTEM",
                                user="alice", kerberos=True)   # no password
```

Authenticates from the caller's Kerberos ticket cache (`kinit`) instead of
a password. `host` doubles as the SPN's host component
(`netezza/<host>@<REALM>`), so it must be the appliance's FQDN exactly as
it appears in its own keytab. Kerberos is a **runtime-only** capability —
implemented via `ctypes` against the system `libgssapi_krb5.so.2`, never
the `gssapi` PyPI package (which needs krb5-devel and a compiler at
install time). This adds **no new dependency**: a host with no Kerberos
runtime installs and runs password-auth connections identically; only an
actual `kerberos=True` connect attempt fails there, with a clear message.
`kerberos=True` is an explicit opt-in — if the server offers Kerberos
auth without it (or vice versa), you get an actionable error rather than
a silent fallback.

## Feature matrix (all live-tested on NPS 7.2 and 11.2)

| Capability | Status |
|---|---|
| Connect + authenticate (MD5 / SHA-256, negotiated) | ✅ |
| Kerberos authentication (`kerberos=True`, ticket-cache) | ✅ NPS 7.2 and NPS 11.2, both with a Kerberos-mapped user |
| Full type decoding incl. real-table scans (dbos tuples) | ✅ NUMERIC(38) exact |
| Injection-safe `?` parameters | ✅ |
| Affected-row counts | ✅ |
| External tables (bulk load AND unload) + .nzlog/.nzbad | ✅ |
| TLS (`security_level=` 2/3, incl. NPS 7 self-signed certs) | ✅ mid-stream start_tls |
| Concurrency | ✅ pure asyncio, zero threads |
| Multilingual correctness (€, accented, CJK, quotes) | ✅ |

PyPI publication coming soon. Until then add this directory to your path.

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. Part of our native-drivers programme.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
