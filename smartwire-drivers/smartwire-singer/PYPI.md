# smartwire-singer

`smartwire-singer` is a Singer tap and target for IBM Netezza Performance
Server (NPS) and IBM PureData System for Analytics, from Smart Associates.
It runs alone or under Meltano. It runs on
[smartwire-async](https://pypi.org/project/smartwire-async/), which speaks
the NPS wire protocol directly: you need no ODBC driver and no vendor
client install.

- `tap-smartwire` extracts from Netezza and writes the Singer message
  stream.
- `target-smartwire` reads a Singer stream and loads it into Netezza.
- Python 3.9 or later. Tested live on NPS 7.2 and NPS 11.2.

## Install

```
pip install smartwire-singer
```

This installs `smartwire-async` and puts `tap-smartwire` and
`target-smartwire` on the path.

## Use

```bash
# Netezza to Netezza (or replace either end with any Singer tap or target)
tap-smartwire --config tap.json | target-smartwire --config target.json

# Make a catalog of the configured streams
tap-smartwire --config tap.json --discover > catalog.json
```

`tap.json`:

```json
{"host": "nps-host", "database": "DEV", "user": "admin", "password": "secret",
 "streams": [{"stream": "SALES", "sql": "SELECT * FROM sales"}]}
```

Instead of `streams`, give one top-level `"table"` or `"sql"`.

`target.json`:

```json
{"host": "nps-host", "database": "DEV", "user": "admin", "password": "secret",
 "batch_size": 1000}
```

Both tools also take `port` (default 5480), `security_level`, `kerberos`,
`ssl_verify`, `ssl_root_cert` and `local_data_dir`. The tap supports
`--catalog` and `--state` for incremental runs.

## Links

- Full documentation: [smartwire-singer README](https://github.com/smart-associates/smartwire/blob/main/smartwire-drivers/smartwire-singer/README.md)
- Driver: [smartwire-async on PyPI](https://pypi.org/project/smartwire-async/)
- Source: [github.com/smart-associates/smartwire](https://github.com/smart-associates/smartwire)
- Issues: [github.com/smart-associates/smartwire/issues](https://github.com/smart-associates/smartwire/issues)
- Smart Associates: [smart-associates.biz](https://smart-associates.biz)

## Licence

MIT. The full licence text is in the wheel.

IBM, Netezza and PureData are trademarks or registered trademarks of
International Business Machines Corporation. The names are used only to
describe compatibility. Not affiliated with or endorsed by IBM.
