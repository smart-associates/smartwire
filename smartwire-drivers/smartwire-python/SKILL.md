---
name: smartwire-python
description: Use the Smart Associates smartwire driver (PyPI `smartwire`, from 0.2.12; before, smartwire-python 1.17.6+smart.x) whenever Python code talks to Netezza® — especially for external tables (CETA / SELECT FROM EXTERNAL), which stock nzpy cannot do on NPS 7.x. Covers why the fork exists, where the wheel lives, how the REMOTESOURCE auto-adaptation works, and the smart.2 parameterized-query (ANALYZE) + escaping fixes.
---
# smartwire-python — Smart Associates internal build

## When this applies
Any Python project connecting to Netezza with smartwire-python, on any NPS generation.
**Always install the internal build, never stock PyPI nzpy** — stock nzpy
cannot do client-side external tables on NPS 7.x, and legacy SQL written
with `REMOTESOURCE 'odbc'` breaks on NPS 11.x.

## Canonical version: `0.2.15`
This is THE Python build to use in every Smart Associates project until a
newer SmartWire release supersedes it. Never `pip install nzpy` from PyPI.
From 0.2.12 (#941) the distribution is `smartwire` (`pip install smartwire`)
and the version is the SmartWire release number; `smartwire-python` is an
alias that depends on `smartwire` of the same version. The code of 0.2.12 is
the code of `1.17.6+smart.69`. Uninstall an old `smartwire-python`
1.17.6+smart.N before you install `smartwire`: both hold the module. In the
wrong order pip removes the module and reports success; repair it with
`pip install --force-reinstall --no-deps smartwire`.

## Where to get it
- **This skill ships it**: `wheels/smartwire-0.2.15-py3-none-any.whl`
  (alongside this SKILL.md) — copy into any project.
- Fork source: the out-of-tree fork repo `smartwire-python-smart`, branch
  `smart/remotesource-nps7`. The wheel above is what that repo's `dist/`
  produced, and is the artifact of record here.
- Vendored in SMF: `pg_smf/vendor/wheels/` plus its full dep closure
  (scramp, asn1crypto, looseversion) so customer container builds
  install it fully offline — the wheel is PRE-BUILT and copied, never
  built inside customer containers. Installed into the smf-base image,
  pinned in every module requirements.txt. **As of this writing pg_smf
  still vendors `+smart.5` (no Kerberos, and under the old nzpy name)** —
  bump it to the current wheel in a separate pg_smf-side change when SMF
  needs Kerberos-authenticated Netezza connections; this repo's
  current wheel is the source of truth.
- Optional speed-up: `pip install smartwire-speedups` (native row decoder,
  abi3 wheels, tag `py-vspeedups-X.Y.Z`). Pure Python is the default and the
  fallback: no extension means the Python decoder; `SMARTWIRE_NO_NATIVE=1`
  forces it. Check with `smartwire.core.native_decoder_active()`.
- Install: `pip install <wheel>` (add `--no-deps` on air-gapped hosts that
  already have scramp + looseversion). Note: the fork relaxes upstream's
  `scramp==1.4.12` pin (requires Python ≥3.10, uninstallable on 3.9) to
  `scramp>=1.4.5`.

## The problem it fixes (verified live, July 2026)

> **Default since `smart.9`: the driver announces client type ODBC (2).** It then sends `odbc` for the `REMOTESOURCE` values `python`, `odbc` and `jdbc` in an external table statement, with no version probe (unless `REMOTESOURCE_AUTOADAPT = False`: then write `odbc` yourself). NPS 7.2 and 11.2 both accept `odbc` from an ODBC session. The table and the rule in this section and in "What the patch does" apply only to a session that announces PYTHON (`NZPY_CLIENT_TYPE=python`). `REMOTESOURCE` with no quotes follows the same rule.

The valid literals for the external-table `REMOTESOURCE` option are
**compiled into the NPS backend** (`et::ETOptions::setRemoteSource` in
`/nz/kit/sbin/postgres`) — NOT configurable via any system table or view
(`_T_EXTTABALLOW` is a directory allow-list, `_T_CLIENT_COMPATIBILITY` is
CLI tool versioning; both checked, both unrelated):

| Server | `REMOTESOURCE 'python'` | `'odbc'`/`'jdbc'` from smartwire-python |
|---|---|---|
| NPS 7.2.x | ✗ literal unknown ("invalid value") | ✓ works — the option↔client-type cross-check doesn't know client type 13 (python), so nothing restricts it |
| NPS 11.x | ✓ works | ✗ "not defined to load/unload using a python client" — cross-check enforced |

No single literal works on both generations. nzpy's data-channel code was
never the problem — the backend-driven unload/load protocol is identical.

## What the patch does

`Cursor.execute` rewrites `REMOTESOURCE 'python'|'odbc'|'jdbc'` to what the
connected server accepts from a python client:
(This applies only to a session that announces PYTHON. The default session
announces ODBC and sends `odbc` on every generation, with no probe.)
- NPS major ≥ 11 → `'python'`
- NPS major < 11 → `'odbc'`

Server major version is probed once per connection
(`SELECT system_software_version FROM _v_system_info`), lazily — only when
an external-table statement is seen — and a good answer is cached. Probe
failure leaves the SQL untouched (stock behaviour, real error surfaces), and
is not cached: the next statement probes again (`smart.11`).

**Write `REMOTESOURCE 'python'` in application code and it works on every
NPS generation.** Opt out: `smartwire.core.REMOTESOURCE_AUTOADAPT = False`.

## Usage pattern
```python
import smartwire
assert '+smart' in smartwire.__version__   # guard against stock nzpy sneaking in

conn = smartwire.connect(user=..., password=..., host=..., port=5480, database=...)
conn.autocommit = True
cur = conn.cursor()

# Unload to a file on THIS machine (client-side):
cur.execute("""CREATE EXTERNAL TABLE '/data/out.csv'
               USING (REMOTESOURCE 'python' DELIMITER ',')
               AS SELECT * FROM "MY_TABLE" """)

# Load back from a local file:
cur.execute("""INSERT INTO "MY_TABLE_2" SELECT * FROM EXTERNAL '/data/out.csv'
               USING (REMOTESOURCE 'python' DELIMITER ',')""")
```

## smart.2: parameterized queries fixed too
Stock nzpy's qmark parameters fail on NPS 7 (`ANALYZE is supported only
with ODBC, JDBC, OLE-DB Prepared Statements`) — smartwire-python interpolates
client-side and only a preliminary `<query> ANALYZE` describe hits the
server; NPS < 11 refuses it from python clients (same compiled gating as
REMOTESOURCE). smart.2 skips that describe on NPS < 11, so `?` parameters
work everywhere. It also fixes upstream's missing parameter escaping
(`O'Brien` produced broken SQL / an injection vector — single quotes now
doubled; backslashes verified literal on Netezza and left alone).
Verified: parameterized SELECT/INSERT + nasty-string round-trips PASS on
NPS 7.2.1.11 and 11.2.1.10.

