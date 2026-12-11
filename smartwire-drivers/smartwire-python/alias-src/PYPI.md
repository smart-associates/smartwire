# smartwire-python

`smartwire-python` is an alias package. It installs
[smartwire](https://pypi.org/project/smartwire/), the Python DB-API 2.0
(PEP 249) driver for IBM Netezza Performance Server (NPS) and IBM PureData
System for Analytics, from Smart Associates. It has no code of its own.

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
