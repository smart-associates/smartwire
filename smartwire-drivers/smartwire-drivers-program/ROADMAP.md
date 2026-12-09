# Netezza Native Drivers — Program Roadmap

Goal: give every major language ecosystem a native, OS-driver-free way to
talk to Netezza, the way we already have for Python (nzpy), Go (nzgo) and
SQLAlchemy (nzalchemy). Each driver implements the wire protocol in
`PROTOCOL.md` — that spec is the shared foundation and the reason this is a
finite program rather than eight from-scratch protocol-mapping efforts.

## Reality check on scale
These are **greenfield native drivers**, not forks of existing code. Each
is a substantial build (handshake + auth + dbos-tuple decoding + type
system + external tables + the language's DB-API idioms + tests against
both NPS generations), delivered in tested increments (connect → query →
params → types → external tables), not one drop. Two things make it
tractable rather than eight from-scratch efforts: (1) the universal client type
below removes all the per-generation quirks, and (2) our nzpy/nzgo forks
are working, line-by-line references for the handshake, auth and dbos
decode. Every driver is validated against the lab matrix (NPS 7.2 + NPS 11)
before it ships, same bar as the three forks.

**Sequencing approved (operator): build in the recommended order, JDBC
first.**

## ★ The universal client type (verified live) — build every driver this way
Announce the client as **ODBC (CLIENT_TYPE = 2)** in the handshake and
always use `REMOTESOURCE 'odbc'`. NPS treats ODBC as a trusted client on
NPS 7 AND NPS 11, so external tables, the prepared-statement describe, and
decoding all work through ONE code path — no server-version detection, no
literal rewriting, no ANALYZE skip. This is the biggest single
simplification in the program; it turns the per-generation quirks into a
non-issue for every new driver. (Proven by forcing the client type in nzgo
against both lab appliances.)

## Shared reuse across all targets
- `PROTOCOL.md` — the wire spec.
- Our three reference drivers to cross-check byte-level behaviour.
- Common must-haves inherited from the fork lessons: LATIN9 CHAR/VARCHAR
  decode, quote-doubling param escaping, NPS-version-gated ANALYZE skip +
  REMOTESOURCE rewrite, eager version probe, container-safe user lookup,
  library-grade logging.

## Priority tiers

### Tier 1 — biggest ecosystem gap, highest adoption
**1. Java / JVM — clean-room JDBC driver → Maven Central.**
The largest gap: DBeaver, Trino, Spark, Flink, Spring Boot all need a JDBC
driver and today force a manual `nzjdbc.jar` from IBM. A published,
open-source `Type 4` (pure-Java) JDBC driver unlocks the entire JVM/Scala
enterprise world out-of-the-box.
- Approach: pure Java, no JNI. Implement `java.sql.Driver`/`Connection`/
  `PreparedStatement`/`ResultSet` over the protocol. Reuse HikariCP-friendly
  connection semantics.
- Effort: **high** (JDBC surface is large). Highest strategic value.
- Ecosystem win: Maven Central coordinate → `SELECT`-anywhere.

**2. Rust — async pure-Rust driver (`tokio-netezza` style).**
Rust owns modern data engineering (Arrow, Polars, DataFusion). No native
driver exists. A zero-copy, memory-safe, async driver is a natural fit for
Netezza's high-speed ingest/external-table strengths.
- Approach: `tokio` async I/O, `sqlx`-compatible or standalone; zero-copy
  dbos-tuple parsing; first-class external-table streaming.
- Effort: **moderate-high**. High adoption among new ETL tooling.

### Tier 2 — high value, contained surface
**3. C# / .NET — managed ADO.NET provider (`Netezza.Data.SqlClient`).**
Pure-C# `DbConnection`/`DbCommand`/`DbDataReader` + an EF Core provider.
Frees .NET from ODBC/OleDb wrappers; enables Entity Framework Core.
- Effort: **moderate-high** (ADO.NET + optional EF Core provider).

**4. Perl — `DBD::Netezza` (native DBI driver).**
Perl shops currently stack `DBD::ODBC` + the IBM ODBC driver. A native DBI
driver (pure-Perl socket, or C/XS for speed) removes the OS-level ODBC
install entirely.
- Approach: start pure-Perl (`IO::Socket` + `DBI` skeleton) for portability;
  add XS later only if profiling demands it.
- Effort: **moderate**. Contained DBI surface; strong "no ODBC" story.

### Tier 3 — framework/data-science adapters (thinner, ride on a Tier-1/2 core)
**5. Ruby — `netezza-ruby` gem + ActiveRecord adapter.**
Pure-Ruby socket driver + an ActiveRecord adapter for Rails analytical
apps. Replaces `ruby-odbc`.
- Effort: **moderate** (gem) + **moderate** (AR adapter).

**6. Elixir — Ecto adapter (+ a `DBConnection` backend).**
Elixir/Erlang for high-concurrency; no Netezza Ecto adapter exists. Build a
`DBConnection`-based protocol backend, then the Ecto adapter on top.
- Effort: **moderate-high** (DBConnection behaviour + Ecto).

