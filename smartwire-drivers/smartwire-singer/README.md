# tap-smartwire + target-smartwire - Singer ELT for IBM® Netezza®

Code-first ELT teams use the Singer spec and Meltano, not bespoke extract
scripts. This package plugs IBM Netezza into that world with two console
tools, both pure Python on our `smartwire_async` driver (no ODBC):

- **tap-smartwire** extracts from Netezza and emits the Singer message stream.
- **target-smartwire** reads a Singer stream and loads it into Netezza.

Verified live against **NPS 7.2** and **NPS 11.2**.

## Install

```bash
pip install smartwire-singer
```

pip also installs `smartwire-async` (the driver). This puts `tap-smartwire`
and `target-smartwire` on the path. To install from a checkout instead, run
this command from the `smartwire-drivers` folder of the repository:

```bash
pip install ./smartwire-python-async ./smartwire-singer
```

If `smartwire_async` is missing, both tools stop with an `ImportError` that
names it and shows the install command.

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

## API reference

The package has two console commands, `tap-smartwire` and `target-smartwire`
(entry points `smartwire_singer.tap:main` and `smartwire_singer.target:main`).
Both read a JSON config file. For type and value rules, see
[Value and load rules](#value-and-load-rules).

### Connection keys (tap and target)

Both commands use these keys in the config file.

| Key | Type | Default | Purpose |
|---|---|---|---|
| `host` | string | required | Netezza host name. |
| `database` | string | required | Database name. |
| `user` | string | required | User name. |
| `password` | string | none | Password. Optional when `kerberos` is `true`. |
| `port` | integer | `5480` | Appliance port. |
| `security_level` | integer | `0` | `0` prefer unsecured, `1` only unsecured, `2` prefer TLS, `3` only TLS. |
| `kerberos` | boolean | `false` | Log in with the Kerberos ticket cache of the caller. |
| `ssl_verify` | string | `"none"` | `"none"`, `"ca"` or `"full"`. |
| `ssl_root_cert` | string | none | PEM file with the appliance certificate or its CA. |
| `local_data_dir` | string | none | Local directory for external-table data. |

A missing `host`, `database` or `user` key raises `KeyError`. The tools always
set `text_values=True` on the connection.

### tap-smartwire

```text
tap-smartwire --config CONFIG [--discover] [--catalog CATALOG] [--state STATE]
```

| Option | Purpose |
|---|---|
| `--config` | Required. Path to the config JSON. |
| `--discover` | Emit a Singer catalog instead of records. |
| `--catalog`, `--properties` | Singer catalog. The tap runs only the selected streams. A selected stream that is not in the config is an error. |
| `--state` | State from the last run. A saved `STATE` message (with a `value` key) is also accepted. |

Stream keys in the tap config. Use `streams`, or one top-level `sql`, or one
top-level `table`. If none of the three is present, the tap exits with an error.

| Key | Type | Default | Purpose |
|---|---|---|---|
| `streams` | list | none | List of stream objects (next table). |
| `sql` | string | none | One query. The stream name is the value of `stream`, or `"query"`. |
| `table` | string | none | One table. The stream name is the table name. |
| `stream` | string | `"query"` | Stream name for a top-level `sql`. |

Encoding key in the tap config (#959):

| Key | Type | Default | Purpose |
|---|---|---|---|
| `char_varchar_encoding` | string | `"latin9"` | The encoding of the stored bytes of `CHAR` and `VARCHAR` columns: `"latin9"`, `"latin1"` or `"utf8"`. |

Netezza stores `CHAR` and `VARCHAR` as LATIN9 bytes. Some sites store LATIN1
or UTF-8 bytes in these columns. Set `char_varchar_encoding` to the encoding
of the stored bytes, and the tap emits the correct text. `NCHAR` and
`NVARCHAR` are always UTF-8. The case does not matter, and the spellings
`latin-9`, `iso-8859-15`, `latin`, `iso-8859-1` and `utf-8` also work. An
unknown value, or `null`, stops the tap with `SmartWireError` before any
network I/O. With `"utf8"`, bytes that are not valid UTF-8 stop the tap with
`SmartWireError` and the column name. The target ignores this key.

```json
{"host": "nps", "database": "DEV", "user": "etl", "password": "...",
 "table": "CUSTOMERS", "char_varchar_encoding": "utf8"}
```

Keys of one stream object in `streams`:

| Key | Type | Default | Purpose |
|---|---|---|---|
| `stream` | string | required | Stream name. |
| `sql` | string | none | Query text. Takes priority over `table`. |
| `table` | string | none | Table to read. The tap runs `SELECT * FROM <table>`. |
| `key_properties` | list of strings | `[]` | Primary key columns. Names must match `[A-Za-z_][A-Za-z0-9_$]{0,127}`. |
| `replication_key` | string | none | Column for incremental extract. Same name rule. Rows with a NULL value here are sent only by the first run or a `FULL_TABLE` sync, never by a later incremental run. Use a NOT NULL column, or `FULL_TABLE` replication, when the column can be NULL. |

Replication modes:

| Mode | When | Behaviour |
|---|---|---|
| `FULL_TABLE` | No `replication_key` | The tap reads all rows at each run. |
| `INCREMENTAL` | `replication_key` set | The tap reads rows with a key `>=` the bookmark, in key order, and emits `STATE` with `{"bookmarks": {stream: {"replication_key", "replication_key_value"}}}`. |

An incremental sync selects rows with `replication_key >= bookmark`, in key
order. A row whose replication key is NULL matches no comparison. The first
run sends such a row, because it has no bookmark. A `FULL_TABLE` sync sends it
too. No later incremental run sends it. Use a NOT NULL replication key column,
or `FULL_TABLE` replication, for a table where the key can be NULL.

The bookmark is the last non-NULL key that the run sent, also when a row with
a NULL key comes last. Only when every row sent has a NULL key does the tap
keep the older bookmark; the next run then reads those rows again. Before the
stream starts, the tap checks with a `LIMIT 0` query that the replication key
is a column of the stream.

In a catalog, the stream metadata `replication-key` sets the key, and
`replication-method` of `FULL_TABLE` clears it. A `replication_key` that is not
a column of the result raises `ValueError`.

The tap reads the rows through `smartwire_async` `conn.stream()` (#991). It
emits each `RECORD` before it reads the next row, so the memory use does not
grow with the table. The `SCHEMA` message goes out when the first row (or the
end of an empty result) gives the columns. An error in the middle of a stream
raises, and no `STATE` goes out after it. On an error the driver reads the
rest of the answer with no cancel request, then the connection closes.
`--discover` reads only the columns (`LIMIT 0`), never the rows.

The tap emits `SCHEMA`, `RECORD` and `STATE` messages as JSON lines on stdout.
With `--discover` it emits one catalog (`tap_stream_id`, `stream`, `schema`,
`key_properties`, and metadata `selected-by-default`, `table-key-properties`,
`forced-replication-method`, `valid-replication-keys`). The schema of a
NUMERIC column has `x-precision` and `x-scale`. A character column has
`maxLength`.

### target-smartwire

```text
target-smartwire --config CONFIG
```

The target reads Singer messages on stdin. It handles `SCHEMA` (create the
table if absent), `RECORD` (load) and `STATE` (commit, then echo the message on
stdout). It ignores `ACTIVATE_VERSION` and other types. A `RECORD` before its
`SCHEMA` raises `ValueError`, and the run rolls back.

Target keys, in addition to the connection keys:

| Key | Type | Default | Purpose |
|---|---|---|---|
| `batch_size` | integer | `1000` | Number of records to buffer for each stream before the target loads them with one external-table statement. |
| `schema` | string | `""` | Text put in front of each table name. The code joins it as is, so include the dot: `"STAGE."`. |

Stream and column names must match `[A-Za-z_][A-Za-z0-9_$]*` (up to 128
characters). Other names raise `ValueError`. This is an SQL-injection guard.

Bulk load (#991): the target writes each batch to a file in a private temp
directory and loads it with ONE transient external table statement
(`INSERT ... SELECT * FROM EXTERNAL ... USING (REMOTESOURCE 'odbc')`). The
server casts the text of each field to the column type, as it cast the
INSERT literal before.

- The row count that the server reports must equal the batch size, or the
  run raises and rolls back.
- A stream with `key_properties` loads into the temp table
  `SW_SINGER_STAGE`, deletes the target rows with the same key, and inserts
  the stage rows. In one batch, the last record of a key wins, as before.
- The temp directory goes below `local_data_dir` when you set it. Without it,
  the driver gets the temp directory as `local_data_dir`, so the server can
  name no other client file. The target removes each batch file after its
  load and the directory at the end.
- A value with a NUL character, a non-finite number, or a non-text value
  longer than its field (64 characters, 120 for NUMERIC) raises
  `ValueError` before the load. Other control characters load as they are
  (`CTRLCHARS`).
- No error text holds a row value, because the pipeline keeps the error
  texts in its logs. A failed load gives the expected and loaded counts,
  the number of rejected rows, and the input row, field number and reason
  of the first reject (from the `.nzlog` file of NPS). The target never
  reads the `.nzbad` file. The server text stops before its first quote,
  because NPS quotes the bad value there.

### Example

```bash
tap-smartwire --config tap.json --state state.json \
  | target-smartwire --config target.json > state.out.json
```

`tap.json` with an incremental stream:

```json
{ "host": "nps", "database": "DEV", "user": "admin", "password": "secret",
  "streams": [ { "stream": "SALES", "table": "sales",
                 "key_properties": ["ID"], "replication_key": "UPDATED_AT" } ] }
```

## Behaviour

- Types map both ways: NPS OID → JSON-Schema on extract, JSON-Schema → NPS
  type on load. Singer's `number` is scale-less, so a NUMERIC round-trips at
  the target's default scale (value preserved). SQL NULL survives as JSON
  null both directions.
- The target creates the table if absent and loads each batch with one
  external-table statement (#991). It re-emits STATE downstream per the
  Singer convention. The text field of a non-text column is tight
  (NUMERIC(p,s): p+3 characters, BIGINT 20, TIMESTAMP 32, DATE 16, BOOLEAN 5),
  so a wide stream stays below the 65535-byte row limit of NPS. A value longer
  than its field is refused before the load.
- SIGTERM (#991): the tap and the target cancel the running statement, read
  the rest of its answer, roll back and close; then they exit with code 143.
  The socket never closes in the middle of an answer (NPS 7.2 restarts when
  it does). A target that waits for input ends at once. Send SIGTERM, not
  SIGKILL, and give the run some seconds to end.

Runs standalone or under Meltano. PyPI:
[smartwire-singer](https://pypi.org/project/smartwire-singer/). Meltano Hub
publication coming soon.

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
  bookmark, and by a `FULL_TABLE` sync. Later incremental runs do not read it,
  because NULL matches no comparison. Use a NOT NULL replication key column,
  or `FULL_TABLE` replication, when the key can be NULL.
- NPS sorts NULL keys first, so the bookmark moves whenever a run sends a
  non-NULL key. Only a run whose rows all have a NULL key keeps the older
  bookmark, and the next run reads those rows again.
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
