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
| Sample data | upstream's `ae/datasets/` (15 MB of CSV files) is not in this fork |
| Release | `smartwire-pyida` 1.2+smart.20: `wheels/smartwire_pyida-1.2+smart.20-py3-none-any.whl`, built from `driver-src/pyproject.toml`. Not on PyPI |
| Python | 3.9 or later |

## Install

Both wheels are in `wheels/`; neither is on PyPI, so install them from there
(a package named `smartwire` on PyPI would be someone else's):

```bash
pip install wheels/smartwire_python-*.whl \
            wheels/smartwire_pyida-1.2+smart.20-py3-none-any.whl
```

The `*` in the smartwire-python wheel name stands for its version. If your shell
does not expand `*` (Windows), write the full file name that `dir wheels` shows.

`pip install 'wheels/smartwire_pyida-1.2+smart.20-py3-none-any.whl[odbc]'` adds
pyodbc for an ODBC connection. pandas, numpy, six and lazy come from PyPI.

`pip install 'wheels/smartwire_pyida-1.2+smart.20-py3-none-any.whl[jdbc]'` adds
JayDeBeApi and JPype for a JDBC connection. Two jars work:

```python
# the smartwire JDBC jar (smartwirejdbc.jar, from the smartwire-jdbc installer)
IdaDataBase(dsn="jdbc:smartwire://<HOST>:5480/<DB>", uid="<UID>", pwd="<PWD>")
# IBM's nzjdbc3.jar
IdaDataBase(dsn="jdbc:netezza://<HOST>:5480/<DB>", uid="<UID>", pwd="<PWD>")
```

Put the jar on `CLASSPATH`, or in the `smartwire_pyida` package folder. `uid`
and `pwd` go to the driver as connection properties, not in the URL. The
smartwire JDBC driver runs in auto-commit mode, so `jdbc:smartwire:` with
`autocommit=False` raises `IdaDataBaseError`.

## Coming from IBM nzpyida

The import name is `smartwire_pyida`. Code and samples written for upstream
(`import nzpyida`, `from nzpyida import IdaDataBase`) work after one change:

```python
import smartwire_pyida as nzpyida              # was: import nzpyida
from smartwire_pyida import IdaDataBase, IdaDataFrame
```

The class and function names (`IdaDataBase`, `IdaDataFrame`, `IdaSeries`, ...)
and the connection dict are upstream's. Two names are not ours to change and
still say `nzpyida`: the database on the appliance that holds the Analytic
Executable functions (see below), and the upstream documentation prose in
`driver-src/docs/` (its module paths and imports are updated).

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
| Each text that goes between single quotes in SQL goes through `quote_string` in `utils.py`: filter values, `loc` index values, the parameter string of each NZA procedure call (21 calls in `analytics/`, `train_test_split`, `_call_stored_procedure`), catalog lookups, `concat` keys, `entropy` targets | A `'` is legal in a Netezza column, table, schema or model name. Upstream wrote such text between quotes as it was: a filter on `nobody') OR ('1'='1` returned every row of the table, and an `id` given to `train_test_split` ended the parameter literal of the NZA call and dropped a table (both live tests, NPS 7.2) |
| A filter value and a `loc` index value have each `%` doubled | `get_state()` in `internals.py` uses the SQL of a view as a `%` format: a filter on `50%` raised an error, and one on `a%%b` silently became `a%b` |
| `loc` writes a list of index values as SQL literals | Upstream wrote the Python repr of the list (`["O'Brien"]` became the identifier `"O'Brien"`), and its `replace("'", "\'")` changed nothing |
| `reconnect()` keeps the `autocommit` setting of `__init__`; an ODBC reconnect also keeps the UTF-8 setup (`_connect_odbc`, one place for both) | Upstream reconnected at the driver's default. For smartwire that is autocommit on: after a reconnect of an `IdaDataBase(..., autocommit=False)`, an INSERT committed at once and `rollback()` undid nothing (live test, NPS 7.2 and 11.2) |
| An ODBC error message is read from `e.args`, not `e.value` (`rename`, `_check_connection`) | A pyodbc error has no `.value` (the pypyodbc one had): the handler raised `AttributeError`, hid the real message, and so `reconnect()`, which catches `IdaDataBaseError`, never ran for ODBC |
| The smartwire connection dict goes to `smartwire.connect` complete, on connect and on `reconnect()`: `ssl`, `local_data_dir`, `kerberos`, `timeout` and every other `connect` option. `ssl_verify` and `ssl_root_cert` are also accepted as top-level keys and go into the `ssl` dict. An unknown key raises `IdaDataBaseError` (#89) | Upstream copied 7 keys and ignored the others without an error, so a requested TLS check or file confinement was silently absent |
| A wrong type for `dsn`, `uid` or `pwd` raises the intended `TypeError` | The message had `%,` in it, so it raised `ValueError: unsupported format character` |
| `pyodbc` is the extra `odbc` (`pip install 'smartwire-pyida[odbc]'`); `pypyodbc` is no longer required | The smartwire path needs neither. `pyodbc` needs the unixODBC library at run time; `pypyodbc` was not imported anywhere. An ODBC connection without `pyodbc` says how to install it. Checked: a clean install has neither library and connects to NPS 7.2 and 11.2 |
| The three notebooks in `smartwire_pyida/ae/client code examples/` have placeholders for the Watson Studio project id and project access token, and a first cell that says so | Upstream committed a real project id and access token (IBM's, public in the upstream repository). We cannot revoke it; we do not redistribute it. It remains in the history of this repository at the fork-point commit `fe1fae7` |
| The distribution is `smartwire-pyida` and the import name `smartwire_pyida`; `pyproject.toml` replaces upstream's `setup.py`, `setup.cfg`, `MANIFEST.in` and `VERSION`; the wheel names Smart Associates Limited as author and declares `BSD-3-Clause` | Upstream's metadata named the package `nzpyida` and IBM Corp. (with two IBM engineers' addresses) as author of what is now our modified build. Release name decided by Huw (#13). The wheel leaves out upstream's test suites and example scripts |
| An uploaded column name goes through `quote_identifier` in `utils.py` | A `"` in a DataFrame column name changed the DDL. NPS refuses a `"` in a name, so the upload now fails with the server's own message |
| 1.2+smart.20 (#892): `IdaDataBase.__exit__(self, exc_type, exc, tb)` closes the connection and returns False, so `with IdaDataBase(...)` works and an error inside the block propagates | Upstream nzpyida 3d889d0 has `__exit__(self)` (base.py 1779): every with-block raised TypeError on exit, hid the real error and skipped the close. Offline proof: test/with_block_892_test.py |
| 1.2+smart.19 (#681): `IdaSeries.min()` and `.max()` read the result with `.iloc[0]`, not `result[0]` | Upstream nzpyida 3d889d0 has `result[0]`: a FutureWarning on pandas 2 and a KeyError on pandas 3, because the result is indexed by the column name. Offline proof: test/series_iloc_681_test.py, on pandas 2 and pandas 3 |
| 1.2+smart.18 (#636): an `IdaDataBase` on the nzpy path no longer passes `logLevel=0`, so the driver logger keeps the application's level (the driver default, #567). Before, pyida forced DEBUG and wrote SQL text to the application's log | Upstream has no logLevel default; the forced default came from the fork. Offline proof: test/log_default_636_test.py |
| 1.2+smart.17 (#542): the COVAR_SAMP and CORR install checks in `cov` and `corr` call the function with constant arguments, not `select count(*) from _V_OBJECT`. Only a "does not exist" answer means not installed; other errors propagate | Upstream read `_V_OBJECT` (nzpyida 3d889d0 statistics.py:737 and :874), so a least-privilege user got a permission error before the statistic ran. Offline proof: test/covar_corr_probe_542_test.py. Live: on NPS 11.2 the probe returns `Function 'COVAR_SAMP(INT4, INT4)' does not exist` and `Permission denied on "_T_OBJECT"` for `_V_OBJECT` |
| 1.2+smart.17 (#437): an ODBC `IdaDataBase` detects Netezza with `select count(*) from _v_dual`, not `_V_OBJECT` | Upstream read `_V_OBJECT` (nzpyida 3d889d0 base.py), so a user with no right on `_T_OBJECT` could not connect: the Db2 probe failed too and the constructor raised. Offline proof: test/odbc_probe_437_test.py; live: a user with no `_V_OBJECT` right reads `_v_dual` on NPS 7.2 and 11.2 (the lab has no 64-bit ODBC driver, so the constructor itself runs offline) |
| 1.2+smart.15 (#436): `describe()` no longer raises IndexError on a small table, and a one-column `describe()` returns floats, not namedtuples, in the percentile cells. The percentile query has `ORDER BY rn`. `min()` and `max()` return the non-NULL extreme of a VARCHAR column that has a NULL | Upstream paired percentile rows by list position, so two windows that share a row number overran the list (nzpyida 3d889d0 statistics.py:164, 171, 599). It added `itertuples()` rows to the frame, and it turned a non-numeric MIN or MAX into NaN when the column had a NULL. Offline proof: test/describe_436_test.py; live: SW436_* tables on NPS 7.2 and 11.2 |
| 1.2+smart.14 (#303): `statistics.train_test_split()` commits only an autocommit connection, through `_autocommit()` (the #232 rule). `add_column()` refuses a manual-commit connection with a clear error before it sends or commits anything: NPS does not allow `ALTER TABLE ... ADD COLUMN` in a transaction block (live, NPS 7.2 and 11.2) | Upstream called `commit()` in every mode in these helpers (nzpyida 3d889d0 base.py 1378/1390/1412, statistics.py 825), so they committed the earlier work of a manual connection, and a later `rollback()` undid nothing. Offline proof: test/manual_commit_helpers_303_test.py; live: a manual connection keeps its open INSERT after the refusal |
| 1.2+smart.13 (#259): on an ODBC connection, `ida_query(..., autocommit=True)` of a statement with no result set commits only an autocommit connection, through `_autocommit()`. A failed statement on the ODBC path marks a manual-commit transaction as failed (#159): the next statement is refused, and `commit()` raises "commit() did not commit" and rolls back. The constructor ends the failed transaction of its Netezza probe before the Db2 probe | Upstream called `commit()` in every mode on this path, so a manual connection was committed against its caller's wish (`DELETE`, then an `INSERT` with `autocommit=True`, then `rollback()`: the `DELETE` stayed). A failed statement did not mark the transaction, so a later `commit()` read as a success; pandas 2 also rolls the connection back on a failed statement, so the earlier work was lost in silence. Offline proof only: the lab has no 64-bit Netezza ODBC driver |
| 1.2+smart.12 (#232): each `IdaDataBase` keeps its own autocommit mode. `_autocommit()` (called by `as_idadataframe`, by `ida_query(..., autocommit=True)` and by the IdaDataFrame operations) and `close()` read the mode of their own connection. The ODBC path follows the same rule since 1.2+smart.13 (#259). The driver no longer writes the environment variable `AUTOCOMMIT`, and a value that the user sets has no effect on a connection. `utils.set_autocommit` stays for old code only: it has no effect on an `IdaDataBase`, and it emits a `DeprecationWarning` and logs a WARNING ("set_autocommit has no effect on an open or new IdaDataBase; pass autocommit= to the constructor") | Upstream wrote the `autocommit` argument to the process-wide variable `AUTOCOMMIT` in `IdaDataBase.__init__`, and read it to decide each commit. So the last `IdaDataBase` opened decided for all of them: a manual connection was committed against its caller's wish, and `rollback()` did not remove the table of `as_idadataframe` (live, NPS 7.2 and 11.2) |
| 1.2+smart.11 (#173, #220): `ida_query` reads the result of the last statement of a multi-statement query through `nextset()`; a fetch error is raised and never reads as "no rows". The wheel is rebuilt with smartwire-python 1.17.6+smart.21 | Before, `ida_query` read only the first result set after #154, and the committed wheel did not contain the 0.2.8 driver fixes |
| 1.2+smart.10 (#159): `ida_query`, `ida_scalar_query` and `_prepare_and_execute` refuse empty, blank and comment-only SQL with `ValueError: no SQL statement` before the connection probe, and send nothing; the scan follows NPS (a `--` comment ends at LF or CR, `/* */` comments nest, an unterminated `/*` goes to the server). In manual-commit mode (`autocommit=False`) a failed statement marks the transaction as failed: later statements raise `IdaDataBaseError` ("transaction is aborted") and are not sent, `commit()` rolls back and raises, `rollback()` clears the state; pyida never reconnects after a failed statement in this mode, and `add_column` does not retry. A statement with no result set returns None; a failed fetch raises. The connection probe reads `TransactionAbortedError` (25P02) as a live session; `rollback()` sends no probe; `close()` always closes the connection; `reconnect()` closes the old connection first | Empty SQL raised `TypeError: 'NoneType' object is not subscriptable`; comment-only SQL returned None. With IBM `nzjdbc3.jar` (live) and smartwire-python before #146, statements after a failed one gave no error: a SELECT read as empty and `commit()` read as a success but committed nothing. With smartwire-python after #146 the `select 1` probe failed in an aborted transaction: `rollback()` and `close()` could not run, and a reconnect opened a new session and left the old one open with its locks |
| 1.2+smart.9: the JDBC path connects: JPype 1.0 or later is accepted (the extra `jdbc` pins `Jpype1==1.8.1`, Dependabot #136); `jdbc:smartwire:` URLs use the smartwire JDBC jar; `uid` and `pwd` go to the driver as connection properties; every known driver jar on `CLASSPATH` or in the package folder goes on the JVM class path, so both jars work in one process; the JVM starts with `convertStrings=True`, so text values are Python `str`; on a JDBC connection in auto-commit mode, `commit()`, `rollback()`, `close()` and the commit after each write skip the driver call (IBM `nzjdbc3.jar` raises on it); start-up reads `identifier_case` with a `CAST` to `VARCHAR` (IBM `nzjdbc3.jar` cannot read that `CHAR` value from NPS 7.2); the "jar not found" help prints only when the driver class is missing (#139) | Upstream refused every JPype except 0.6.3, so with the pinned 1.7.1 every JDBC connection failed before it connected. Upstream also appended `;user=...;password=...` to the URL, so a `;` in a password added URL options. Upstream started the JVM with only the first matching jar, so a second JDBC URL type failed with "class not found". With JPype 1.x every text value was a `java.lang.String`, and `as_idadataframe` failed in numpy (found live) |
| 1.2+smart.8: `tapply` and `tapply_class` quote every column name in the AE call (#94) | Before, a column name could change the SQL that the AE call runs |
| 1.2+smart.7: a dict DSN passes every `smartwire.connect` option (`ssl`, `ssl_verify`, `ssl_root_cert`, `local_data_dir`, `kerberos` and the rest) to the driver and refuses an unknown key (#89) | Before, pyida dropped these options, so a caller who asked for TLS verification or file containment got neither |
| 1.2+smart.6: one shared INZA value check (`utils.inza_value`, `inza_list_item`) covers `_call_stored_procedure`, `map_to_props`, `ModelManager` and `train_test_split` fraction/seed (#70) | Before, the analytics package could add a parameter through a comma in a model, user or privilege value |
| 1.2+smart.5: a comma or double quote in a single-value NZA parameter, and a comma in a column name that `cov()`/`corr()` pass as `incolumn`, raise ValueError before any CALL (#60) | Before, such a value could add or override a parameter such as `outtable` |
| 1.2+smart.4: a `%` in a column name works; list parameters of NZA calls are `A;B`, not the characters of a repr; in `ae/` the package name is validated, table and column names are quoted, the 64-column blocks are correct and the install code imports `os` (#13) | Before, `get_state()` failed on a `%` in a name and a list parameter reached the procedure as `[ ' A ' ,   ' B ' ]` |
| 1.2+smart.3: every table and column name passes through `quote_identifier` (#43) | A column name with a double quote, read from the catalog, could leave its identifier and run as SQL with the analyst's rights. `test/identifier_lint_test.py` fails the build on a raw quote concatenation |
| 1.2+smart.2: the extra `jdbc` pins `Jpype1==1.7.1` and the extra `test` pins `flaky==3.8.1` (Dependabot #25, #24) | Upstream pinned `Jpype1==0.6.3` (2017) and `flaky==3.4.0`. Checked: pip resolves both extras with `JayDeBeApi` 1.2.3, and `import jaydebeapi` works. The JDBC connection path has no live test |

Checked on 2026-10-08 against NPS 7.2.1.11 with a least-privilege account:
connection through `smartwire.core`, `IdaDataFrame` shape and `head()` on a
7,043-row table. The Analytic Executable functions are not yet tested.

## Tests

| Test | What it proves | Needs |
|---|---|---|
| `test/upload_test.py` | Each value type becomes the right SQL literal, and each pandas dtype the right column type | Nothing. Run it under pandas 2 and pandas 3 |
| `test/connection_test.py` | The `TypeError` for a wrong argument type, the message of a pyodbc error, and that an ODBC reconnect keeps autocommit and UTF-8 (with a fake `pyodbc`) | Nothing |
| `test/quoting_test.py` | A name or a text with a `'` in it stays one literal in a filter, an NZA call and `train_test_split` | Nothing |
| `test/live_e2e.py` | A round trip of hostile values, a chunked append, the statistics of one column, text with `'` and `%` through filter and `loc`, a crafted NZA parameter (a canary table must survive), and a rollback after `reconnect()`, on one NPS 7.x and one NPS 11.x system | `SMARTWIRE_TEST_HOSTS`, `SMARTWIRE_TEST_USER`, `SMARTWIRE_TEST_PASSWORD` (see the file) |
| `driver-src/smartwire_pyida/tests/` | IBM's own suite, from `driver-src/`: `pytest smartwire_pyida/tests --hostname <host> --dsn <db> --uid <user> --pwd <password> --esri false` | A lab system. The geo tests need the ESRI sample tables `SAMPLES.GEO_*` |

IBM's suite has failures that are not caused by this fork; the same tests
failed before and after the corrections, all from the configuration of the
lab systems. On NPS 7.2, NZA was initialised in the test database on
2026-10-08 21:05; since then all 421 tests pass there, with this fork and with
the code before it.

| Tests | NPS 7.2 | NPS 11.2 |
|---|---|---|
| 8 model tests in `test_base.py` | pass since 2026-10-08 21:05 (before: NZA metadata not initialised, `NZAUT-0190E`) | no database `NZA` |
| `cov`, `corr` | pass since 2026-10-08 21:05 (before: `NZAUT-0199E` in the NZA procedure `CORRELATION`) | no database `NZA` |
| 2 `_check_procedure` tests in `test_base_private.py` | pass | no database `NZA` |

## Server requirements for Analytic Executables

The functions `NZFunApply`, `NZFunTApply`, `NZFunGroupedApply` and `NZInstall`
call server functions in a database named `nzpyida`: `py_udtf_any`,
`py_udtf_host` and `py_udtf_install`. Check that they exist before you use
this part of the package. The INZA model wrappers do not need them.

> **Warning: read this before you install those server functions.** Whether
> this fork offers Analytic Executables at all is an open decision (#13).
> Until it is made, `ae/` is unchanged from upstream and not supported.
>
> - **They cannot exist on NPS 7.2.** NPS 7.2.1.11 rejects a table function
>   with a variable output shape, and all three functions have one. A
>   variable input works. NPS 11.2 is not yet tested.
> - **They give code execution as root.** An Analytic Executable runs as
>   `nz` on the host and as `root` on each SPU. The Python source is an SQL
>   argument (`CODE_TO_EXECUTE`, the last input column), so each user with
>   EXECUTE on these functions can run any code as root on the SPUs. Grant
>   EXECUTE as you would grant root.
>
> Source: the Analytic Executable test of 2026-10-08 on NPS 7.2.1.11
> (FeatureFactory runbook `docs/runbooks/analytic-executables-python-setup.md`,
> section 8.3).

## Licence

BSD 3-clause, copyright IBM Corp. See `driver-src/LICENSE.txt` and the
repository `NOTICE` file.

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. Part of our native-drivers programme.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*

## TLS and file confinement with the connection dict

```python
idadb = IdaDataBase({
    "host": "nps.example.com", "database": "SALES", "user": "u", "password": "p",
    "securityLevel": 3,
    "ssl_verify": "full",              # none | ca | full
    "ssl_root_cert": "/etc/pki/ca.pem",
    "local_data_dir": "/srv/etl",      # confine server-named external-table files
})
```

The keys are the parameters of `smartwire.connect`, plus `ssl_verify` and
`ssl_root_cert`. A key that `smartwire.connect` does not accept raises
`IdaDataBaseError` before the connection opens. Test (offline):
`python3 -m pytest test/nzpy_dict_89_test.py`.
