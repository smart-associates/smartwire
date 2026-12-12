---
name: smartwire-singer
description: Singer tap-smartwire + target-smartwire for IBM® Netezza® — code-first CLI ELT (Meltano ecosystem), no ODBC. tap extracts to Singer messages, target loads Singer messages. Phase-3 item built on smartwire_async; announces as ODBC (the universal client type) via that driver.
---
# tap-smartwire + target-smartwire (Smart Associates) — Singer/Meltano ELT

Phase-3 ecosystem glue. Two Singer console tools on our smartwire_async driver:
- **tap-smartwire** — extracts Netezza → Singer message stream (SCHEMA/RECORD/
  STATE JSON lines on stdout); `--discover` emits a catalog.
- **target-smartwire** — reads a Singer stream on stdin → CREATE TABLE +
  one external-table load for each batch into Netezza (#991).

Pipe them, mix with any Singer tap/target (tap-salesforce | target-smartwire;
tap-smartwire | target-snowflake), or run under Meltano. No ODBC.

## Design decisions (locked)
- OID→JSON-Schema on extract; JSON-Schema→NPS type on load (integer→bigint,
  number→numeric(38,10), boolean→boolean, date/date-time→date/timestamp,
  else nvarchar(4000)). Singer 'number' is scale-less, so a numeric round-
  trips at the target's default scale (value preserved, width widens) — a
  documented, expected behaviour, verified in the E2E.
- target loads each batch (batch_size) with one transient external table
  statement (REMOTESOURCE 'odbc', #991); the server row count must equal the
  batch. Keyed streams go through the temp table SW_SINGER_STAGE.
- tap streams rows with conn.stream() (#991); memory does not grow with the
  table.
- target re-emits STATE to stdout (Singer convention) after flushing so the
  bookmark is truthful.
- PyPI publication: the tag `py-vasync-X.Y.Z` publishes smartwire-async,
  smartwire-arrow and smartwire-singer together through
  `.github/workflows/pypi-publish.yml`, after the owner approves. The
  three packages have one version. Meltano Hub publication is still GATED:
  nothing there until told.

## Status — COMPLETE & live-tested (2026-07-22)
Both the NPS 7.2 lab appliance (NPS 7.2) and the NPS 11.2 lab appliance (NPS 11.2): full
tap → Singer messages → target round-trip reproduces a 3-row table incl a
NULL numeric and bool; SCHEMA/RECORD×3/STATE message shape asserted.

## Test
```bash
python3 test/live_e2e.py   # tap->target round-trip, both gens
# real use:
tap-smartwire --config tap.json | target-smartwire --config target.json
```

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
