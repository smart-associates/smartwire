---
name: smartwire-airbyte
description: Airbyte source + destination connector for IBM® Netezza® — implements the Airbyte protocol (spec/check/discover/read/write) as stdio JSON on smartwire_async, no ODBC. Phase-3 item; pipe SaaS sources into Netezza or extract Netezza anywhere. Announces as ODBC (the universal client type) via smartwire_async.
---
# smartwire-airbyte (Smart Associates) — Airbyte source + destination

Phase-3 ecosystem glue. One executable implementing the Airbyte protocol on
our smartwire_async driver (no ODBC), acting as BOTH source and destination:
- `spec` → ConnectorSpecification (config form)
- `check --config` → CONNECTION_STATUS
- `discover --config` → CATALOG (streams + json_schema)
- `read --config --catalog [--state]` → RECORD/STATE stream (source);
  full_refresh or incremental with a cursor_field and per-stream STATE (#992)
- `write --config --catalog` (RECORDs on stdin) → CREATE TABLE + load
  (destination), honouring destination_sync_mode overwrite/append.

Package with the included Dockerfile → drops into any Airbyte / Airbyte
Cloud. Lets teams pipe hundreds of SaaS sources INTO Netezza, or extract
Netezza anywhere, with zero code.

## Design decisions (locked)
- Protocol is stdio-JSON like Singer; the connector reuses the same OID↔
  JSON-Schema mapping as smartwire-singer. The source streams rows with
  `conn.stream()`; the destination loads batches of `batch_size` records
  through a transient external table (#992), as smartwire-singer (#991).
- password marked `airbyte_secret`. Numeric round-trips at the target's
  default scale (Airbyte/JSON `number` is scale-less) — documented.
- **Publication to Airbyte's registry / Docker Hub is GATED** — nothing
  outside our GitHub until told. blog says "coming soon".

## Status — COMPLETE & live-tested (2026-07-22)
Both the NPS 7.2 lab appliance (NPS 7.2) and the NPS 11.2 lab appliance (NPS 11.2): spec,
check (SUCCEEDED), discover (typed catalog), read (3 RECORDs incl NULL
numeric + bool), and a read→write round-trip reproducing the table via the
destination. All without the Airbyte platform (protocol driven directly).

## Test
```bash
python3 test/live_e2e.py          # full protocol, both gens
python3 -m smartwire_airbyte spec   # bare protocol invocation
```

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
