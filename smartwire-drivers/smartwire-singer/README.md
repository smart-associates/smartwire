# tap-smartwire + target-smartwire - Singer ELT for IBM® Netezza®

Code-first ELT teams use the Singer spec and Meltano, not bespoke extract
scripts. This package plugs IBM Netezza into that world with two console
tools, both pure Python on our `smartwire_async` driver (no ODBC):

- **tap-smartwire** extracts from Netezza and emits the Singer message stream.
- **target-smartwire** reads a Singer stream and loads it into Netezza.

Verified live against **NPS 7.2** and **NPS 11.2**.

## Install

`smartwire_async` is not on PyPI, so `pip` does not fetch it as a dependency.
Install it first, then smartwire-singer. Run the command from the
`smartwire-drivers` folder of the repository:

```bash
pip install ./smartwire-python-async ./smartwire-singer
```

This puts `tap-smartwire` and `target-smartwire` on the path. If
`smartwire_async` is missing, both tools stop with an `ImportError` that names
it and shows this command.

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

## Behaviour changes in 0.2.9 (#444)

- The tap writes ISO 8601 dates and timestamps with astronomical years, and
  writes NaN and Infinity as `null`. It filters rows by the incremental
  bookmark.
- The target checks each value against the schema type and refuses a number
  with too many decimals.
- A target run loads in one transaction. A failed load rolls back and reports
  the error.

## Value and load rules

Tap:
- TIMESTAMP has `format: date-time`; values are ISO 8601 (`2020-02-29T12:00:00.5`).
- A BC date uses the ISO 8601 astronomical year: 44 BC is `-0043-03-15`.
- NaN and Infinity in REAL and DOUBLE columns become `null`.
- `--catalog` runs only the selected streams. A selected stream that is not
  in the config is an error. `--state` continues from the bookmark.
- A stream with `replication_key` is INCREMENTAL: the tap reads rows with a
  key at or above the bookmark (`>=`), in key order. `key_properties` comes
  from the config or the catalog. The bookmark is inclusive, as the Singer
  convention says, so a row that arrives later with the bookmark's key value
  is not lost. The rows with the bookmark's key value come again at each run:
  use a target that upserts on `key_properties` (target-smartwire does).
- A row with a NULL replication key is read by the first run, which has no
  bookmark. Later runs do not read it, because NULL matches no comparison.
  This is the Singer convention: use a key column without NULL.
- BYTEINT is a JSON integer. VARBINARY and BINARY are base64 text with the
  schema `{"type": ["string","null"], "contentEncoding": "base64"}`.

Target:
- A schema that allows `number` gives NUMERIC(38,10). A value with more
  than 10 decimal places fails the run. It is never rounded in silence.
- A string column without `maxLength` gets an equal share of 15000
  characters, at most NVARCHAR(4000). A longer value fails the run.
- Column names are stored in upper case, so an unquoted `select id` works.
- With `key_properties`, a RECORD replaces the row with the same key.
  Without `key_properties`, RECORDs are appended: a second run of the same
  input adds the rows again.
- The run is one transaction, committed at each STATE and at the end. A
  failure rolls back the open batch.
