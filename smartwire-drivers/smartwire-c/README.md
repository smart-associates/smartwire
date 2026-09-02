# smartwire - open-source C client library for IBM® Netezza®

PostgreSQL has libpq; MySQL has libmysqlclient. Netezza historically had
only proprietary ODBC/OLE-DB binaries. **smartwire** is the missing piece: a
single `.c`/`.h` pair that speaks the NPS wire protocol natively - no
ODBC, no IBM downloads - designed both for direct C/C++ use and as the
FFI foundation other languages bind instead of reinventing the protocol.

Verified live against classic **NPS 7.2** (MD5 auth) and current
**NPS 11.2** (SHA-256 auth) from the same code path.

## Build

```bash
make            # build/libsmartwire.so + build/libsmartwire.a   (needs OpenSSL for TLS)
make check      # offline checks — no appliance, no network, no credentials
make test       # the above plus the live E2E matrix (needs SMARTWIRE_TEST_HOSTS)
# or a ZERO-dependency build (TLS requests then fail cleanly):
cc -DSMARTWIRE_NO_TLS -O2 -fPIC -shared -o libsmartwire.so src/smartwire.c -Iinclude
```

## Use

```c
#include "smartwire.h"

char err[256];
smartwire_conn *c = smartwire_connect("nps-host", 5480, "DEVELOPMENT", "admin",
                        "secret", 0, err, sizeof err);
if (!c) { fprintf(stderr, "%s\n", err); return 1; }

smartwire_result *r = smartwire_query(c, "SELECT id, name FROM customers");
if (!r) fprintf(stderr, "%s\n", smartwire_error(c));
for (int i = 0; i < smartwire_nrows(r); i++)
    printf("%s | %s\n", smartwire_value(r, i, 0),
           smartwire_value(r, i, 1) ? smartwire_value(r, i, 1) : "NULL");
smartwire_result_free(r);

/* injection-safe parameters (NULL entry = SQL NULL) */
const char *params[] = { "O'Brien" };
r = smartwire_query_params(c, "SELECT * FROM customers WHERE name = ?", 1, params);
smartwire_result_free(r);

smartwire_close(c);
```

## Feature matrix (all live-tested on NPS 7.2 and 11.2)

| Capability | Status |
|---|---|
| Connect + authenticate (MD5 / SHA-256, negotiated) | ✅ |
| Kerberos auth (`smartwire_connect_kerberos`) | ✅ legacy KRB5 (code 2) live on **both NPS 7.2 and NPS 11.2** — this driver announces CLIENT_TYPE=ODBC(2), which both generations offer code 2 for. GSSAPI (code 7) is also implemented but has never been exercised live on either generation: only client types 3/11 (JDBC/.NET) are offered code 7, and this driver doesn't announce those. |
| Full type decoding incl. real-table scans (dbos tuples) | ✅ NUMERIC(38) exact via __int128 |
| Injection-safe `?` parameters | ✅ |
| Affected-row counts (`smartwire_update_count`) | ✅ |
| External tables (bulk load AND unload) + .nzlog/.nzbad | ✅ |
| TLS (`security_level` 2/3, incl. NPS 7 self-signed certs) | ✅ |
| UTF-8 everywhere (LATIN9 transcoded in-library) | ✅ |
| Zero-dependency build (`-DSMARTWIRE_NO_TLS`) | ✅ |

All values arrive as UTF-8 C strings rendered exactly like the appliance's
text format; `NULL` pointer = SQL NULL. One connection = one thread at a
time (the protocol is strictly request/response).

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. The foundation piece of our native-drivers
programme (10 languages and counting).

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
