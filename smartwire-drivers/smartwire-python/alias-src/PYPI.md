# smartwire-python

`smartwire-python` is an alias package. It installs
[smartwire](https://pypi.org/project/smartwire/), the Python DB-API 2.0
(PEP 249) driver for IBM Netezza Performance Server (NPS) and IBM PureData
System for Analytics, from Smart Associates. It has no code of its own.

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
   pip install "smartwire-python==0.2.12"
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

## Install

```
pip install smartwire-python
```

This gives the same result as `pip install smartwire`: `smartwire-python`
X.Y.Z depends on `smartwire` X.Y.Z exactly. The import name is `smartwire`.

```python
import smartwire

conn = smartwire.connect(host="nps-host", port=5480, database="MYDB",
                         user="myuser", password="...")
print(conn.cursor().execute("SELECT 1").fetchone())
```

The user guide is on the [smartwire page](https://pypi.org/project/smartwire/).

## Links

- Driver: [smartwire on PyPI](https://pypi.org/project/smartwire/)
- Full documentation: [smartwire-python README](https://github.com/smart-associates/smartwire/blob/main/smartwire-drivers/smartwire-python/README.md)
- Source: [github.com/smart-associates/smartwire](https://github.com/smart-associates/smartwire)
- Issues: [github.com/smart-associates/smartwire/issues](https://github.com/smart-associates/smartwire/issues)
- Smart Associates: [smart-associates.biz](https://smart-associates.biz)

## Licence

Apache License 2.0, the licence of the driver that it installs.

IBM, Netezza and PureData are trademarks or registered trademarks of
International Business Machines Corporation. The names are used only to
describe compatibility. Not affiliated with or endorsed by IBM.
