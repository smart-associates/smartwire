# smartwire-pyida

`smartwire-pyida` is a Python interface to in-database analytics for IBM
Netezza Performance Server (NPS) and IBM PureData System for Analytics, from
Smart Associates. It gives pandas-like data frames whose operations run as
SQL inside the appliance, and Python classes for the INZA analytic
procedures. It connects through [smartwire](https://pypi.org/project/smartwire/),
the Python driver that speaks the NPS wire protocol directly: you need no ODBC
driver and no vendor client install.

- Python 3.9 or later. pandas 2 and pandas 3.
- Tested live on NPS 7.2 and NPS 11.2.
- Code written for IBM nzpyida needs one changed line:
  `import smartwire_pyida as nzpyida`.

## Install

```
pip install smartwire-pyida
```

This also installs `smartwire`, pandas, numpy, six and lazy.
`pip install 'smartwire-pyida[odbc]'` adds pyodbc for an ODBC connection.
`pip install 'smartwire-pyida[jdbc]'` adds JayDeBeApi and JPype for a JDBC
connection.

If an old wheel from the SmartWire repository is installed, read
"Upgrade from a repository wheel" first.

## Upgrade from a repository wheel

Before 0.2.12, the SmartWire repository shipped the wheels
`smartwire_python-1.17.6+smart.N`, `smartwire_sqlalchemy-11.1.1+smart.N` and
`smartwire_pyida-1.2+smart.N`. The old `smartwire-python` and the new
`smartwire` hold the same `smartwire` module files.

**Warning:** if you install `smartwire-python` 0.2.12 while the old
`smartwire-python` is installed, pip removes the `smartwire` module and
reports success. The same occurs if you install `smartwire` and then remove
the old `smartwire-python`. After that, `import smartwire` fails with
`ModuleNotFoundError`.

Do these steps once, in this order:

1. Remove all the old distributions:

   ```
   pip uninstall -y smartwire-python smartwire-sqlalchemy smartwire-pyida
   ```

2. Install the package with the version pinned. pip sorts 0.2.12 below the
   old version numbers, so `pip install --upgrade` keeps an old wheel:

   ```
   pip install "smartwire-pyida==0.2.12"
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

## First connection

```python
from smartwire_pyida import IdaDataBase, IdaDataFrame

idadb = IdaDataBase({"host": "nps-host", "database": "MYDB",
                     "user": "myuser", "password": "..."})
idadf = IdaDataFrame(idadb, "SALES_FACT")
print(idadf.head())
idadb.close()
```

`IdaDataBase(dsn, uid='', pwd='', autocommit=True, verbose=False)` takes:

| `dsn` | Connection |
|---|---|
| a `dict` | `smartwire` (the default). The keys are the `smartwire.connect()` options, plus `ssl_verify` and `ssl_root_cert`. `port` defaults to 5480. An unknown key raises `IdaDataBaseError`. |
| `'jdbc:smartwire://host:5480/DB'` | JDBC, with the SmartWire JDBC jar. |
| `'jdbc:netezza://host:5480/DB'` | JDBC, with IBM `nzjdbc3.jar`. |
| any other string | An ODBC DSN name (extra `odbc`). |

## Authentication

- **Password.** `"user"` and `"password"` in the dict, or `uid` and `pwd`.
- **Kerberos.** Get a ticket with `kinit`, then give `"kerberos": True` and
  no password. The host must be the appliance host name as it is in its
  keytab. Kerberos runs on Linux and macOS through the system GSSAPI
  library. There is no Windows single sign-on (SSPI): on Windows, use a
  password.

## TLS

```python
idadb = IdaDataBase({"host": "nps-host.example.com", "database": "MYDB",
                     "user": "myuser", "password": "...", "securityLevel": 3,
                     "ssl_verify": "full", "ssl_root_cert": "/etc/pki/nps-ca.pem"})
```

`securityLevel` is 0 (prefer cleartext, the default), 1 (cleartext only),
2 (prefer TLS) or 3 (TLS only). `ssl_verify` is `none`, `ca` or `full`.
`local_data_dir` confines the client files of external tables to one
directory.

## Session settings

The `session` key gives NPS session settings, for example
`"session": {"time_zone": "Europe/Warsaw", "query_timeout": 600}`. The
session files and the environment variables of the driver also apply. The
list is in the
[smartwire documentation](https://github.com/smart-associates/smartwire/blob/main/docs/session-settings.md).

## Data frames: a pandas example

```python
import pandas as pd
from smartwire_pyida import IdaDataBase, IdaDataFrame

idadb = IdaDataBase({"host": "nps-host", "database": "MYDB",
                     "user": "myuser", "password": "..."})
df = pd.DataFrame({"ID": [1, 2, 3], "AMOUNT": [10.5, 20.0, 7.25]})
idadf = idadb.as_idadataframe(df, "MY_AMOUNTS", clear_existing=True)
print(idadf.shape, idadf["AMOUNT"].mean())   # computed in the appliance
print(idadf[idadf["AMOUNT"] > 8].as_dataframe())  # rows back as pandas
idadb.close()
```

An `IdaDataFrame` holds no data until you ask for it. It offers `head`,
`tail`, `shape`, `dtypes`, selection and filtering, `sort`, `groupby`,
`join`, `merge`, `pivot_table`, `describe`, `count`, `mean`, `median`,
`min`, `max`, `std`, `var`, `cov`, `corr`, `quantile`, `train_test_split`,
`save_as` and `as_dataframe`. `IdaSeries` is one column.
`IdaGeoDataFrame` and `IdaGeoSeries` add the ST_GEOMETRY functions.

## In-database analytics (INZA)

`smartwire_pyida.analytics` wraps the INZA analytic procedures. INZA must be
installed on the appliance. A model class takes `(idadb, model_name)`,
trains with `fit()` and scores with `predict()` and `score()`.

```python
from smartwire_pyida.analytics import KMeans
km = KMeans(idadb, "KM_IRIS")
km.fit(IdaDataFrame(idadb, "IRIS"), id_column="ID", k=3)
```

| Group | Classes and functions |
|---|---|
| Classification | `DecisionTreeClassifier`, `NaiveBayesClassifier`, `KNeighborsClassifier`, the Bayesian network classes |
| Regression | `LinearRegression`, `DecisionTreeRegressor`, the GLM regressors (`BernoulliRegressor`, `BinomialRegressor` and others) |
| Clustering | `KMeans`, `BisectingKMeans`, `TwoStepClustering` |
| Other models | `ARule` (association rules), `TimeSeries` |
| Exploration | `moments`, `quantile`, `histogram`, `outliers`, `unitable`, `bitable`, `corr`, `cov`, `covariance_matrix` |
| Data preparation | `std_norm`, `impute_data`, `random_sample`, `train_test_split`, `ef_disc`, `em_disc`, `ew_disc` |
| Model management | `ModelManager`, `AutoDeleteContext` |

`smartwire_pyida.feature_selection` holds the feature selection functions.
The Analytic Executable classes in `smartwire_pyida.ae` need server
functions that this package does not install; see the full documentation.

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

- Full documentation: [smartwire-pyida README](https://github.com/smart-associates/smartwire/blob/main/smartwire-drivers/smartwire-pyida/README.md)
- Driver: [smartwire on PyPI](https://pypi.org/project/smartwire/)
- Source: [github.com/smart-associates/smartwire](https://github.com/smart-associates/smartwire)
- Issues: [github.com/smart-associates/smartwire/issues](https://github.com/smart-associates/smartwire/issues)
- Smart Associates: [smart-associates.biz](https://smart-associates.biz)

## Licence

This release derives from IBM/nzpyida 1.2 (commit 3d889d0) and is licensed
under the BSD-3-Clause licence. The full licence text is in the wheel.

IBM, Netezza and PureData are trademarks or registered trademarks of
International Business Machines Corporation. The names are used only to
describe compatibility. Not affiliated with or endorsed by IBM.