**7. R — `RNetezza` DBI package.**
Data scientists fight ODBC config across OSes. A native `DBI` backend
(via `cpp11`/`Rcpp` wrapping a small C core, or pure-R sockets) → 
`install.packages("RNetezza")` and connect, no OS ODBC.
- Effort: **moderate**. Could wrap a shared C core (see below).

**8. Julia — `Netezza.jl` (DBInterface.jl).**
Native Julia `DBInterface.jl` implementation. Same "skip ODBC" win for the
scientific-computing crowd.
- Effort: **moderate**.

## Force-multiplier option: a shared C core
Tiers 2–3 (C#/Perl/R/Julia/Ruby) could each wrap a single small **C
library** that implements the protocol once (handshake, auth, dbos decode,
external tables), exposing a thin C ABI. Then Perl-XS, R-cpp11, Julia-ccall,
Ruby-FFI and .NET-P/Invoke all bind to it. Trade-off: reintroduces a native
build/dependency (the very thing we're removing for some ecosystems), so
pure-language is preferred where the ecosystem values zero-dependency
installs (Rust, JVM, Go already pure). Decide per target.

## Recommended sequencing
1. **JDBC** — biggest strategic unlock; do it first, pure-Java.
2. **Rust** — fastest-growing ecosystem, clean async design.
3. **.NET** — large enterprise base, contained surface.
4. **Perl** — quick "no ODBC" win, small surface.
5. **Ruby / Elixir / R / Julia** — as demand/opportunity dictates; consider
   the shared-C-core multiplier for the data-science trio.

## Non-negotiable acceptance bar (every driver)
- Connect + query + `?` params on **NPS 7.2 AND NPS 11** (lab the NPS 7.2 lab appliance +
  the NPS 11.2 lab appliance).
- Multilingual round-trip (Cyrillic/Arabic/Hebrew/CJK/Danish/emoji) byte-
  exact, incl. the LATIN9 CHAR/VARCHAR case.
- External-table unload + reload on both generations.
- Injection-safe parameter escaping (hostile-input test).
- Container-safe (arbitrary UID) connect.
- Published to the ecosystem's registry (Maven Central / crates.io /
  NuGet / CPAN / RubyGems / Hex / CRAN / Julia registry) under a Smart
  Associates identity, or shipped via the team-skills vendoring pattern.

## Status
- Protocol spec (`PROTOCOL.md`) complete and validated, incl. the universal client type.
- Sequencing approved. **In progress: #1 JDBC** (`smartwire-jdbc`).
- Not started: Rust, .NET, Perl, Ruby, Elixir, R, Julia.

---

## Phase 2 — expanded roadmap (user directive, 2026-07-22)

After the original 8 language drivers, build these (1-by-1, same bar:
live E2E both gens, universal client type, injection-safe params, exttab where
applicable, SA blog pair, publication gated to team-skills only):

### 2.1 Reactive & async frontier
- **r2dbc-netezza** (Java/Kotlin): non-blocking R2DBC driver for Spring
  WebFlux / Kotlin coroutine stacks — JDBC is inherently blocking; this
  modernises high-concurrency JVM deployments. Reuse the JDBC driver's
  protocol layer with an NIO/event-loop transport.
- **async-native Python** (asyncpg-style): PEP-249 nzpy is synchronous;
  an asyncio-native driver (FastAPI/Quart) streams Netezza data into
  async web APIs without thread-pool bottlenecks.

### 2.2 Next-gen OLAP & data engineering
- **DuckDB native scanner extension**: speak the NPS wire protocol from
  inside DuckDB so engineers query Netezza straight into local memory/
  files, bypassing client wrappers.
- **Arrow Flight SQL / Polars native I/O**: pull Netezza data directly
  into Arrow columnar memory (skip row-by-row serialisation tax) to
  accelerate Polars/dataframe pipelines. Rust driver is the natural base.
- **Kafka Connect source/sink (+ Flink)**: real-time streaming connector
  using external-table bulk load under the hood for throughput.

### 2.3 Web, edge, legacy giants
- **PHP PDO_NETEZZA**: native driver (FFI to libnz or pure PHP) freeing
  Laravel/Symfony from the PDO_ODBC bridge.
- **WebAssembly build**: compile a pure wire-protocol driver to Wasm for
  edge compute (Cloudflare Workers) and browser admin panels.

### 2.4 Foundational C/C++
- **libnz**: open-source C/C++ library speaking the protocol natively —
  the libpq of Netezza. Foundation for PHP/Lua/Nim/legacy FFI bindings
  so nobody reinvents the wire protocol again.

Recommended build order: libnz (2.4, unblocks PHP+Wasm+FFI) → async
Python → R2DBC → DuckDB → Arrow/Polars → Kafka Connect → PHP (over
libnz) → Wasm.

---

## Phase 3 — ecosystem glue (user directive, 2026-07-22 evening)

Make Netezza a first-class citizen in 2026 data-engineering architectures:
plugins/extensions/dialects on top of the foundational drivers.

### 3.1 Modern data movement & ingestion (ELT)
- **Airbyte source + destination connectors**: native Netezza destination
  lets teams pipe hundreds of SaaS APIs (Salesforce, Stripe, Zendesk)
  straight into Netezza with zero code.
- **Meltano (Singer) tap-netezza + target-netezza**: lightweight code-first
  CLI ELT for the Singer ecosystem.
- **Apache NiFi processors** (PutNetezza / QueryNetezza): visual enterprise
  flow ingestion using external-table bulk load under the hood.

### 3.2 Orchestration & data lineage
- **dagster-netezza**: software-defined assets — represent Netezza tables/
  matviews as code with observability + dependency tracking.
- **Airflow provider modernisation**: verify/expand
  apache-airflow-providers-netezza (nzpy-based) with operators for
  Netezza-specific admin (groom, genstats, external-table loads in DAGs).

### 3.3 Open-source BI & analytics UI
- **Metabase custom driver** (Clojure plugin over our JDBC driver):
  translate the visual Question Builder into exact Netezza SQL.
- **Apache Superset engine spec**: dedicated Netezza EngineSpec on top of
  nzalchemy so time-grain filtering / meta queries / aggregations compile
  perfectly.

### 3.4 Streaming
- **Kafka Connect sink/source** (also listed in phase 2): micro-batch
  high-throughput events into Netezza via external tables.

Sequencing note: phase-3 items build ON the phase-1 drivers (JDBC →
Metabase/Kafka/NiFi; nzalchemy → Superset/Meltano/Airbyte/Dagster/Airflow),
so they can interleave with phase 2 as each foundation lands.

---

## Security hardening backlog (cross-cutting, apply to ALL drivers uniformly)

Flagged by automated push review on aionetezza 2026-07-22; these are
deliberate design choices shared by all 10 drivers + libnz (matching IBM's
own clients / nzpy / nzgo), NOT one-off bugs. If hardened, change every
driver together to preserve "one behaviour, N languages":

1. **TLS verify-none** — appliances ship self-signed certs; security_level
   2/3 is for wire encryption of an in-perimeter session. FUTURE: optional
   opt-in verification (`ssl_verify=True` + cafile pinning), default
   remaining permissive to match reference clients, `ssl_legacy` flag for
   the SECLEVEL=0 needed by NPS 7's weak certs.
2. **External-table local file path** comes from the caller's OWN
   DATAOBJECT/EXTERNAL SQL echoed by the authenticated appliance — not
   attacker-controlled under the normal trust model. FUTURE: optional
   `local_data_dir` allowlist (realpath containment, reject ../ and
   absolute escapes) for defence-in-depth against a compromised appliance.


---

## Delivery status (2026-07-22 — end of marathon session)

DONE & live-tested on NPS 7.2 + 11.2, pushed to team-skills/smartwire-drivers/:
- Drivers: JDBC, Rust, .NET, Perl, Ruby, Elixir, R, Julia (+ earlier
  nzpy/nzalchemy/nzgo forks)
- libnz (C foundation) + PHP (FFI over libnz)
- aionetezza (async Python)
- netezza-arrow (Arrow/Polars/DuckDB)
- netezza-singer (tap + target, Meltano ELT)
- netezza-airbyte (source + destination)

REMAINING — each needs test infrastructure NOT available in the dev lab, so
building them here would mean shipping UNTESTED code (violates the project's
test-everything rule). Grouped by what each needs to verify:

- **R2DBC (reactive Java)**: not a stub — a genuine non-blocking rewrite on
  Netty (JDBC is blocking; wrapping it in a threadpool defeats R2DBC). Large
  effort; Maven reachable so buildable, but a real project of its own.
- **Kafka Connect sink/source**: needs a running Kafka + Connect cluster to
  test. Connector classes reuse our JDBC/exttab; assembly + a Kafka runtime.
- **Apache NiFi processors** (Put/QueryNetezza): needs a running NiFi.
- **dagster-netezza / Airflow provider**: thin resource/hook/operator wrappers
  over our drivers; only meaningfully testable inside a running Dagster/
  Airflow (both pip-installable but heavy).
- **Metabase driver** (Clojure): needs Metabase + a Clojure/lein build.
- **Superset EngineSpec**: Python class contributed to Superset; testable
  only inside Superset (needs the nzalchemy dialect + a running Superset).
- **WebAssembly build**: browsers/edge can't open raw TCP; needs a WASI
  socket runtime (wasmtime) or a JS socket shim + emscripten (not installed).

Recommendation: tackle these when their runtime is available (or explicitly
accept build-without-live-test for a given one). Airbyte-platform,
Meltano-hub etc. registration is the publication step, still GATED.

---

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
