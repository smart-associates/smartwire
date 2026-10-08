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
| An uploaded value becomes SQL in one function, `_sql_literal` in `base.py` | Upstream stored each backslash as an apostrophe (`C:\temp` became `C:'temp`), wrote each value that was not a `str`, `bool` or `datetime` into the SQL unquoted (so its text ran as SQL), wrote `numpy.bool_` unquoted and `inf` as a column name |
| The column type of a new table comes from `pandas.api.types`, in `_column_datatype` in `base.py` | Under pandas 3, text has the dtype `str` and dates can be `datetime64[us]`. Upstream compared dtypes by identity, made these columns `DOUBLE`, and every upload failed with `Bad float8 input format`. Also: `INT` is chosen only when the minimum fits too, and a primary key is kept on every column type |
| `append()` splits a large DataFrame into row slices | Upstream used `np.array_split`, which under pandas 3 returns arrays, not DataFrames, so each upload of more than one chunk failed |
| The one-column results of `mean`, `std`, `var`, `median`, `sum`, `count`, `count_distinct`, `mad` and `quantile` are read with `.iloc[0]` | pandas 3 reads `series[0]` as a label, and these raised `KeyError` |
| `mad` measures the deviation from the mean | Upstream measured it from `abs(mean)`: for a column with a negative mean the value was wrong (7.75 in the place of 2.125 in the live test) |
| `tests/test_filtering.py` reads Series values with `.iloc[0]` | The same pandas 3 change, in IBM's own test |

Checked on 2026-10-08 against NPS 7.2.1.11 with a least-privilege account:
connection through `smartwire.core`, `IdaDataFrame` shape and `head()` on a
7,043-row table. The Analytic Executable functions are not yet tested.

## Tests

| Test | What it proves | Needs |
|---|---|---|
| `test/upload_test.py` | Each value type becomes the right SQL literal, and each pandas dtype the right column type | Nothing. Run it under pandas 2 and pandas 3 |
| `test/live_e2e.py` | A round trip of hostile values, a chunked append, and the statistics of one column, on one NPS 7.x and one NPS 11.x system | `SMARTWIRE_TEST_HOSTS`, `SMARTWIRE_TEST_USER`, `SMARTWIRE_TEST_PASSWORD` (see the file) |
| `driver-src/nzpyida/tests/` | IBM's own suite: `pytest nzpyida/tests --hostname <host> --dsn <db> --uid <user> --pwd <password> --esri false` | A lab system. The geo tests need the ESRI sample tables `SAMPLES.GEO_*` |

IBM's suite has failures that are not caused by this fork. With pandas 2 on
2026-10-08, the same tests failed before and after the corrections, all from
the configuration of the lab systems:

| Tests | NPS 7.2 | NPS 11.2 |
|---|---|---|
| 8 model tests in `test_base.py` | NZA metadata is not initialised in the test database (`NZAUT-0190E`); `show_models` reads a schema `INZA` that does not exist | no database `NZA` |
| `cov`, `corr` | the NZA procedure `CORRELATION` fails with `NZAUT-0199E` (object already exists) | no database `NZA` |
| 2 `_check_procedure` tests in `test_base_private.py` | pass | no database `NZA` |

## Server requirements for Analytic Executables

The functions `NZFunApply`, `NZFunTApply`, `NZFunGroupedApply` and `NZInstall`
call server functions in a database named `nzpyida`: `py_udtf_any`,
`py_udtf_host` and `py_udtf_install`. Check that they exist before you use
this part of the package. The INZA model wrappers do not need them.

## Licence

BSD 3-clause, copyright IBM Corp. See `driver-src/LICENSE.txt` and the
repository `NOTICE` file.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
