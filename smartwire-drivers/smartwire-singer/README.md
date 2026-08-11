# tap-smartwire + target-smartwire - Singer ELT for IBM® Netezza®

Code-first ELT teams use the Singer spec and Meltano, not bespoke extract
scripts. This package plugs IBM Netezza into that world with two console
tools, both pure Python on our `smartwire_async` driver (no ODBC):

- **tap-smartwire** extracts from Netezza and emits the Singer message stream.
- **target-smartwire** reads a Singer stream and loads it into Netezza.

Verified live against **NPS 7.2** and **NPS 11.2**.

## Use

```bash
# Netezza -> Netezza (or swap either end for any Singer tap/target)
tap-smartwire --config tap.json | target-smartwire --config target.json

# Load hundreds of SaaS sources INTO Netezza:
tap-salesforce --config sf.json | target-smartwire --config nz.json

# Extract Netezza to anywhere:
tap-smartwire --config nz.json | target-snowflake --config snow.json
```

`tap.json`:
```json
{ "host": "nps", "database": "DEV", "user": "admin", "password": "secret",
  "streams": [ { "stream": "SALES", "sql": "SELECT * FROM sales" } ] }
```
(or `"table": "sales"`, or a top-level `"sql"`). Add `--discover` to emit a
catalog.

`target.json`:
```json
{ "host": "nps", "database": "DEV", "user": "admin", "password": "secret",
  "batch_size": 1000 }
```

## Behaviour

- Types map both ways: NPS OID → JSON-Schema on extract, JSON-Schema → NPS
  type on load. Singer's `number` is scale-less, so a NUMERIC round-trips at
  the target's default scale (value preserved). SQL NULL survives as JSON
  null both directions.
- The target creates the table if absent and loads with injection-safe
  batched INSERTs (portable to NPS 7). It re-emits STATE downstream per the
  Singer convention.

Runs standalone or under Meltano. PyPI / Meltano-hub publication coming soon.

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. Part of our native-drivers programme.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
