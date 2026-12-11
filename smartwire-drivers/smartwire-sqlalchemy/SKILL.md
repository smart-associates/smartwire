---
name: smartwire-sqlalchemy
description: Use the Smart Associates smartwire-sqlalchemy dialect (PyPI `smartwire-sqlalchemy`, from 0.2.12; before, 11.1.1+smart.x) whenever SQLAlchemy talks to IBM® Netezza®. Stock IBM/nzalchemy 11.1.1 is SQLAlchemy-1.x-only and breaks on SQLAlchemy 2.0 ("Can't load plugin", reflection crashes, has_table failures) plus an import-time log-file lock that stops multiple processes. Covers what's fixed, install, and the charset dependency on the smart smartwire-python driver.
---
# smartwire-sqlalchemy — Smart Associates internal build

## When this applies
Any Python project using **SQLAlchemy** (Core or ORM) against IBM Netezza —
including anything using pandas `read_sql`/`to_sql`, Superset, Airflow, or
Alembic through a `smartwire://` engine. **Always install the internal
build, never stock IBM/nzalchemy** — stock 11.1.1 does not work on
SQLAlchemy 2.0.

## Canonical version: `0.2.12`
Pairs with the smartwire driver of the same SmartWire release (`smartwire 0.2.12`;
before #941 `smartwire-python 1.17.6+smart.x`). `pip install smartwire-sqlalchemy`
installs both. The code of 0.2.12 is the code of `11.1.1+smart.23`.
smartwire-sqlalchemy is the SQLAlchemy dialect layer; smartwire-python is the driver underneath
that carries the charset + external-table + parameter fixes. See
`smartwire-python`.

## Where to get it
- **This skill ships both wheels**: `wheels/smartwire_sqlalchemy-0.2.12-py3-none-any.whl`
  and the driver wheel `wheels/smartwire-0.2.12-py3-none-any.whl`.
- Fork source: the out-of-tree fork repo `smartwire-sqlalchemy-smart`, branch
  `smart/sqlalchemy2-compat`; its `README-SMART.md` has the full detail.
- NOT vendored into SMF — SMF uses smartwire-python directly, not SQLAlchemy. This is
  for other/external projects.

## Install
```bash
pip install wheels/smartwire-0.2.12-py3-none-any.whl
pip install wheels/smartwire_sqlalchemy-0.2.12-py3-none-any.whl
```
```python
from sqlalchemy import create_engine
engine = create_engine("smartwire://user:pass@host:5480/DB")
# bare smartwire:// also resolves (defaults to the smartwire-python driver)
```

## What's fixed (verified live NPS 7.2 + 11.2, SQLAlchemy 2.0.51 AND 1.4.54)

**SQLAlchemy 2.0 compatibility** — stock 11.1.1 targets the 1.x API and
raises all over reflection on 2.0. Fixed:
- bare-string `.execute()` → `text()`-wrapped (was `ObjectNotExecutableError`)
- kwarg bind params → params dict (2.0 requirement), all call sites
- `NetezzaInspector` passed the Engine to a method that needs a Connection
  (`get_view_names`, `get_table_oid`) → `'Engine' has no attribute 'execute'`
- `has_table`/`has_sequence` missing `**kw` → crashed on 2.0's `info_cache=`
  (this is IBM #11 "has_table returns wrong result" — the wrong result was
  the crash)

Connect, reflect (schemas/tables/views/columns/PK/FK/indexes/has_table),
`MetaData.reflect`, Core DML, multi-row insert, parameterised queries and
the ORM all work on 2.0.

**IBM #14 (multi-process log lock)** — was `logging.basicConfig(
filename='smartwire-sqlalchemy.log')` at import: file-lock contention between
processes, CWD pollution, root-logger hijack. Now a `NullHandler` module
logger; file logging opt-in via `NZALCHEMY_LOG_FILE` (+ `NZALCHEMY_LOG_LEVEL`),
PID-suffixed.

**IBM #4** — `setup.py` read `../README.md` (absent from sdist) → source
install crashed, which also skipped entry-point registration (feeding
#15/#8). Read defensively.

**IBM #15 / #8 ("Can't load plugin")** — bare `netezza` dialect registered
via entry point + `registry.register`; resolves even on odd installs.

**SA 2.0 deprecation** — replaced deprecated `_ConnectionFairy.connection`
(removed in 2.1) with `driver_connection`.

## Charset / multilingual
Correct international data (Cyrillic, Arabic, Hebrew, Chinese simpl.+trad.,
Japanese, Korean, Greek, Danish æøå, emoji) round-trips byte-exact through
Core, ORM and parameterised queries — because the underlying smart smartwire-python
decodes CHAR/VARCHAR as LATIN9 and escapes parameters correctly. Server
rules still apply (NFC-normalise input; use NVARCHAR for non-LATIN9; see
the smartwire-python skill).

## Performance & tuning (reviewed — already correct)
- `supports_statement_cache = True` (verified engaging) — the main SA 2.0
  perf lever.
- `supports_multivalues_insert = True` (batched inserts).
- Reflection is cache-backed.
- **Bulk load/unload: use Netezza external tables via smart smartwire-python**, not
  row-by-row ORM inserts — far faster and charset-correct across NPS
  generations.

## Maintenance
- Fixes go into the fork ONLY — never PR upstream (same policy as smartwire-python).
- Rebase on new IBM releases; bump `11.1.x+smart.N` in
  `smartwire_sqlalchemy/__init__.py`; rebuild the wheel; refresh this skill's wheels.
- Re-run the E2E matrix after any change: reflection + DML + multilingual
  round-trip on an NPS 7.2 box AND an NPS 11 box (lab: the NPS 7.2 lab appliance,
  the NPS 11.2 lab appliance; the lab admin login (local config only)).

## External-facing write-up
Commercial blog post: `blog.html` (Smart Associates web theme, publication-
ready) and `blog.md` (GitHub-rendered twin) — the SQLAlchemy-is-broken story,
the fixes, and the "dialect vs raw driver" decision guide.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
