# nzalchemy - Smart Associates build for IBM® Netezza® (`11.1.1+smart.2`)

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
pip install wheels/nzpy-1.17.6+smart.6-py3-none-any.whl
pip install wheels/nzalchemy-11.1.1+smart.2-py3-none-any.whl
```

```python
from sqlalchemy import create_engine
engine = create_engine("netezza+nzpy://user:pass@host:5480/DB")
```

Install both. The dialect is the SQLAlchemy layer; the driver underneath
carries the character set, external table and parameter escaping fixes, so
SQLAlchemy code inherits all of them. See the `nzpy` build alongside this
one.

### Kerberos authentication (inherited from nzpy `+smart.6`, live-verified)

`create_connect_args` forwards every extra DBAPI keyword straight to
`nzpy.connect()`, so Kerberos needs no dialect code at all — pass it via
`connect_args` (not the URL query string, whose values are always
strings, so `?kerberos=false` would still be truthy):

```python
engine = create_engine("netezza+nzpy://alice@nps-host:5480/SYSTEM",
                       connect_args={"kerberos": True})
```

Verified live: `engine.connect().execute(text("select current_user"))`
against **both NPS 7.2 and NPS 11.2** with a Kerberos-mapped user returns
the ticket principal, no password anywhere in the call.

## When to use the dialect, and when to use the driver directly

Reach for **nzalchemy** when a third-party tool is involved (pandas,
Superset, Airflow, Alembic), when an application wants ORM models, when
code must stay portable across databases, or for schema reflection.

Reach for **nzpy** directly for bulk data movement through external tables,
for appliance-specific work such as catalogue queries and maintenance
operations, and for minimal-footprint deployments. Most estates use both.

## Licence and attribution

This is a derivative work of IBM/nzalchemy, used and redistributed under the
**Apache License 2.0**. Upstream copyright and attribution notices are
unmodified. Four files differ from IBM master (`__init__.py`, `base.py`,
`nzpy.py`, `setup.py`); every changed hunk is commented, and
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
