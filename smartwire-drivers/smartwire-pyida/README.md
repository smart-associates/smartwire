# smartwire-pyida - Smart Associates fork of IBM nzpyida

A fork of **[IBM/nzpyida](https://github.com/IBM/nzpyida)**, the Python
interface to IBM Netezza in-database analytics (INZA) and to Analytic
Executables (custom Python code that runs inside the database).

## Why this fork exists

- Upstream requires the IBM `nzpy` driver. This fork uses `smartwire-python`,
  the Smart Associates build of that driver, through the same interface.
- Upstream has had no commit since 2023-11-10.

## State

| Item | State |
|---|---|
| Fork point | IBM/nzpyida commit `3d889d0` (2023-11-10, version 1.2) |
| Source | `driver-src/` |
| Driver | `smartwire-python`, imported as `import smartwire as nzpy` |
| Sample data | `nzpyida/ae/datasets/` (15 MB of CSV files) is not in this fork |
| Release | none yet: no wheel, no version of our own |

## Changes from upstream

| Change | Reason |
|---|---|
| `import smartwire as nzpy` in `base.py`, `geo_frame.py`, `geo_series.py` and 2 test files; `smartwire-python` in `install_requires` | Upstream requires IBM `nzpy` |
| The database name comes from `select CURRENT_CATALOG` | Upstream reads the system table `_T_OBJECT`. A least-privilege account has no right on it, and the connection failed with `Permission denied on "_T_OBJECT"` |

Checked on 2026-10-08 against NPS 7.2.1.11 with a least-privilege account:
connection through `smartwire.core`, `IdaDataFrame` shape and `head()` on a
7,043-row table. The Analytic Executable functions are not yet tested.

## Server requirements for Analytic Executables

The functions `NZFunApply`, `NZFunTApply`, `NZFunGroupedApply` and `NZInstall`
call server functions in a database named `nzpyida`: `py_udtf_any`,
`py_udtf_host` and `py_udtf_install`. Check that they exist before you use
this part of the package. The INZA model wrappers do not need them.

## Licence

BSD 3-clause, copyright IBM Corp. See `driver-src/LICENSE.txt` and the
repository `NOTICE` file.

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. Part of our native-drivers programme.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
