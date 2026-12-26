# smartwire-pyida - Smart Associates fork of IBM nzpyida

A fork of **[IBM/nzpyida](https://github.com/IBM/nzpyida)**, the Python
interface to IBM Netezza in-database analytics (INZA) and to Analytic
Executables (custom Python code that runs inside the database).

## Why this fork exists

- Upstream requires the IBM `nzpy` driver. This fork uses `smartwire`,
  the Smart Associates build of that driver, through the same interface.
- Upstream has had no commit since 2023-11-10.

## State

| Item | State |
|---|---|
| Fork point | IBM/nzpyida commit `3d889d0` (2023-11-10, version 1.2) |
| Source | `driver-src/` |
| Driver | `smartwire` (PyPI `smartwire`), imported as `import smartwire as nzpy` |
| Sample data | upstream's `ae/datasets/` (15 MB of CSV files) is not in this fork |
| Release | `smartwire-pyida` 0.2.16: `wheels/smartwire_pyida-0.2.16-py3-none-any.whl`, built from `driver-src/pyproject.toml`. On PyPI as `smartwire-pyida` from 0.2.12 (#941). The code of 0.2.12 is the code of 1.2+smart.20 |
| Python | 3.9 or later |

## Install

```bash
pip install smartwire-pyida             # from PyPI, from 0.2.12; installs smartwire too
```

Or install the two wheels in `wheels/`:

```bash
pip install wheels/smartwire-0.2.16-py3-none-any.whl \
            wheels/smartwire_pyida-0.2.16-py3-none-any.whl
```

From 0.2.12 the version is the SmartWire release number (before:
`1.2+smart.N`), and the driver dependency is `smartwire` (before:
`smartwire-python`). Read "Upgrade from a repository wheel" below before you
install 0.2.12 over an old wheel. The PyPI page of the package is
[`driver-src/PYPI.md`](driver-src/PYPI.md).

`pip install 'smartwire-pyida[odbc]'` adds pyodbc for an ODBC connection.
pandas, numpy, six and lazy come from PyPI.

`pip install 'smartwire-pyida[jdbc]'` adds JayDeBeApi and JPype for a JDBC
connection. Two jars work:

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

### Upgrade from a repository wheel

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
   pip install "smartwire-pyida==0.2.16"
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

## Changes from IBM nzpyida

Compared with IBM nzpyida at fork point `3d889d0`. This table lists API-visible differences only. Each row was checked against `git show 3d889d0:nzpyida/<file>`. The table "Changes from upstream" below gives the reasons, the internal changes and the offline proofs.

| Kind | Item | IBM nzpyida | This build |
|---|---|---|---|
| CHANGED | Package and import name | `nzpyida` | `smartwire_pyida` (distribution `smartwire-pyida`) |
| CHANGED | Driver | `import nzpy` (IBM nzpy) | `import smartwire as nzpy` (smartwire-python) |
| CHANGED | Dict `dsn`: accepted keys | Reads 7 keys (`host`, `port`, `database`, `securityLevel`, `logLevel`, `user`, `password`); ignores every other key without an error | Passes every `smartwire.connect()` option; an unknown key raises `IdaDataBaseError` |
| CHANGED | Dict `dsn`: `port` default | `0` was passed to the driver | `5480` when `port` is missing or 0 or less |
| CHANGED | Dict `dsn`: `logLevel` default | `0` (DEBUG) | Not passed; the driver default (no level) applies |
| CHANGED | `IdaDataBase(dsn, uid, pwd)` with a wrong argument type | `ValueError: unsupported format character` (bad message format) | `TypeError` with the argument name |
| CHANGED | `autocommit` | A process-wide environment variable `AUTOCOMMIT` (set by `utils.set_autocommit()`) decided the commit | Each `IdaDataBase` keeps the mode of its own constructor argument |
| CHANGED | `utils.set_autocommit()` | Set `AUTOCOMMIT` for all connections | No effect on a connection; emits `DeprecationWarning` |
| CHANGED | `IdaDataBase.reconnect()` | Reconnected at the driver default | Keeps the `autocommit` setting of the constructor |
| CHANGED | `ida_query()`, `ida_scalar_query()`, empty or comment-only SQL | Not checked; the server answer gave `TypeError` or `None` | `ValueError("no SQL statement...")`; a non-`str` query raises `TypeError`; nothing is sent |
| CHANGED | After a failed statement with `autocommit=False` | Later statements and `commit()` read as success | Later statements raise `IdaDataBaseError` and are not sent; `commit()` rolls back and raises; `rollback()` clears the state |
| CHANGED | `IdaDataBase.add_column()` with `autocommit=False` | Committed the open transaction first | Raises `IdaDataBaseError` before it sends anything |
| CHANGED | `statistics.train_test_split()` | `commit()` in every mode | Commits only an autocommit connection |
| CHANGED | `ida_query()` of a multi-statement query | First result set only | Result of the last statement, read through `nextset()`; a fetch error raises |
| CHANGED | `as_idadataframe()`, `append()` | Wrote a value that is not `str`, `bool` or `datetime` unquoted; text with a backslash changed; used `np.array_split` | One literal function (`utils.sql_literal`); column type from `pandas.api.types`; row slices |
| CHANGED | `IdaDataFrame.mad()` and `IdaSeries.mad()` | Deviation from `abs(mean)` | Deviation from the mean |
| CHANGED | `IdaSeries.min()`, `.max()`, one-column `mean`, `std`, `var`, `median`, `sum`, `count`, `quantile` | Read `result[0]` (`FutureWarning` on pandas 2, `KeyError` on pandas 3) | Read `.iloc[0]` |
| CHANGED | `describe()` on a small table | `IndexError` | Works; one-column `describe()` returns floats |
| CHANGED | `cov()`, `corr()` install check | Read `_V_OBJECT` (permission error for a least-privilege user) | Calls the function with constant arguments |
| CHANGED | Filters and `loc` with `%` or `'` in a value | `%` raised an error or changed; a list became a Python repr | Quoted as SQL literals; `%` doubled |
| CHANGED | `ae.NZFunTApply` column list | Joined the column names unquoted (`",".join(columns)`) | Each name quoted through `result_builder.compress_columns_string()` |
| CHANGED | INZA calls (`ModelManager`, `train_test_split`, `cov()`, `corr()`, model wrappers) with a comma or double quote in a value | The value could add or replace a procedure parameter | `ValueError` before any CALL (`utils.inza_value()`) |
| CHANGED | `ae` package name | Not checked | Checked by `ae.shaper.check_package_name()` |
| CHANGED | Install requirements | `pandas`, `numpy`, `six`, `pypyodbc`, `pyodbc`, `lazy`, `nzpy` | `pandas`, `numpy`, `six`, `lazy`, `smartwire`; extras `odbc` (pyodbc) and `jdbc` (JayDeBeApi, JPype) |
| CHANGED | ODBC connect probe | `select count(*) from _V_OBJECT` | `select count(*) from _v_dual` |
| NEW | `jdbc:smartwire:` URL prefix | Raised `IdaDataBaseError` (only `jdbc:db2:` and `jdbc:netezza:`) | Accepted; `autocommit=False` raises `IdaDataBaseError` |
| NEW | Dict `dsn` keys `ssl_verify`, `ssl_root_cert` | None | Merged into the `ssl` dict of the driver |
| NEW | `utils.quote_identifier()`, `quote_names()`, `quote_string()`, `sql_literal()`, `inza_value()`, `inza_list_item()` | None | Quoting and value checks that every SQL builder uses |
| NEW | `ae.result_builder.table_sql()`, `ae.shaper.check_package_name()` | None | Quoted table name; package name check |
| NEW | `smartwire_pyida.__version__` | None | `"0.2.16"`, the SmartWire release number (`"1.2+smart.20"` before #941) |
| REMOVED | Dependency on `pypyodbc` | Required | Not required |
| REMOVED | Effect of the `AUTOCOMMIT` environment variable | Decided the commit of every connection | None |
| REMOVED | Sample data `ae/datasets/` (15 MB of CSV) and upstream test suites in the wheel | Shipped | Not in this fork |

## Changes from upstream

| Change | Reason |
|---|---|
| `import smartwire as nzpy` in `base.py`, `geo_frame.py`, `geo_series.py` and 2 test files; `smartwire` in `install_requires` (`smartwire-python` before #941) | Upstream requires IBM `nzpy` |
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
| 0.2.16: a failed column read and `close()` drop the temporary views that stayed on the server before. `close()` never commits uncommitted work | Temporary views stayed in the database after the session |
| 0.2.15: no code change. The version follows the SmartWire release, as for every SmartWire Python package | The four packages have one version, so a new driver release raises this version too |
| 0.2.14: no code change. The version follows the SmartWire release, as for every SmartWire Python package | The four packages have one version, so a new driver release raises this version too |
| 0.2.13: no code change. The version follows the SmartWire release, as for every SmartWire Python package | The four packages have one version, so a new driver release raises this version too |
| 0.2.12 (#941): the version is the SmartWire release number, the same for every SmartWire Python package; the driver dependency is `smartwire>=0.2.12`; the wheel names Smart Associates (smartwire-support@smart.associates) as author and maintainer; PYPI.md is the PyPI page | PyPI refuses a local version such as `1.2+smart.20`, and `smartwire-python>=1.17.6` can never match the new driver versions |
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

> **Warning: Analytic Executables are not included in this release.** The
> server launcher (`py_udtf_any.py`) and the server functions are NOT part of
> `smartwire-pyida`. The `ae` classes only call functions that already exist.
> You must install your own launcher and functions on the appliance. Without
> them, `NZFunApply`, `NZFunTApply`, `NZFunGroupedApply` and `NZInstall`
> fail. The launcher is tracked in #13.
>
> - **They cannot exist on NPS 7.2.** NPS 7.2.1.11 rejects a table function
>   with a variable output shape, and all three functions have one. A
>   variable input works. NPS 11.2 is not yet tested.
> - **A member of `PYIDA_AE_USERS` can run any Python code as `nz` on the
>   host and as `root` on every SPU.** The Python source is an SQL argument
>   (`CODE_TO_EXECUTE`, the last input column). Grant EXECUTE as you would
>   grant root.
>
> Source: the Analytic Executable test of 2026-10-08 on NPS 7.2.1.11
> (FeatureFactory runbook `docs/runbooks/analytic-executables-python-setup.md`,
> section 8.3).

### Who may run the server functions

The client code of this package runs no `GRANT` statement. It never grants
EXECUTE on `py_udtf_any`, `py_udtf_host` or `py_udtf_install`. The DBA who
installs the functions must follow this rule:

- Grant EXECUTE on the three functions only to the role `PYIDA_AE_USERS`.
- Never grant EXECUTE to `PUBLIC`.
- Never grant EXECUTE to a user directly.

A DBA creates the role and adds a user on purpose. Run this as an admin in the
`nzpyida` database. Use the exact signature of each function in the `GRANT`.

```sql
CREATE GROUP PYIDA_AE_USERS;
GRANT EXECUTE ON py_udtf_any(<signature>) TO PYIDA_AE_USERS;
GRANT EXECUTE ON py_udtf_host(<signature>) TO PYIDA_AE_USERS;
GRANT EXECUTE ON py_udtf_install(<signature>) TO PYIDA_AE_USERS;
-- add one named user (root-level access: do this on purpose)
ALTER GROUP PYIDA_AE_USERS ADD USER some_user;
-- remove a user
ALTER GROUP PYIDA_AE_USERS DROP USER some_user;
```

## Authentication

- **Password.** `"user"` and `"password"` in the dict, or `uid` and `pwd`.
- **Kerberos.** Get a ticket with `kinit`, then give `"kerberos": True` and
  no password. The host must be the appliance host name as it is in its
  keytab. Kerberos runs on Linux and macOS through the system GSSAPI
  library. There is no Windows single sign-on (SSPI): on Windows, use a
  password.


## Session settings

The `session` key gives NPS session settings, for example
`"session": {"time_zone": "Europe/Warsaw", "query_timeout": 600}`. The
session files and the environment variables of the driver also apply. The
list is in the
[smartwire documentation](https://github.com/smart-associates/smartwire/blob/main/docs/session-settings.md).


## Errors and transactions

A failed connection raises `IdaDataBaseError`. A server error from the
driver keeps its `smartwire` class and `sqlstate`. Each `IdaDataBase` keeps
its own `autocommit` mode (default `True`). With `autocommit=False`, call
`idadb.commit()` or `idadb.rollback()`.


## Cancel and timeouts

Give a statement time limit with the `query_timeout` session setting
(seconds). The driver raises `QueryTimeoutError` when a statement runs
longer. `timeout` in the dict is the socket timeout in seconds.


## Links

- PyPI: [smartwire-pyida](https://pypi.org/project/smartwire-pyida/)
- Driver: [`../smartwire-python`](../smartwire-python/README.md)
- Issues: [github.com/smart-associates/smartwire/issues](https://github.com/smart-associates/smartwire/issues)

## API reference

Everything below is read from `driver-src/smartwire_pyida` on `main`. The import name is `smartwire_pyida`. The package exports `IdaDataBase`, `IdaDataFrame`, `IdaSeries`, `IdaGeoDataFrame`, `IdaGeoSeries`, `concat` and `merge`, plus the sub-packages `analytics`, `ae` and `feature_selection`. Signatures and one-line purposes are taken from the source and its docstrings. The class and function names are IBM nzpyida's: the docstrings of upstream (which still name `ibmdbpy` or Db2 in places) apply. See "Changes from IBM nzpyida" for what this fork changes.

### Connect: `IdaDataBase`

`IdaDataBase(dsn, uid='', pwd='', autocommit=True, verbose=False)` opens a connection. `dsn` selects the connection type:

| `dsn` | Type | Notes |
|---|---|---|
| a `dict` | `smartwire` (default path) | Keys are the parameters of `smartwire.connect()` (see the API reference of [`smartwire`](../smartwire-python/README.md#api-reference)), plus `ssl_verify` and `ssl_root_cert`. `host` and `database` default to `''`, `securityLevel` to `0`, and `port` to `5480` when it is missing or 0 or less. `user` and `password` may be given in the dict or as `uid` and `pwd` (not both). A key that `smartwire.connect()` does not accept raises `IdaDataBaseError`. See "TLS and file confinement with the connection dict". |
| `'jdbc:smartwire:...'` | JDBC | Uses the smartwire JDBC jar. `autocommit=False` raises `IdaDataBaseError`. |
| `'jdbc:netezza:...'` | JDBC | IBM `nzjdbc3.jar`. `autocommit=False` adds `;autocommit=false` to the URL. |
| `'jdbc:db2:...'` | JDBC | Db2. Any other `jdbc:` prefix raises `IdaDataBaseError`. |
| any other `str` | ODBC | A DSN name. Needs `pyodbc` (the extra `odbc`). |

`dsn`, `uid` and `pwd` must be `str` for a non-dict `dsn`; otherwise `TypeError`. `autocommit` is kept for the life of the instance and for `reconnect()`. `verbose=True` prints each SQL request. A failed connection raises `IdaDataBaseError`.

```python
from smartwire_pyida import IdaDataBase, IdaDataFrame

idadb = IdaDataBase({"host": "nps.example.com", "database": "SALES",
                     "user": "u", "password": "p", "securityLevel": 2})
idadf = IdaDataFrame(idadb, "SALES_FACT")
print(idadf.head())
idadb.close()
```

| Member | Purpose |
|---|---|
| **class `IdaDataBase(dsn, uid='', pwd='', autocommit=True, verbose=False)`** | An IdaDataBase instance represents a reference to a remote Netezza Warehouse database. Raises `ImportError`, `IdaDataBaseError`. |
| `.current_schema` (property) | Get the current user schema name as a string. |
| `.show_tables(show_all=False)` | Show tables and views that are available in self. |
| `.show_models()` | Show models that are available in the database. |
| `.exists_table_or_view(objectname)` | Check if a table or view exists in self. Raises `TypeError`. |
| `.exists_table(tablename)` | Check if a table exists in self. Raises `TypeError`. |
| `.exists_view(viewname)` | Check if a view exists in self. Raises `TypeError`. |
| `.exists_model(modelname)` | Check if a model exists in self. Raises `TypeError`. |
| `.is_table_or_view(objectname)` | Check if an object is a table or a view in self. Raises `ValueError`. |
| `.is_table(tablename)` | Check if an object is a table in self. Raises `ValueError`. |
| `.is_view(viewname)` | Check if an object is a view in self. Raises `ValueError`. |
| `.is_model(modelname)` | Check if an object is a model in self. Raises `ValueError`. |
| `.ida_query(query, silent=False, first_row_only=False, autocommit=False)` | Prepare, execute and format the result of a query in a dataframe or in a Tuple. |
| `.ida_scalar_query(query, silent=False, autocommit=False)` | Prepare and execute a query and return only the first element as a string. |
| `.as_idadataframe(dataframe, tablename=None, clear_existing=False, primary_key=None, indexer=None)` | Upload a dataframe and return its corresponding IdaDataFrame. Raises `TypeError`, `NameError`, `PrimaryKeyError`. |
| `.drop_table(tablename)` | Drop a table in the database. Raises `ValueError`, `TypeError`. |
| `.drop_view(viewname)` | Drop a view in the database. Raises `ValueError`, `TypeError`. |
| `.drop_model(modelname)` | Drop a model in the database. Raises `ValueError`, `TypeError`. |
| `.rename(idadf, newname)` | Rename a table referenced by an IdaDataFrame in Db2 Warehouse. Raises `ValueError`, `TypeError`, `NameError`. |
| `.add_column(idadf, column=None, colname=None, ncat=10)` | Add physically a column to the dataset. |
| `.add_column_id(idadf, column_id='ID', destructive=False)` | Add an ID column to an IdaDataFrame. Raises `TypeError`, `ValueError`. |
| `.delete_column(idadf, column_name, destructive=False)` | Delete a column in an idaDataFrame. Raises `TypeError`, `ValueError`. |
| `.append(idadf, df, maxnrow=None)` | Append rows of a DataFrame to an IdaDataFrame. Raises `TypeError`, `ValueErrpr`. |
| `.commit()` | Commit operations in the database. |
| `.rollback()` | Rollback operations in the database. |
| `.close()` | Close the IdaDataBase connection. |
| `.reconnect()` | Try to reopen the connection. |
| `.to_def_case(text)` | Converts the given object to the default case on this database. |

`utils.set_autocommit()` has no effect on an `IdaDataBase`: pass `autocommit=` to the constructor.

### Data frames and series

`IdaDataFrame(idadb, tablename, indexer=None)` is a reference to a table or view: it holds no data until you ask for it. `IdaSeries` is one column. `IdaGeoDataFrame` and `IdaGeoSeries` add the ST_GEOMETRY methods.

```python
idadf = IdaDataFrame(idadb, "IRIS")
idadf["sepal_length"].mean()
idadf[idadf["species"] == "setosa"].head()
```

#### `IdaDataFrame` (`smartwire_pyida.frame`)

| Signature | Purpose |
|---|---|
| **class `IdaDataFrame(idadb, tablename, indexer=None)`** | An IdaDataFrame object is a reference to a table in a remote Db2 Warehouse database. |
| `.internal_state` (property) | InternalState instances manage the state of an IdaDataFrame instance and allow several non-destructive data manipulation methods, such as the selection, projection,... |
| `.name` (property) | No description in the source. |
| `.indexer` (property) | The indexer attribute refers to the name of a column that should be used to index the table. |
| `.type` (property) | Type of self: 'Table', 'View'  or 'Unknown'. |
| `.dtypes` (property) | Data type in database for each column in self. |
| `.index` (property) | Index containing the row names in self. |
| `.get_columns` (property) | No description in the source. |
| `.columns` (property) | Index containing the column names in self. |
| `.org_columns_names` (property) | No description in the source. |
| `.axes` (property) | List containing IdaDataFrame.columns and IdaDataFrame.index attributes. |
| `.shape` (property) | Tuple containing number of rows and number of columns. |
| `.empty` (property) | Boolean that is True if the table is empty (no rows). |
| `.exists()` | Convenience function delegated from IdaDataBase. |
| `.is_view()` | Convenience function delegated from IdaDataBase. |
| `.is_table()` | Convenience function delegated from IdaDataBase. |
| `.get_primary_key()` | Get the name of the primary key of self, if there is one. |
| `.ida_query(query, silent=False, first_row_only=False, autocommit=False)` | Convenience function delegated from IdaDataBase. |
| `.ida_scalar_query(query, silent=False, autocommit=False)` | Convenience function delegated from IdaDataBase. |
| `.print()` | No description in the source. |
| `.head(nrow=5, sort=True)` | Print the n first rows of the instance, n is set to 5 by default. |
| `.tail(nrow=5, sort=True)` | Print the n last rows of the instance, n is set to 5 by default. |
| `.pivot_table(values=None, columns=None, max_entries=1000, sort=None, factor_threshold=20, interactive=False, aggfunc='count')` | Compute an aggregation function over all rows of each column that is specified as a value on the dataset. |
| `.groupby(by)` | Creates the groupby object |
| `.join(other, on: str=None, how: str='left', lsuffix: str='_x', rsuffix: str='_y')` | Implement pandas-like interface to join tables |
| `.merge(right, how: str='inner', on=None, left_on=None, right_on=None, left_index: bool=False, right_index: bool=False, suffixes: List[str]=['_x', '_y'], indicator: bool=False)` | Implement pandas-like interface to merge IdaDataFrames |
| `.sort(columns=None, axis=0, ascending=True, inplace=False)` | Sort the IdaDataFrame row wise or column wise. Raises `ValueError`. |
| `.levels(columns=None)` | Return the numbers of distinct values |
| `.count_groupby(columns=None, count_only=False, having=None)` | Count the occurence of the values of a column or group of columns |
| `.mean_freq_of_instance(columns=None)` | Return the average occurence of the values of a column or group of columns |
| `.unique(column)` | Return the unique values of a column |
| `.info(buf=None)` | Some information about current IdaDataFrame. |
| `.describe(percentiles=[0.25, 0.5, 0.75])` | A basic statistical summary about current IdaDataFrame. |
| `.summary()` | A basic statistical summary about current IdaDataFrame. |
| `.cov()` | Compute the covariance matrix, composed of covariance coefficients between all pairs of columns in self. |
| `.corr(method='pearson', features=None, ignore_indexer=True)` | Compute the correlation matrix, composed of correlation coefficients between all pairs of columns in self. |
| `.train_test_split(train_table, test_table, id, fraction, seed)` | Split the table into train and test sets |
| `.corrwith(other)` | Compute the correlation matrix, composed of correlation coefficients between the columns of self and the columns of another IdaDataFrame. |
| `.mode()` | Compute the most common value for each non numeric column self. |
| `.quantile(q=0.5)` | Compute row wise quantiles for each numeric column. |
| `.mad()` | Compute the mean absolute distance for all numeric columns of self. |
| `.min()` | Compute the minimum value for all numerics column of self. |
| `.max()` | Compute the maximum value over for all numeric columns of self. |
| `.count()` | Compute the count of non-missing values for all columns of self. |
| `.count_distinct()` | Compute the count of distinct values for all numeric columns of self. |
| `.std()` | Compute the standard deviation for all numeric columns of self. |
| `.within_class_var(target, features=None, ignore_indexer=True)` | No description in the source. |
| `.within_class_std(target, features=None, ignore_indexer=True)` | No description in the source. |
| `.var()` | Compute the variance for all numeric columns of self. |
| `.mean()` | Compute the mean for each numeric columns of self. |
| `.mean_groupby(groupby, features=None)` | No description in the source. |
| `.sum()` | Compute the sum of values for all numeric columns of self. |
| `.median()` | Compute the median for all numeric columns of self. |
| `.rank()` | Compute the rank over all entries for all columns of self. |
| `.save_as(tablename, clear_existing=False)` | Save self as a table name in the remote database with the name tablename. |
| `.as_dataframe()` | Download and return an in-memory representation of the dataset as a Pandas DataFrame. |
| `.commit()` | Commit operations in the database. |
| `.rollback()` | Rollback operations in the database. |
| `.delete_na(columns, logic='any', inplace=False)` | Filter rows containing NULL values. |

#### `IdaSeries` (`smartwire_pyida.series`)

| Signature | Purpose |
|---|---|
| **class `IdaSeries(idadb, tablename, indexer, column)`** (base `smartwire_pyida.IdaDataFrame`) | IdaSeries can be considered as a different version of IdaDataFrame objects that have only one column and can be thus represented as pandas.Series to the user. |
| `.columns` (property) | No description in the source. |
| `.column` (property) | No description in the source. |
| `.org_columns_names` (property) | No description in the source. |
| `.min()` | No description in the source. |
| `.max()` | No description in the source. |

#### `IdaGeoDataFrame` (`smartwire_pyida.geo_frame`)

| Signature | Purpose |
|---|---|
| **class `IdaGeoDataFrame(idadb, tablename, indexer=None, geometry=None)`** (base `IdaDataFrame`) | An IdaGeoDataFrame container inherits from IdaDataFrame. |
| `.geometry` (property) | Returns an IdaGeoSeries with the column whose name is stored in _geometry_colname attribute. Raises `AttributeError`. |
| `.from_IdaDataFrame(cls, idadf, geometry=None)` | Creates an IdaGeoDataFrame from an IdaDataFrame. Raises `TypeError`. |
| `.set_geometry(column_name)` | Receives a column name to set as the "geometry" column of the IdaDataFrame. Raises `KeyError`, `TypeError`. |
| `.equals(ida2)` | Valid types for the column in the calling IdaGeoDataFrame: ST_Geometry or one of its subtypes. |
| `.distance(ida2, unit=None)` | Valid types for the column in the calling IdaGeoDataFrame: ST_Geometry or one of its subtypes. |
| `.crosses(ida2)` | Valid types for the column in the calling IdaGeoDataFrame: ST_Geometry or one of its subtypes. |
| `.intersects(ida2)` | Valid types for the column in the calling IdaGeoDataFrame: ST_Geometry or one of its subtypes. |
| `.overlaps(ida2)` | Valid types for the column in the calling IdaGeoDataFrame: ST_Geometry or one of its subtypes. |
| `.touches(ida2)` | Valid types for the column in the calling IdaGeoDataFrame: ST_Geometry or one of its subtypes. |
| `.disjoint(ida2)` | Valid types for the column in the calling IdaGeoDataFrame: ST_Geometry or one of its subtypes. |
| `.contains(ida2)` | Valid types for the column in the calling IdaGeoDataFrame: ST_Geometry or one of its subtypes. |
| `.within(ida2)` | Valid types for the column in the calling IdaGeoDataFrame: ST_Geometry or one of its subtypes. |
| `.mbr_intersects(ida2)` | This method takes a second IdaGeoDataFrame an an input and checks if the Minimum Bounding rectangles of the geometries from both IdaGeoDataFrames intersect and stores... |
| `.difference(ida2)` | This method takes a second IdaGeoDataFrame an an input and returns the difference of the geometries from both IdaGeoDataFrames as a new geometry stored in the RESULT... |
| `.intersection(ida2)` | This method takes a second IdaGeoDataFrame an an input and returns the intersection of the geometries from both IdaGeoDataFrames as a new geometry stored in the... |
| `.union(ida2)` | This method takes a second IdaGeoDataFrame an an input and returns the union of the geometries from both IdaGeoDataFrames as a new geometry stored in the RESULT... |

#### `IdaGeoSeries` (`smartwire_pyida.geo_series`)

| Signature | Purpose |
|---|---|
| **class `IdaGeoSeries(idadb, tablename, indexer, column)`** (base `smartwire_pyida.IdaSeries`) | An IdaSeries whose column must have geometry type. |
| `.from_IdaSeries(cls, idaseries)` | Creates an IdaGeoSeries from an IdaSeries, ensuring that the column of the given IdaSeries has geometry type. |
| `.min()` | No description in the source. |
| `.max()` | No description in the source. |
| `.buffer(distance, unit=None)` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry or one of its subtypes. |
| `.centroid()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry or one of its subtypes. |
| `.convex_hull()` | The convex hull of a shape, also called convex envelope or convex closure, is the smallest convex set that contains it. |
| `.boundary()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry or one of its subtypes. |
| `.envelope()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry. |
| `.exterior_ring()` | Valid types for the column in the calling IdaGeoSeries: ST_Polygon. |
| `.mbr()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry or one of its subtypes. |
| `.end_point()` | Valid types for the column in the calling IdaGeoSeries: ST_LINESTRING. |
| `.start_point()` | Valid types for the column in the calling IdaGeoSeries: ST_LINESTRING. |
| `.srid()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry or one of its subtypes. |
| `.geometry_type()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry. |
| `.area(unit=None)` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry or one of its subtypes. |
| `.dimension()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry. |
| `.length(unit=None)` | Valid types for the column in the calling IdaGeoSeries: ST_LINESTRING, ST_MULTILINESTRING. |
| `.perimeter(unit=None)` | Valid types for the column in the calling IdaGeoSeries: ST_POLYGON, ST_MULTIPOLYGON. |
| `.num_geometries()` | Valid types for the column in the calling IdaGeoSeries: ST_MULTIPOINT, ST_MULTIPOLYGON, ST_MULTILINESTRING. |
| `.num_interior_ring()` | Valid types for the column in the calling IdaGeoSeries: ST_POLYGON. |
| `.num_points()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry or one of its subtypes. |
| `.coord_dim()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry or one of its subtypes. |
| `.is_3d()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry or one of its subtypes. |
| `.is_measured()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry or one of its subtypes. |
| `.max_m()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry or one of its subtypes. |
| `.max_x()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry or one of its subtypes. |
| `.max_y()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry or one of its subtypes. |
| `.max_z()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry or one of its subtypes. |
| `.min_m()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry or one of its subtypes. |
| `.min_x()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry or one of its subtypes. |
| `.min_y()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry or one of its subtypes. |
| `.min_z()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry or one of its subtypes. |
| `.m()` | Valid types for the column in the calling IdaGeoSeries: ST_POINT. |
| `.x()` | Valid types for the column in the calling IdaGeoSeries: ST_POINT. |
| `.y()` | Valid types for the column in the calling IdaGeoSeries: ST_POINT. |
| `.z()` | Valid types for the column in the calling IdaGeoSeries: ST_POINT. |
| `.is_closed()` | Valid types for the column in the calling IdaGeoSeries: ST_LINESTRING, ST_MULTILINESTRING. |
| `.is_empty()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry or one of its subtypes. |
| `.is_simple()` | Valid types for the column in the calling IdaGeoSeries: ST_Geometry or one of its subtypes. |

#### Joins (`smartwire_pyida.join_tables`)

| Signature | Purpose |
|---|---|
| `concat(objs: List[IdaDataFrame], axis: int=0, join: str='outer', keys: List[str]=None)` | Implement pandas-like interface to concateate IdaDataFrames |
| `merge(left: IdaDataFrame, right: IdaDataFrame, how: str='inner', on=None, left_on=None, right_on=None, left_index: bool=False, right_index: bool=False, suffixes: List[str]=['_x', '_y'], indicator: bool=False)` | Implement pandas-like interface to merge IdaDataFrames |

#### Group by (`smartwire_pyida.groupby`)

| Signature | Purpose |
|---|---|
| **class `IdaDataFrameGroupBy(in_df, columns_to_aggregate, by_column)`** | Class representing groupby object, that is object created from IdaDataFrame. |
| `.count()` | Aggregates all columns with COUNT method. |
| `.sum()` | Aggregates all columns with SUM method. |
| `.min()` | Aggregates all columns with MIN method. |
| `.max()` | Aggregates all columns with MAX method. |
| `.mean()` | Aggregates all columns with AVG method. |

#### Statistics (`smartwire_pyida.statistics`)

These functions sit behind the matching `IdaDataFrame` and `IdaSeries` methods.

| Signature | Purpose |
|---|---|
| `pivot_table(idadf, values=None, columns=None, max_entries=1000, sort=None, factor_threshold=None, interactive=False, aggfunc='count')` | See IdaDataFrame.pivot_table |
| `summary(idadf)` | No description in the source. |
| `describe(idadf, percentiles=[0.25, 0.5, 0.75])` | See IdaDataFrame.describe |
| `quantile(idadf, q=0.5)` | See IdaDataFrame.quantile |
| `cov(idadf, other=None)` | No description in the source. |
| `cov_old(idadf, other=None)` | See IdaDataFrame.cov |
| `corr(idadf)` | No description in the source. |
| `train_test_split(idadf, train_table, test_table, id, fraction, seed)` | No description in the source. |
| `corr_old(idadf, features=None, ignore_indexer=True)` | See IdaDataFrame.corr |
| `mad(idadf)` | See IdaDataFrame.mad |
| `ida_min(idadf)` | See idadataFrame.min |
| `ida_max(idadf)` | See idadataFrame.max |
| `count(idadf)` | See IdaDataFrame.count |
| `count_distinct(idadf)` | See IdaDataFrame.count_distinct |
| `std(idadf)` | See IdaDataFrame.std |
| `var(idadf)` | See IdaDataFrame.var |
| `mean(idadf)` | See IdaDataFrame.mean |
| `ida_sum(idadf)` | See IdaDataFrame.sum |
| `median(idadf)` | See IdaDataFrame.median |

#### Aggregation, filtering, indexing, SQL and internal state

| Signature | Purpose |
|---|---|
| `aggregate_idadf(idadf, method, other, swap=False)` | Modify internal state variables to represent the aggregation of columns of an IdaDataFrame or IdaSeries in ibmdbpy. Raises `ValueError`, `TypeError`. |

| Signature | Purpose |
|---|---|
| **class `FilterQuery(columns, tablename, method, value)`** | FilterQueries are used to represent the filtering of an IdaDataFrame in ibmdbpy. Raises `IdaDataBaseError`. |
| `.query` (property) | Return an SQL query like "SELECT * FROM %s WHERE <WHERESTR>", where <WHERESTR> is the value of the attribute "wherestr". |

| Signature | Purpose |
|---|---|
| **class `Loc(idadf)`** | The Loc class is used to select and project IdaDataFrames. |

| Signature | Purpose |
|---|---|
| `ida_query(idadb, query, silent=False, first_row_only=False, autocommit=False)` | See IdaDataBase.ida_query |
| `ida_scalar_query(idadb, query, silent=False, autocommit=False)` | See IdaDataBase.ida_scalar_query |

| Signature | Purpose |
|---|---|
| `idadf_state(function=None, force=False)` | View management for IdaDataFrame. |
| **class `InternalState(idadf)`** | Records and maintains an internal state of an IdaDataFrame. |
| `.columndict` (property) | Returns an ordered dictionnary that contains available columns as keys and their "real" expression as values, exactly in the way they should appear in modified SQL... |
| `.views` (property) | Returns the set of all views, including the cumulating view. |
| `.current_state` (property) | If some temporary view have been created, i.e. |
| `.update(filter_query=None)` | Update _views and/or _cumulative with an SQL select expression that corresponds to the lastest modification of the internal state. |
| `.get_state()` | Returns the sql query corresponding to the current state of the IdaDataFrame. |
| `.get_columns()` | Returns a string containing selected columns in the current state. |
| `.get_order()` | Returns the "Order by" clause of a corresponding SQL query, according to the value of the attribute order. |
| `.is_default()` | Checks if the InternalState object corresponds to the default values. |
| `.set_order(order, ascending)` | Changes order in the internal state of the IdaDataframe. |
| `.reset_order()` | Resets the state to original order. |
| `.stop_cumulating_columns()` | Management of views to ensure that some specific operations such as Filter, order, selection are registred in the list of views so that the real order of operation is... |

### Exceptions (`smartwire_pyida.exceptions`)

| Signature | Purpose |
|---|---|
| **class `Error(message)`** (base `Exception`) | This is the base class of all other exceptions thrown by ibmdbpy. |
| **class `IdaDataBaseError()`** (base `Error`) | This exception is raised when an error occurs while you manipulate the IdaDataBase interface. |
| **class `IdaDataFrameError()`** (base `Error`) | This exception is raised when an error occurs while you manipulate the IdaDataFrame interface. |
| **class `PrimaryKeyError()`** (base `Error`) | This exception is raised when an error occurs because of a missing or eroneous primary key column. |
| **class `IdaKMeansError()`** (base `Error`) | This exception is raised when an error related to the ibmdbpy KMeans clustering occurs. |
| **class `IdaAssociationRulesError()`** (base `Error`) | This exception is raised when an error related to ibmdbpy Association Rules occurs. |
| **class `IdaNaiveBayesError()`** (base `Error`) | This exception is raised when an error related to ibmdbpy Naive Bayes occurs. |
| **class `IdaGeoDataFrameError()`** (base `Error`) | This exception is raised when an error occurs while you manipulate the IdaDataFrame |

`IdaDataBase` raises `IdaDataBaseError` for connection, DDL and SQL failures. `ida_query()` raises `ValueError` for empty, blank or comment-only SQL and `TypeError` for a query that is not a `str`.

### Utilities (`smartwire_pyida.utils`)

| Signature | Purpose |
|---|---|
| `quote_identifier(name)` | Return name as a delimited SQL identifier: in double quotes, with each double quote inside it doubled. Raises `ValueError`. |
| `quote_names(names)` | Return the names, each one a delimited identifier, separated by ", ". |
| `inza_value(key, value, quoted=False)` | GH #60, #70: the one check for a value that goes into an INZA parameter string ("key=value,key=value"). |
| `inza_list_item(key, value, separator=';')` | GH #60, #70: check one entry of an INZA list parameter (A;B). |
| `quote_string(text)` | Return text as an SQL string literal: in single quotes, with each single quote inside it doubled. Raises `ValueError`. |
| `sql_literal(value, smallint=False)` | Return the SQL literal for one value. Raises `ValueError`. |
| `set_verbose(is_verbose)` | Set the environment variable “VERBOSE” to ‘TRUE’ or ‘FALSE’. |
| `set_autocommit(is_autocommit)` | Set the environment variable “AUTOCOMMIT” to ‘True’ or ‘False’. |
| `timed(function)` | Measure the elapsed time of custom functions of the package. |
| `query_yes_no(question, default=None)` | Ask a yes/no question via raw_input() and return its answer. |
| `chunklist(l, n)` | Yield successive n-sized chunks from l. |
| `silent(function)` | Decorate that silent the function it decorates, i.e SQL queries will not be printed. |
| `to_nK(dataframe, nKrow)` | Create a version of the dataframe that has n Krows. |
| `extend_dataset(df, n)` | Extend a dataframe horizontaly by duplicating its columns n times |
| `check_tablename(tablename, default_upper=True)` | This function converts the string to the given case. |
| `check_viewname(viewname, default_upper=True)` | Convenience function for checking view names, which have the same prerequisites as table names. |
| `check_modelname(modelname, default_upper=True)` | Convenience function for checking model names, which have the same prerequisites as table names. |

### In-database analytics (`smartwire_pyida.analytics`)

The classes wrap the INZA analytic procedures. Each model class takes `(idadb, model_name)`, trains with `fit()`, and scores with `predict()` and `score()`. INZA must be installed on the appliance.

```python
from smartwire_pyida.analytics import KMeans
km = KMeans(idadb, "KM_IRIS")
km.fit(idadf, id_column="ID", k=3)
```

#### Models and helpers (`analytics.model_manager`)

| Signature | Purpose |
|---|---|
| **class `ModelManager(idadb: IdaDataBase)`** | Manages in-database models. |
| `.list_models()` | Retrieve existing models (in the current database) and returns result as a data frame. |
| `.model_exists(name: str)` | Checks if a model with the given name exists. |
| `.drop_model(name: str)` | Drops the model with the given name. |
| `.copy_model(name: str, copy_name: str)` | Duplicates the given analytics model to a new model with the given new name. |
| `.alter_model(model: str, name: str=None, owner: str=None, description: str=None, copyright: str=None, app_name: str=None, app_version: str=None, category: str=None)` | Alters the properties of the given model |
| `.grant_model(model: str, privilege: str, user: List[str]=None, group: List[str]=None, grant_option: bool=False)` | Grants one or more privileges on an analytics model to users and/or groups |
| `.revoke_model(model: str, privilege: List[str], user: List[str]=None, group: List[str]=None)` | Revokes one or more privileges on an analytics model from users and/or groups |
| `.list_privileges(user: str=None, grant: bool=False)` | Lists the effective privileges of a selected or all users on all models for which you have the LIST privilege |

#### Auto delete context (`analytics.auto_delete_context`)

| Signature | Purpose |
|---|---|
| **class `AutoDeleteContext(idadb: IdaDataBase)`** | Context manager to lazy removal of temporary tables associated to data frames. |
| `.current()` | Returns an instance of AutoDeleteContext assigned to the current thread or None if nothing is assigned. |
| `.add_table_to_delete(table_name: str)` | Register a table to be deleted when this context exits. |

#### Analytics utilities (`analytics.utils`)

| Signature | Purpose |
|---|---|
| `map_to_props(data: Dict[str, Any])` | Maps the given dictionary of attributes into coma separated list of key/value pairs. |
| `materialize_df(df: IdaDataFrame)` | Creates a view associated to the given data frame in the database. |
| `make_temp_table_name(prefix: str='DATA_FRAME_')` | Generate temp table name. |
| `get_auto_delete_context(out_table_attr_name: str)` | Returns an auto delete context manager assigned to the current thread. Raises `RuntimeError`. |
| `call_proc_df_in_out(proc: str, in_df: IdaDataFrame, params: dict, out_table: str=None, copy_indexer=False)` | Generic function for data processing. |
| `out_str_to_df(out_str: str)` | No description in the source. |
| `q(txt)` | Quotes the given object. |

#### Predictive modelling base (`analytics.predictive.predictive_modeling`)

| Signature | Purpose |
|---|---|
| **class `PredictiveModeling(idadb: IdaDataBase, model_name: str)`** | Generic class for predictive modeling algorithms. |
| `.describe()` | Returns model description. |

#### Classification (`analytics.predictive.classification`)

| Signature | Purpose |
|---|---|
| **class `Classification(idadb: IdaDataBase, model_name: str)`** (base `PredictiveModeling`) | Base class for classification algorithms. |
| `.predict(in_df: IdaDataFrame, out_table: str=None, id_column: str=None)` | Makes predictions based on this model. |
| `.score(in_df: IdaDataFrame, target_column: str, id_column: str=None)` | Scores the model. |
| `.conf_matrix(in_df: IdaDataFrame, target_column: str, id_column: str=None, out_matrix_table: str=None)` | Makes a predition for a test data set given by the user and returns a confusion matrix, together with other stats (ACC and WACC). |
| `.cross_validation(in_df: IdaDataFrame, target_column: str, id_column: str=None, out_table: str=None, folds: int=10, rand_seed: float=None)` | Performs a cross validation on <in_df> data for given model. |

#### Decision trees (`analytics.predictive.decision_trees`)

| Signature | Purpose |
|---|---|
| **class `DecisionTreeClassifier(idadb: IdaDataBase, model_name: str)`** (base `Classification`) | Decision tree based classifier. |
| `.fit(in_df: IdaDataFrame, target_column: str, id_column: str=None, in_columns: List[str]=None, col_def_type: str=None, col_def_role: str=None, col_properties_table: str=None, weights: str=None, eval_measure: str=None, min_improve: float=0.02, min_split: int=50, max_depth: int=10, val_table: str=None, val_weights: str=None, qmeasure: str=None, statistics: str=None)` | Grows the decision tree and stores its model in the database. |
| `.predict(in_df: IdaDataFrame, out_table: str=None, id_column: str=None, prob: bool=False, out_table_prob: str=None)` | Makes predictions based on this model. |

#### Regression trees (`analytics.predictive.regression_trees`)

| Signature | Purpose |
|---|---|
| **class `DecisionTreeRegressor(idadb: IdaDataBase, model_name: str)`** (base `Regression`) | Decision tree based regressor |
| `.fit(in_df: IdaDataFrame, target_column: str, id_column: str=None, in_columns: List[str]=None, col_def_type: str=None, col_def_role: str=None, col_properties_table: str=None, eval_measure: str=None, min_improve: float=0.1, min_split: int=50, max_depth: int=10, val_table: str=None, qmeasure: str=None, statistics: str=None)` | This function creates a regression tree model based on provided data and store it in a database. |
| `.predict(in_df: IdaDataFrame, out_table: str=None, id_column: str=None, variance: bool=False)` | Makes predictions based on this model. |

#### Regression (`analytics.predictive.regression`)

| Signature | Purpose |
|---|---|
| **class `Regression(idadb: IdaDataBase, model_name: str)`** (base `PredictiveModeling`) | Base class for regression algorithms. |
| `.predict(in_df: IdaDataFrame, out_table: str=None, id_column: str=None)` | Makes predictions based on this model. |
| `.score(in_df: IdaDataFrame, target_column: str, id_column: str=None)` | Scores the model. |
| `.score_all(in_df: IdaDataFrame, target_column: str, id_column: str=None)` | Scores the model using MSE, MAE, RSE and RAE. |

#### Linear regression (`analytics.predictive.linear_regression`)

| Signature | Purpose |
|---|---|
| **class `LinearRegression(idadb: IdaDataBase, model_name: str)`** (base `Regression`) | Linear regression predictive model. |
| `.fit(in_df: IdaDataFrame, target_column: str, id_column: str=None, in_columns: List[str]=None, nominal_colums: str=None, col_def_type: str=None, col_def_role: str=None, col_properties_table: str=None, use_svd_solver: bool=False, intercept: bool=True, calculate_diagnostics: bool=False)` | Creates a linear regression model based on provided data and store it in a database. |

#### Generalised linear models (`analytics.predictive.glm`)

| Signature | Purpose |
|---|---|
| **class `GLM(idadb: IdaDataBase, model_name: str)`** (base `Regression`) | General Linear Regression model |
| `.fit(in_df: IdaDataFrame, target_column: str, id_column: str=None, in_columns: List[str]=None, intercept: bool=True, interaction: str='', family_param: float=-1, link: str='logit', link_param: float=1, max_iter: int=20, epsilon: float=0.001, tolerance: float=1e-07, method: str='irls', trials: str='', debug: bool=False, col_def_type: str=None, col_def_role: str=None, col_properties_table: str=None)` | in_df : IdaDataFrame the input data frame |
| `.predict(in_df: IdaDataFrame, out_table: str=None, id_column: str=None, debug: bool=False)` | in_df : IdaDataFrame the input data frame |
| **class `BernoulliRegressor(idadb: IdaDataBase, model_name: str)`** (base `GLM`) | No description in the source. |
| **class `BinomialRegressor(idadb: IdaDataBase, model_name: str)`** (base `GLM`) | No description in the source. |
| **class `PoissonRegressor(idadb: IdaDataBase, model_name: str)`** (base `GLM`) | No description in the source. |
| **class `NegativeBinomialRegressor(idadb: IdaDataBase, model_name: str)`** (base `GLM`) | No description in the source. |
| **class `GaussianRegressor(idadb: IdaDataBase, model_name: str)`** (base `GLM`) | No description in the source. |
| **class `WaldRegressor(idadb: IdaDataBase, model_name: str)`** (base `GLM`) | No description in the source. |
| **class `GammaRegressor(idadb: IdaDataBase, model_name: str)`** (base `GLM`) | No description in the source. |

#### Naive Bayes (`analytics.predictive.naive_bayes`)

| Signature | Purpose |
|---|---|
| **class `NaiveBayesClassifier(idadb: IdaDataBase, model_name: str)`** (base `Classification`) | Naive Bayes classifier |
| `.fit(in_df: IdaDataFrame, target_column: str, id_column: str=None, in_columns: List[str]=None, col_def_type: str=None, col_def_role: str=None, col_properties_table: str=None, disc: str=None, bins: int=10)` | Builds a Naive Bayes model. |
| `.predict(in_df: IdaDataFrame, out_table: str=None, id_column: str=None, out_table_prob: str=None, mestimation: str=None)` | Makes predictions based on this model. |

#### Bayesian networks (`analytics.predictive.bayesian_networks`)

| Signature | Purpose |
|---|---|
| **class `TreeBayesNetwork(idadb: IdaDataBase, model_name: str)`** (base `Regression`) | No description in the source. |
| `.fit(in_df: IdaDataFrame, in_columns: List[str]=None, base_index: int=777, sample_size: int=None, talk: str=None, size_warning: str=None, edge_lab_sort: str=None, col_def_type: str=None, col_def_role: str=None, col_properties_table: str=None)` | Builds a tree-like Bayesian Network for continuous variables. |
| `.predict(in_df: IdaDataFrame, target_column: str=None, id_column: str=None, prediction_type: str='best', out_table: str=None)` | Makes predictions based on this model. |
| `.score(in_df: IdaDataFrame, target_column: str=None, id_column: str=None, prediction_type: str='best')` | Scores the model. |
| **class `BinaryTreeBayesNetwork(idadb: IdaDataBase, model_name: str)`** (base `TreeBayesNetwork`) | No description in the source. |
| **class `TreeAgumentedNetwork(idadb: IdaDataBase, model_name: str)`** (base `TreeBayesNetwork`) | No description in the source. |
| `.fit(in_df: IdaDataFrame, in_model: str, class_column: str, edge_lab_sort: str=None)` | Parameters ---------- in_df : IdaDataFrame the input data frame |
| **class `MultiTreeBayesNetwork(idadb: IdaDataBase, model_name: str)`** (base `TreeBayesNetwork`) | No description in the source. |
| `.fit(in_df: IdaDataFrame, class_column: str, in_columns: List[str]=None, base_index: int=None, sample_size: int=None, talk: str=None, edge_lab_sort: str=None, col_def_type: str=None, col_def_role: str=None, col_properties_table: str=None)` | Parameters ---------- in_df : IdaDataFrame the input data frame |
| **class `TreeBayesNetworkBase(idadb: IdaDataBase, model_name: str)`** (base `PredictiveModeling`) | No description in the source. |
| **class `TreeBayesNetwork1G(idadb: IdaDataBase, model_name: str)`** (base `TreeBayesNetworkBase`) | No description in the source. |
| `.grow(in_df: IdaDataFrame, in_columns: List[str]=None, base_index: int=777, sample_size: int=330000, talk: str=None, no_check: str=None, edge_lab_sort: str=None, col_def_type: str=None, col_def_role: str=None, col_properties_table: str=None)` | Parameters ---------- in_df : IdaDataFrame the input data frame |
| **class `TreeBayesNetwork2G(idadb, model_name)`** (base `TreeBayesNetworkBase`) | No description in the source. |
| `.grow(in_df: IdaDataFrame, in_columns: List[str]=None, base_index: int=777, talk: str=None, no_check: str=None, edge_lab_sort: str=None, col_def_type: str=None, col_def_role: str=None, col_properties_table: str=None)` | Builds a tree-like Bayesian Network for continuous variables. |
| **class `TreeBayesNetwork1G2P(idadb, model_name)`** (base `TreeBayesNetworkBase`) | No description in the source. |
| `.grow(in_df: IdaDataFrame, in_columns: List[str]=None, base_index: int=777, talk: str=None, no_check: str=None, edge_lab_sort: str=None, col_def_type: str=None, col_def_role: str=None, col_properties_table: str=None)` | This stored procedure builds a tree-like Bayesian Network for continuous variables. |

#### K-means (`analytics.predictive.kmeans`)

| Signature | Purpose |
|---|---|
| **class `KMeans(idadb: IdaDataBase, model_name: str)`** (base `PredictiveModeling`) | KMeans clustering. |
| `.fit(in_df: IdaDataFrame, id_column: str=None, in_columns: List[str]=None, col_def_type: str=None, col_def_role: str=None, col_properties_table: str=None, out_table: str=None, distance: str='norm_euclidean', k: int=3, max_iter: int=5, rand_seed: int=12345, id_based: bool=False, statistics: str=None, transform: str='L')` | Creates and trains a model for clustering based on provided data and store it in a database. |
| `.predict(in_df: IdaDataFrame, out_table: str=None, id_column: str=None)` | Makes predictions based on this model. |
| `.score(in_df: IdaDataFrame, target_column: str, id_column: str=None)` | Scores the model. |

#### Bisecting k-means (`analytics.predictive.bisecting_kmeans`)

| Signature | Purpose |
|---|---|
| **class `BisectingKMeans(idadb: IdaDataBase, model_name: str)`** (base `PredictiveModeling`) | Divisive Clustering |
| `.fit(in_df: IdaDataFrame, id_column: str=None, target_column: str=None, in_columns: List[str]=None, col_def_type: str=None, col_def_role: str=None, col_properties_table: str=None, out_table: str=None, distance: str='euclidean', max_iter: int=5, min_split: int=5, max_depth: int=3, rand_seed: int=12345)` | Builds a Hierarchical Clustering model using a divisive method (top-down). |
| `.predict(in_df: IdaDataFrame, out_table: str=None, id_column: str=None, level: int=-1)` | Makes predictions based on this model. |
| `.score(in_df: IdaDataFrame, target_column: str, id_column: str=None, level: int=-1)` | Scores the model. |

#### Two-step clustering (`analytics.predictive.two_step_clustering`)

| Signature | Purpose |
|---|---|
| **class `TwoStepClustering(idadb: IdaDataBase, model_name: str)`** (base `PredictiveModeling`) | Divisive Clustering |
| `.fit(in_df: IdaDataFrame, id_column: str=None, target_column: str=None, in_columns: List[str]=None, col_def_type: str=None, col_def_role: str=None, col_properties_table: str=None, out_table: str=None, k: int=0, max_k: int=20, bins: int=10, statistics: str=None, rand_seed: int=12345, distance: str='loglikelihood', distance_threshold: float=None, distance_threshold_factor: float=2.0, epsilon: float=0.0, node_capacity: int=6, leaf_capacity: int=8, max_leaves: int=1000, outlier_fraction: float=0.0)` | Builds a TwoStep Clustering model that first distributes the input data into a hierarchical tree structure according to the distance between the data records, then... |
| `.predict(in_df: IdaDataFrame, out_table: str=None, id_column: str=None)` | Makes predictions based on this model. |
| `.score(in_df: IdaDataFrame, target_column: str, id_column: str=None)` | Scores the model. |

#### K nearest neighbours (`analytics.predictive.knn`)

| Signature | Purpose |
|---|---|
| **class `KNeighborsClassifier(idadb: IdaDataBase, model_name: str)`** (base `Classification`) | K-neighbors based classifier. |
| `.fit(in_df: IdaDataFrame, target_column: str, id_column: str=None, in_columns: List[str]=None, col_def_type: str=None, col_def_role: str=None, col_properties_table: str=None)` | Builds a K-Nearest Neighbors Classification or Regression model. |
| `.predict(in_df: IdaDataFrame, out_table: str=None, id_column: str=None, distance: str='euclidean', k: int=3, stand: bool=True, fast: bool=True, weights: str=None)` | Applies a K-Nearest Neighbors model to generate classification or regression predictions for a data frame. |
| `.score(in_df: IdaDataFrame, target_column: str, id_column: str=None, distance: str='euclidean', k: int=3, stand: bool=True, fast: bool=True, weights: str=None)` | Scores the model and returns classification error ratio. |
| `.conf_matrix(in_df: IdaDataFrame, target_column: str, id_column: str=None, out_matrix_table: str=None, distance: str='euclidean', k: int=3, stand: bool=True, fast: bool=True, weights: str=None)` | Makes a predition for a test data set given by the user and returns a confusion matrix, together with other stats (ACC and WACC). |

#### Association rules (`analytics.predictive.association_rules`)

| Signature | Purpose |
|---|---|
| **class `ARule(idadb: IdaDataBase, model_name: str)`** (base `PredictiveModeling`) | No description in the source. |
| `.fit(in_df: IdaDataFrame, transaction_id_column: str='tid', item_column: str='item', by_column: str=None, level: int=1, max_set_size: int=6, support: float=None, support_type: str='percent', confidence: float=0.5)` | This function builds an Association Rules model. |
| `.predict(in_df: IdaDataFrame, out_table: str=None, transaction_id_column: str='tid', item_column: str='item', by_column: str=None, scoring_type: str='exclusiveRecommend', name_map_column: str=None, item_name_column: str='item', item_name_mapped_column: str='item_name', min_size: int=1, max_size: int=64, min_support: float=0.0, max_support: float=1.0, min_confidence: float=0.0, max_confidence: float=1.0, min_lift: float=None, max_lift: float=None, min_conviction: float=0.0, max_conviction: float=None, min_affinity: float=0.0, max_affinity: float=1.0, min_leverage: float=-0.25, max_leverage: float=1.0)` | Makes predictions based on this model. |

#### Time series (`analytics.predictive.timeseries`)

| Signature | Purpose |
|---|---|
| **class `TimeSeries(idadb: IdaDataBase, model_name: str)`** (base `PredictiveModeling`) | Time Series Model |
| `.fit_predict(in_df: IdaDataFrame, time_column: str, target_column: str, by_column: str=None, out_table: str=None, description_table: str=None, algorithm: str='ExponentialSmoothing', interpolation_method: str='linear', from_time=None, to_time=None, forecast_horizon: str=None, forecast_times: str=None, trend: str=None, seasonality: str=None, period: float=None, unit: str=None, p: int=None, d: int=None, q: int=None, sp: int=None, sd: int=None, sq: int=None, saesonally_adjusted_table: str=None)` | Predicts future values of series of timed numeric values |

#### Distribution (`analytics.exploration.distribution`)

| Signature | Purpose |
|---|---|
| `moments(in_df: IdaDataFrame, in_column: str, by_column: str=None, out_table: str=None)` | Moments are quantities used to describe certain aspects of continuous attribute distributions. |
| `quantile(in_df: IdaDataFrame, in_column: str, quantiles: List[int], out_table: str=None)` | Quantiles constitute a convenient and intuitive description of continuous attribute distribution that allow observation of location, dispersion, and asymmetry. |
| `outliers(in_df: IdaDataFrame, in_column: str, multiplier: float=1.5, out_table: str=None)` | Outliers are the values below the first quartile or above the third quartile by more than the inter-quartile range multiplied by a coefficient of the attribute, which... |
| `unitable(in_df: IdaDataFrame, in_column: str, out_table: str=None)` | A univariate frequency table describes the distribution of a discrete attribute by providing the occurrence count for each unique value. |
| `bitable(in_df: IdaDataFrame, in_column: List[str], freq: bool=False, cum: bool=False, out_table: str=None)` | A bivariate frequency table describes the joint probability distribution of two discrete attributes, by providing the occurrence count for each distinct combination... |
| `histogram(in_df: IdaDataFrame, in_column: str, nbreaks: int=None, right: bool=True, btable: str=None, bcolumn: str=None, density: bool=False, midpoints: bool=False, freq: bool=False, cum: bool=False, out_table: str=None)` | A histogram is a frequency table counterpart for continuous attributes. |

#### Relation identification (`analytics.exploration.relation_identification`)

| Signature | Purpose |
|---|---|
| `corr(in_df: IdaDataFrame, in_column: List[str], by_column: str=None, out_table: str=None)` | This stored procedure calculates the correlation between two numeric input columns, either in the whole input table or within the groups defined in the column... |
| `cov(in_df: IdaDataFrame, in_column: List[str], by_column: str=None, out_table: str=None)` | This function calculates the covariance of two numeric input columns, either in the whole input table or within the groups defined in the column specified by... |
| `covariance_matrix(in_df: IdaDataFrame, in_column: List[str], out_table: str=None, by_column: str=None)` | This function calculates the matrix of covariances between pairs of numeric input columns divided into two sets X and Y, either in the whole input table or within the... |
| `spearman_corr(in_df: IdaDataFrame, in_column: List[str], by_column: str=None, out_table: str=None)` | This function calculates the Spearman rank correlation between two columns whose values are ordered in their respective domain, either in the whole input table or... |
| `mutual_info(in_df: IdaDataFrame, in_column: List[str], by_column: str=None, out_table: str=None)` | This function calculates the mutual information of two input columns, either in the whole input table or within the groups defined in the column specified by... |
| `chisq(in_df: IdaDataFrame, in_column: List[str], out_table: str=None, by_column: str=None)` | This function calculates the Chi-square value between two input columns, either in the whole input table or within the groups defined in the column specified by... |
| `t_me_test(in_df: IdaDataFrame, in_column: str, mean_value: float, by_column: str=None, out_table: str=None)` | This function calculates the t-Student statistics of an input column with the expected mean, either in the whole input table or within the groups defined in the... |
| `t_umd_test(in_df: IdaDataFrame, in_column: str, class_column: str, out_table: str=None, by_column: str=None)` | This function calculates the t-Student statistics of a column whose values are split into two classes, either in the whole input table or within the groups defined in... |
| `t_pmd_test(in_df: IdaDataFrame, in_column: List[str], expected_diff: float, out_table: str=None, by_column: str=None)` | This function calculates the t-Student statistics of two paired columns, either in the whole input table or within the groups defined in the column specified by... |
| `t_ls_test(in_df: IdaDataFrame, in_column: List[str], slope: float, by_column: str=None, out_table: str=None)` | This function calculates the t-Student statistics between two input columns, either in the whole input table or within the groups defined in the column specified by... |
| `mww_test(in_df: IdaDataFrame, in_column: str, class_column: str, by_column: str=None, out_table: str=None)` | This function executes the Mann-Whitney-Wilcoxon test on a column whose values are split into two classes, either in the whole input table or within the groups... |
| `wilcoxon_test(in_df: IdaDataFrame, in_column: List[str], by_column: str=None, out_table: str=None)` | This function executes the Wilcoxon test on two numeric columns, either in the whole input table or within the groups defined in the column specified by parameter <by>. |
| `canonical_corr(in_df: IdaDataFrame, in_column: List[str], by_column: str=None, out_table: str=None)` | This function calculates the canonical correlation of two sets of input columns, either in the whole input table or within the groups defined in the column specified... |
| `anova_crd_test(in_df: IdaDataFrame, in_column: List[str], treatment_column: str, by_column: str=None, out_table: str=None)` | This function analyzes the variance of one or several observations for different treatments. |
| `anova_rbd_test(in_df: IdaDataFrame, in_column: str, treatment_column: str, block_column: str, by_column: str=None, out_table: str=None)` | This function analyzes the variance of one or several observations for different blocks of treatments. |
| `manova_one_way_test(in_df: IdaDataFrame, in_column: str, factor1_column: str, id_column: str=None, by_column: str=None, table_type: str='trcv', out_table: str=None, timecheck: str=None)` | This function performs one-way analysis of variance/covariance aiming to tell whether or not the groups of data identified by factor1 have the same mean value in all... |
| `manova_two_way_test(in_df: IdaDataFrame, in_column: str, factor1_column: str, factor2_column: str, table_type: str, id_column: str=None, by_column: str=None, out_table: str=None, timecheck: str=None)` | This function performs Two-way analysis of variance/covariance aiming to tell whether or not the groups of data identified by factor1 have the same mean value in all... |

#### Discretisation (`analytics.transform.discretization`)

| Signature | Purpose |
|---|---|
| **class `Discretization(idadb: IdaDataBase)`** | Generic class for handling data discretization. |
| `.fit(in_df: IdaDataFrame, out_table: str=None)` | Create bins limits based on the given data frame. |
| `.apply(in_df: IdaDataFrame, in_bin_df: IdaDataFrame, keep_org_values: bool=False, out_table: str=None)` | Apply discretization limits to the given data frame. |
| **class `EWDisc(idadb: IdaDataBase, bins: int=10)`** (base `Discretization`) | Discretization with equal width and the given number of bins. |
| `ew_disc(in_df: IdaDataFrame, bins: int=10, keep_org_values: bool=False, out_table: str=None)` | Discretizes the given data frame with equal width and the given number of bins. |
| **class `EFDisc(idadb: IdaDataBase, bins: int=10, bin_precision: float=0.1)`** (base `Discretization`) | Discretization with equal frequency of data. |
| `ef_disc(in_df: IdaDataFrame, bins: int=10, bin_precision: float=0.1, keep_org_values: bool=False, out_table: str=None)` | Discretizes the given data frame with equal frequency of data. |
| **class `EMDisc(idadb: IdaDataBase, target: str)`** (base `Discretization`) | Discretization based on minimizing entropy of the data in the target column. |
| `em_disc(in_df: IdaDataFrame, target: str, keep_org_values: bool=False, out_table: str=None)` | Discretizes the given data frame based on minimizing entropy of the data in the target column. |

#### Data preparation (`analytics.transform.preparation`)

| Signature | Purpose |
|---|---|
| `std_norm(in_df: IdaDataFrame, in_column: List[str], id_column: str=None, by_column: str=None, out_table: str=None)` | Standardization and normalization transformations use the original continuous attribute a to generate a new continuous attribute a ' that has a different range or... |
| `impute_data(in_df: IdaDataFrame, in_column: str=None, method: str=None, numeric_value: float=-1, nominal_value: str='missing', out_table: str=None)` | Many analytic algorithms require that the data set has no missing attribute values. |
| `random_sample(in_df: IdaDataFrame, size: int=None, fraction: float=None, by_column: str=None, out_signature: str=None, rand_seed: int=None, out_table: str=None)` | Random sampling procedures are a vital component of many analytical systems. |
| `train_test_split(in_df: IdaDataFrame, out_table_train: str=None, out_table_test: str=None, id_column: str=None, fraction: float=0.5, rand_seed: float=None)` | Parameters ---------- in_df : IdaDataFrame the input data frame |

### Feature selection (`smartwire_pyida.feature_selection`)

| Signature | Purpose |
|---|---|
| `entropy(idadf, target=None, mode='normal', execute=True, ignore_indexer=True)` | Compute the entropy for a set of features in an IdaDataFrame. |
| `entropy_stats(idadf, target=None, mode='normal', execute=True, ignore_indexer=True)` | Similar to ibmdbby.feature_selection.entropy.entrop but use DB2 statistics to speed the computation. |

| Signature | Purpose |
|---|---|
| `info_gain(idadf, target=None, features=None, ignore_indexer=True)` | Compute the information gain / mutual information coefficients between a set of features and a set of target in an IdaDataFrame. |

| Signature | Purpose |
|---|---|
| `gain_ratio(idadf, target=None, features=None, symmetry=True, ignore_indexer=True)` | Compute the gain ratio coefficients between a set of features and a set of target in an IdaDataFrame. |

| Signature | Purpose |
|---|---|
| `su(idadf, target=None, features=None, ignore_indexer=True)` | Compute the symmetric uncertainty coefficients between a set of features and a set of target in an IdaDataFrame. |
| `outer_su(idadf1, key1, idadf2, key2, target=None, features1=None, features2=None)` | Compute the symmetric uncertainty coefficients between a set of features and a set of target from two different IdaDataFrames on a particular key. |

| Signature | Purpose |
|---|---|
| `gini_pairwise(idadf, target=None, features=None, ignore_indexer=True)` | Compute the conditional gini coefficients between a set of features and a set of target in an IdaDataFrame. |
| `gini(idadf, features=None, ignore_indexer=True)` | Compute the gini coefficients for a set of features in an IdaDataFrame. |

| Signature | Purpose |
|---|---|
| `chisquared(idadf, target=None, features=None, ignore_indexer=True)` | Compute the Chi-Squared statistics coefficients between a set of features and a set of target in an IdaDataFrame. |

| Signature | Purpose |
|---|---|
| `ttest(idadf, target=None, features=None, ignore_indexer=True)` | Compute the t-statistics values of a set of features against a set of target attributes. Raises `TypeError`. |

### Analytic Executables (`smartwire_pyida.ae`)

Read "Server requirements for Analytic Executables" first. The server launcher is not included in this release, so you must install your own launcher. This part is unchanged from upstream and not supported. Only members of the role `PYIDA_AE_USERS` may run the server functions.

| Signature | Purpose |
|---|---|
| **class `NZFunApply(df, output_signature, output_table=None, fun_ref=None, code_str=None, fun_name=None, columns=None, merge_output_with_df=False, id='ID')`** | No description in the source. |
| `.get_result()` | No description in the source. |
| `.build_udtf_shaper_ae_code_fun_as_ref(fun, columns, output_signature)` | No description in the source. |
| `.build_udtf_shaper_ae_code_fun_as_str(code_str, fun_name, columns, output_signature)` | No description in the source. |

| Signature | Purpose |
|---|---|
| **class `NZFunTApply(df, parallel, output_signature=None, output_table=None, fun_ref=None, code_str=None, fun_name=None, columns=None, merge_output_with_df=False, id='ID')`** | No description in the source. |
| `.get_result()` | No description in the source. |
| `.build_udtf_shaper_ae_code_fun_as_ref(fun, columns, output_signature)` | No description in the source. |
| `.build_udtf_shaper_ae_code_fun_as_str(code_str, fun_name, columns, output_signature)` | No description in the source. |

| Signature | Purpose |
|---|---|
| **class `NZFunGroupedApply(df, index, output_signature, output_table=None, fun_ref=None, code_str=None, fun_name=None, columns=None, merge_output_with_df=False, id='ID')`** | No description in the source. |
| `.get_result()` | No description in the source. |
| `.build_udtf_shaper_ae_code_fun_as_str(code_str, fun_name, columns, output_signature)` | No description in the source. |
| `.build_udtf_shaper_ae_code_fun_as_ref(fun, columns, output_signature)` | No description in the source. |
| `.get_base_shaper_host(columns, fun_name, output_signature)` | No description in the source. |

| Signature | Purpose |
|---|---|
| **class `NZClassTApply(df, fun, input_class, parallel, output_signature, output_table=None)`** | No description in the source. |
| `.get_result()` | No description in the source. |
| `.build_udtf_shaper_ae_code(fun, columns, output_signature)` | No description in the source. |
| `.get_base_shaper(columns, fun, output_signature)` | No description in the source. |

| Signature | Purpose |
|---|---|
| **class `NZInstall(idadb, package_name)`** | No description in the source. |
| `.getResultCode()` | No description in the source. |

| Signature | Purpose |
|---|---|
| `check_package_name(package_name)` | Return package_name when it is a plain package name. |
| `get_base_shaper_tapply(columns, fun_name, output_signature)` | No description in the source. |
| `get_base_shaper_groupedapply(columns, fun_name, output_signature)` | No description in the source. |
| `get_base_shaper(output_signature)` | No description in the source. |
| `get_base_shaper_apply(columns, fun_name, output_signature)` | No description in the source. |
| `get_base_shaper_install(output_signature, package_name)` | No description in the source. |

| Signature | Purpose |
|---|---|
| `table_sql(db, name)` | Return the table name as SQL. |
| `build_result(output_table, merge_output, db, df, output_signature, table_name, query, id)` | No description in the source. |
| `compress_columns_string(columns)` | Return the column list for an AE call: each name quoted, in blocks of 64 inside NZAEMULTIARG(...), then the rest. |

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