## smart.3: fixes adopted from the upstream issue tracker
- **#67**: `getpass.getuser()` KeyError in arbitrary-UID containers
  (OpenShift/k8s) killed the handshake — telemetry-only value now falls
  back to env/'unknown'. Verified by forcing getuser() to raise.
- **#61**: DBOS 4-byte abstime (OID 702 — OBJCREATED/OBJMODIFIED,
  backup/restore/qryhist catalog timestamps) decoded as epoch seconds
  (upstream `pass` reused the previous field's value).
- Minor: unload per-block log INFO→debug, `cursor.description` decodes
  names with the client encoding, WITH-clause plain+parameterized
  E2E-verified on NPS 7.2 + 11.2.

## Maintenance rules
- Rebase the fork when IBM® releases a new nzpy upstream, and update the IBM
  base named in `driver-src/PYPI.md`.
- A release sets the SmartWire version in `smartwire/_version.py` (setup.py
  reads it), in `alias-src/pyproject.toml` (also its `smartwire==` pin), and
  in the `__version__` of smartwire-sqlalchemy and smartwire-pyida. Rebuild
  the wheels; `scripts/ci/python_packages.py check` refuses a mismatch.
  Refresh `pg_smf/vendor/wheels/`, and change every `smartwire-python==` pin
  there to `smartwire==`.
- Re-run the E2E matrix after any rebase: unload+load with
  `REMOTESOURCE 'python'` on an NPS 7.2 box AND an NPS 11 box
  (the lab hosts are in the local, untracked test configuration).
- The `+smart` local version can never be published to / resolved from
  PyPI — installs must reference the wheel file (or a find-links dir).

## smart.6: Kerberos authentication

`smartwire.connect(..., kerberos=True)` authenticates from the caller's
Kerberos ticket cache instead of a password (`password=` is ignored in
this mode). Requires `kinit` to have been run for a principal the
appliance maps to a database user.

- New `smartwire/kerberos.py`: GSSAPI via `ctypes` against the system
  `libgssapi_krb5.so.2` (Heimdal fallback `libgssapi.so.3`) — **not**
  the `gssapi` PyPI package (needs krb5-devel + a compiler to install,
  unacceptable as a new hard dependency for a vendored driver). Password
  auth and plain import are unaffected on a host with no Kerberos
  runtime at all.
- smartwire-python announces ODBC (2) by default (`NPSCLIENT_TYPE_PYTHON` (13) with
  `NZPY_CLIENT_TYPE=python`); for both types the appliance offers the
  **legacy `krb5_sendauth` exchange (auth code 2)**, per the live
  auth-code matrix in `smartwire-drivers-program/PROTOCOL.md` (only
  client types 3/11 get the GSS code-7 path). Both codes are
  implemented; this driver actually exercises code 2.
- Idiomatic Python port of the exact byte sequence already live-proven
  in `smartwire-c/src/smartwire.c`'s `krb_auth_sendauth` — including the
  single `0x00` ack byte between the two `krb5_sendauth` strings and the
  AP-REQ (easy to miss; skipping it desyncs every later read) and the
  two DISTINCT length conventions on that socket (sendauth fields
  exclude their own 4-byte length prefix; every other message includes
  it).
- `host=` doubles as the SPN's host component: `netezza/<host>@<REALM>`,
  so it must be the appliance's FQDN exactly as it appears in its own
  keytab, not an IP or short name.
- **Live-verified** on NPS 7.2 with a Kerberos-mapped test user: connect
  with no password, `select current_user` returns the ticket principal.
  Password-auth regression re-verified on both NPS 7.2 and 11.2 after
  this change. **No Kerberos claim for NPS 11.2** — the lab's 11.2 test
  user isn't Kerberos-mapped there (environment limitation, not a
  driver failure).

