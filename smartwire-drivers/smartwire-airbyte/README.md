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

## API reference

The connector is one executable, `python -m smartwire_airbyte <command>`. The Docker image has this command as its `ENTRYPOINT`. A source and a destination share it. Each command writes one AirbyteMessage as a JSON line to stdout.

### Commands

| Command | Role | Arguments | Output | Exit code |
|---|---|---|---|---|
| `spec` | both | none | One `SPEC` message with the config form. | `0` |
| `check` | source | `--config` | One `CONNECTION_STATUS` message: `SUCCEEDED`, or `FAILED` with a `message`. It runs `SELECT 1`, then every configured stream query wrapped as `SELECT * FROM (<sql>) _sw_probe LIMIT 1`. | `0` (also for `FAILED`) |
| `discover` | source | `--config` | One `CATALOG` message. | `0`, or `1` with a `TRACE` error |
| `read` | source | `--config`, `--catalog` | `RECORD` messages and one `STATE` message for each selected stream. | `0`, or `1` with a `TRACE` error |
| `write` | destination | `--config`, `--catalog`, `RECORD` and `STATE` lines on stdin | The `STATE` messages, after the `COMMIT`. | `0`, or `1` with a `TRACE` error |

The parser also accepts `--state`. The connector does not use it. With no command, or an unknown command, the connector writes a `LOG` message of level `FATAL` and exits with `2`.

```bash
python -m smartwire_airbyte discover --config config.json > catalog-raw.json
python -m smartwire_airbyte read --config config.json --catalog catalog.json
```

### Config spec fields

The `spec` command returns this JSON Schema (draft-07). `host`, `database` and `user` are required. `password` is required unless `kerberos` is `true`.

| Field | Type | Default | Meaning |
|---|---|---|---|
| `host` | string | required | Host name or address of the appliance. |
| `port` | integer | `5480` | Port. |
| `database` | string | required | Database to open. |
| `user` | string | required | User name. |
| `password` | string, Airbyte secret | none | Password. Not used with `kerberos`. |
| `kerberos` | boolean | `false` | `true` authenticates from the Kerberos ticket cache. |
| `security_level` | integer | `0` | `0` prefer unsecured, `1` only unsecured, `2` prefer TLS, `3` only TLS. |
| `streams` | array of objects | none | Source only. The streams to extract, see below. |
| `ssl_verify` | string: `none`, `ca`, `full` | `none` | TLS certificate verification. |
| `ssl_root_cert` | string | none | PEM file path with the appliance certificate or its CA. |
| `local_data_dir` | string | none | Confines the files of external tables to this directory. |
| `char_varchar_encoding` | string | `latin9` | The encoding of the stored bytes of `CHAR` and `VARCHAR` columns: `latin9`, `latin1` or `utf8`. See below. |

The connector opens the session with `smartwire_async.connect(...)` and passes these fields to it. See the [smartwire_async README](../smartwire-python-async/README.md) for the exact rules of each option.

`char_varchar_encoding` (#960): Netezza stores `CHAR` and `VARCHAR` as LATIN9
bytes. Some sites store LATIN1 or UTF-8 bytes in these columns. Set this field
to the encoding of the stored bytes, and the source emits the correct text.
`NCHAR` and `NVARCHAR` are always UTF-8. The Airbyte form offers `latin9`,
`latin1` and `utf8`. A config file can also use the spellings `latin-9`,
`iso-8859-15`, `latin`, `iso-8859-1` and `utf-8`, in any case. An unknown
value, or `null`, fails before any network I/O: `check` reports `FAILED`
with the message, and `discover`, `read` and `write` exit with an error
trace. With `utf8`, bytes that are not valid UTF-8 fail the read with the
column name.

### Streams

Each entry of `streams` is an object with a name and a query:

| Key | Meaning |
|---|---|
| `name` | The stream name. The connector also reads `stream` or `table` when `name` is missing. |
| `sql` | The query of the stream. |
| `table` | When `sql` is missing, the stream runs `SELECT * FROM <table>`. |

`discover` runs the stream query and gives one stream with a JSON Schema for each column. The type mapping is in [Behaviour](#behaviour) and [Source value rules](#source-value-rules). A NUMERIC column carries `x-precision` and `x-scale`. A character column carries `maxLength`.

```json
{ "streams": [ { "name": "SALES", "sql": "SELECT * FROM sales" },
               { "name": "CUSTOMERS", "table": "customers" } ] }
```

### Sync modes

| Side | Value | Where |
|---|---|---|
| Source stream | `supported_sync_modes`: `["full_refresh"]` | Each stream of `discover`. The spec has `supportsIncremental: false`, so there is no incremental sync. |
| Destination | `supported_destination_sync_modes`: `["overwrite", "append"]` | The spec. `destination_sync_mode` of a catalog stream defaults to `append`. Any other mode fails the run before any change. |

For the load rules of both modes, see [Destination rules](#destination-rules).

### Messages

| Message | Written by | Content |
|---|---|---|
| `RECORD` | `read` | `{"stream", "data", "emitted_at"}`. `emitted_at` is the time of the run in milliseconds. |
| `STATE` | `read` | `{"data": {<stream>: {"rows": <count>}}}`, after the records of each stream. |
| `STATE` | `write` | The `STATE` messages of the input, echoed after the `COMMIT`. |
| `TRACE` | `discover`, `read`, `write` | An `ERROR` trace with the message and `failure_type` `config_error`, before exit code `1`. |
| `LOG` | all | A log line with a level and a message. Used for a usage error, an unknown command and a failed rollback. |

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
