# smartwire-airbyte - Airbyte source + destination for IBM® Netezza®

Airbyte is the open-source standard for moving data between hundreds of
systems. This connector makes IBM Netezza a first-class Airbyte source
*and* destination: pipe Salesforce, Stripe, Zendesk (any of Airbyte's
sources) straight into Netezza with zero code, or extract Netezza into any
Airbyte destination.

One executable implements the full Airbyte protocol on our pure-stdlib
`smartwire_async` driver - no ODBC. Verified live against **NPS 7.2** and
**NPS 11.2**.

## Commands (the Airbyte protocol)

```bash
python -m smartwire_airbyte spec
python -m smartwire_airbyte check    --config config.json
python -m smartwire_airbyte discover --config config.json
python -m smartwire_airbyte read     --config config.json --catalog catalog.json
python -m smartwire_airbyte write    --config config.json --catalog catalog.json  # RECORDs on stdin
```

`config.json`:
```json
{ "host": "nps", "port": 5480, "database": "DEV", "user": "admin",
  "password": "secret",
  "streams": [ { "name": "SALES", "sql": "SELECT * FROM sales" } ] }
```

## Deploy into Airbyte

Build the image with the included `Dockerfile` from the repository root,
because the image also takes the `smartwire_async` transport:

```bash
docker build -f smartwire-drivers/smartwire-airbyte/Dockerfile -t smartwire-airbyte .
```

Then register it in Airbyte as a custom connector (source and destination
share the image; Airbyte selects the command). Publication to Airbyte's
connector registry is coming soon.

The base image is pinned by digest, and the image has no `pip`, `setuptools`
or `wheel`. The CVE sweep (`.github/workflows/cve-sweep.yml`, job `image`)
builds it each week, scans it with Grype and runs a smoke test.

## Behaviour

- Types map NPS OID ↔ JSON-Schema; `password` is an Airbyte secret; SQL NULL
  round-trips as JSON null.
- BYTEINT is a JSON integer. VARBINARY and BINARY are base64 text with the
  schema `{"type": ["null","string"], "contentEncoding": "base64"}` (#809).
- The destination creates tables from the configured catalog, honours
  `overwrite`/`append` sync modes, and loads with injection-safe batched
  INSERTs (portable to NPS 7). Numeric lands at the destination's default
  scale (Airbyte's `number` is scale-less) - value preserved.

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. Part of our native-drivers programme.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*

## Behaviour changes in 0.2.9 (#445)

- The source writes a TIMESTAMP in ISO 8601 form with a `T`, keeps every digit
  of a NUMERIC, and writes NaN and Infinity as `null`.
- The destination refuses a string that is longer than its column, stores a
  zone-aware datetime as UTC, and refuses a NUMERIC that is out of range.
- A destination run loads in one transaction. A failed load rolls back and
  reports the error. Before, a failed load could report success.

## Source value rules

- NUMERIC values are JSON numbers with every digit of the NPS text. A
  reader that parses them to a float loses digits; parse them as decimals.
- TIMESTAMP columns have `format: date-time`.
- A BC DATE uses the ISO 8601 astronomical year, as the Singer tap does: 44 BC
  is `-0043-03-15` and 1 BC is `0000-01-01`. The destination loads this form
  back as the NPS BC date (#680).
- NaN and Infinity in REAL and DOUBLE columns become `null`, because JSON
  has no form for them.
- A catalog stream that is not in the config fails `read` with a TRACE
  error and exit code 1. `check` runs each stream query with `LIMIT 1`.

## Destination rules

- `destination_sync_mode` `overwrite` replaces the table. `append` adds the
  rows to the table. Two runs in `append` mode load the rows two times.
  Other modes (for example `append_dedup`) fail before any change.
- One run is one transaction. A failure rolls back all rows and the
  overwrite, and the run ends with a TRACE error and exit code 1.
  STATE messages are echoed only after the COMMIT.
- A `number` column is NUMERIC(38,10). A value with more than 10 decimal
  places fails the run. It is never rounded in silence.
- A `string` column without `maxLength` gets an equal share of 15000
  characters, at most NVARCHAR(4000), so that the row fits the NPS limit.
  A longer value fails the run; the error gives its length, not its text.
- ISO 8601 `date-time` values with `Z` or an offset are stored in UTC.
- A RECORD for a stream that is not in the catalog fails the run.