## smart.4: charset correctness (the BEC-class conversion issues)
`char_varchar_encoding` now defaults to **latin9** — Netezza stores
CHAR/VARCHAR as LATIN9 (ISO 8859-15); upstream's latin-1 default silently
corrupted every differing code point on read (€→¤, Š→¦, ž→¸, œ→½, Ÿ→¾ —
verified live). Pass `char_varchar_encoding='latin'` only to reproduce the
old broken behaviour.

**Verified charset matrix (NPS 7.2.1.11 + 11.2.1.10, July 2026):**
cyrillic, Arabic (RTL), Hebrew (RTL), kanji, katakana, Chinese simplified
+ traditional, hangul, bidi-mixed, combining marks, Greek, 4-byte emoji,
Danish æøå — byte-exact through literal INSERT, parameterized INSERT,
`WHERE = ?` lookups, and external-table **load + unload** in both text and
`FORMAT 'internal' COMPRESS true` (backup-style binary). Also verified
independent of the appliance host locale (da_DK.iso885915 and en_US/latin1
locales with full NPS restarts — smartwire-python talks the wire protocol with
explicit encodings, so host locale does not affect driver fidelity).

**Server rules every app must know (NOT driver-fixable):**
1. **NFC required**: NPS rejects non-NFC UTF-8 ("Characters not in NFC
   format"). Data from macOS/HFS or anything NFD-decomposed must be
   normalized first: `unicodedata.normalize('NFC', s)`.
2. **Silent `?` substitution**: inserting characters outside LATIN9 into a
   CHAR/VARCHAR column does NOT error — the server silently stores `?`.
   Anything beyond LATIN9 belongs in NCHAR/NVARCHAR.
3. **Mixed-encoding unload files**: text-format external table files
   contain VARCHAR columns as LATIN9 bytes and NVARCHAR columns as UTF-8
   in the same file. smartwire-python round-trips this correctly; external tools
   post-processing those files must handle per-column encodings.

## Performance: verified no impact vs stock
Interleaved 3-round benchmark, stock upstream vs smart.4, against Striper
(physical NPS 7.2.1.11-P4, WAN) and the NPS 7.2 lab appliance (NPS 7.2.1.11-P2, LAN):
simple-query loops, 100KB-SQL statements (worst case for the per-execute
REMOTESOURCE regex scan), and 9.7k-row fetches are all **within ±1–4%
noise, both directions**. Parameterized queries: stock CRASHES on NPS 7
(ANALYZE error); smart runs them (60 queries: 0.22s LAN / 2.9s WAN) — on
NPS 11+ behaviour and cost are unchanged from stock. The per-connection
version probe fires only when a parameterised statement is actually used
(and, with `NZPY_CLIENT_TYPE=python`, a REMOTESOURCE statement) and is cached.

## External-facing write-up
Commercial blog post (Smart Associates theme, ready for publication):
`blog.html` (in this skill directory) — the defects, fixes and
customer value story without internal test detail.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*

## Large results stream (#408, smart.37)

`execute()` returns after the first `cursor.fetch_size` rows (default 1000; 0 reads all in `execute()`). Each fetch reads the next batch. `cursor.rowcount` is -1 after a SELECT in every mode, also with `fetch_size = 0` and after the last row: NPS sends no row count for a SELECT (as before #408). INSERT, UPDATE and DELETE give their count. `commit()`, `rollback()` and `close()` may run on another thread (for example a SQLAlchemy pool reset) when the owner thread does not read at that time.

## Bulk load and the small API items (0.2.14, CATALOG-AND-LOAD.md sections 6 and 7)

```python
res = smartwire.load_rows(conn, "ORDERS", [(1, "a"), (2, None)], columns=["ID", "NAME"])
res = smartwire.load_csv(conn, "ORDERS", "/data/orders.csv", max_errors=10)
res.sent, res.inserted, res.rejected, res.created, res.bad_rows

with conn.transaction():          # COMMIT at the end, ROLLBACK on an exception
    cur.execute("INSERT INTO t VALUES (?)", [1])

cur.callproc("MYPROC", [1, "x"])  # CALL MYPROC(?, ?) with bound values
cur.rownumber, cur.statusmessage  # next-row index; last command tag ('INSERT 0 3')
conn = smartwire.connect(..., on_connect=lambda c: c.cursor().execute("SET ..."))
pool.stats()                      # size, idle, in_use, min/max_size, waits, timeouts, discarded, closed
```

- One external-table INSERT from a private temp file (0600 in a 0700 dir, inside `local_data_dir` when set). The driver serves only that file during the load.
- `inserted` is the INSERT command tag. `max_errors=0` (default): one bad row fails the load, nothing inserted. More bad rows than `max_errors` raise `BadRowsError`.
- Runs in the caller's transaction and never commits it; under autocommit the helper owns one transaction. A table it created does not stay after a failure. With autocommit off, a failed load marks the transaction failed: `commit()` raises, `rollback()` works and removes the created table.
- Names follow SQL identifier rules: a plain name folds to identifier_case (upper on NPS), so "orders" loads ORDERS; '"orders"' keeps its case ("" = one quote). The SQL quotes the resolved name. Blanks around a plain name go (CSV header "id, name" gives ID, NAME).
- Error messages and WARNING lines name row, column and type with "refused by the server", never a field value or part of the server reason; the full server reason is in `bad_rows` and DEBUG.
- Every rule (SQL, USING options, type rules, CSV text rules, escape rule) is data in `bulk-load.json`, a byte-equal copy of `smartwire-drivers/bulk-load.json`.
- Escape rule (live on 7.2 and 11.2): delimiter `|`, escape `\`, NULL is `\N`; `\`, `|`, CR and LF get a `\` before them. NUL is refused.
- `transaction()` refuses nesting (no savepoints), an open transaction, and commit/rollback/autocommit changes or COMMIT/ROLLBACK text inside the block.

## Check a lost session (#258, smart.56)

`conn.session_id` is the server session id (`_V_SESSION.PID`). After a lost connection, `smartwire.session_state(session_id, **connect_options)` opens a new connection with the options you pass, reads that one `_V_SESSION` row and returns `SessionCheck(state, status, command, reason)`. `state` is `running` (row found; `status` `active` = a statement still runs), `gone` (no row and the own row is readable) or `unknown` (connect or read failed, or the view is not readable; never `gone`). It stops nothing and cannot prove a COMMIT landed.

## Catalog API, DDL reconstruction and DDL export (#944, CATALOG-AND-LOAD.md)

`smartwire.catalog` reads the NPS catalog on an open connection. Every query
and every DDL rule is a row of the package file `catalog-queries.json`.
README.md, "Catalog API and DDL reconstruction", has the full list.

- Lists: `tables()`, `views()`, `columns()`, `keys()`, `procedures()`,
  `synonyms()`, `sequences()`, `table_sizes()`, `sessions()`,
  `running_queries()`, `query_history()`, `users()`, `groups()`,
  `group_members()`, `functions()`, `aggregates()`, `objects()`,
  `plain_views()`, `external_table()`.
- DDL of one object: `ddl_statements(conn, kind, name, schema)` with `kind`
  `table`, `external_table`, `view`, `procedure`, `synonym` or `sequence`.
- DDL of one schema: `export_ddl(conn, schema, database=None, objects=None)`
  gives the statements in the order to run them. It exports six kinds:
  sequences, tables, external tables, views, procedures and synonyms. It
  does not export functions, aggregates, libraries or materialized views.
- A plain name folds to the `identifier_case` of the server, so "admin"
  finds ADMIN; a name in double quotes keeps its case (`'"admin"'` finds
  only a lower-case admin). This holds for every name and LIKE pattern of
  the named functions; the generic `query()` does not fold. A schema that
  does not exist raises `ObjectNotFoundError`. `objects` must be a
  non-empty list of kinds; a plain string raises `CatalogError`.
- A failed read raises. A refused or missing object raises an error that
  names it. No call returns an empty or partial answer for a failure.
- A user without ADMIN sees only some rows of the session, user, group and
  query history lists. That is a valid answer.
