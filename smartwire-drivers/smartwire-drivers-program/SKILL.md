---
name: smartwire-drivers-program
description: Program to give every major language a native, OS-driver-free smartwire driver for IBM® Netezza® (Perl DBD, Rust async, Java/JDBC, C#/.NET ADO.NET, Ruby+ActiveRecord, Elixir/Ecto, R DBI, Julia). Use when scoping, prioritising, or building any native smartwire driver for IBM® Netezza®. Contains the wire-protocol implementation reference (PROTOCOL.md), compiled from the published open source drivers, shared by all of them and the roadmap (ROADMAP.md). Builds on the nzpy/nzgo/nzalchemy forks.
---
# smartwire — Native Driver Programme for IBM® Netezza®

We already fixed and shipped internal drivers for Python (`nzpy`), Go
(`nzgo`) and SQLAlchemy (`nzalchemy`). This program extends that to the rest
of the ecosystem: native, pure-language drivers that need NO OS-level ODBC
install, for Java/JDBC, Rust, C#/.NET, Perl, Ruby, Elixir, R and Julia.

## Read these first
- **`PROTOCOL.md`** — the Netezza (NPS) wire-protocol implementation
  reference, compiled from the published open source drivers and observed
  server behaviour:
  handshake, client types, auth, session bootstrap, the ANALYZE trap,
  external-table data channel, dbos-tuple/LATIN9 decoding, type OIDs,
  container gotchas. This is the shared foundation every driver implements;
  it turns eight from-scratch projects into eight implementation projects.
- **`ROADMAP.md`** — per-language approach, priority tiers, effort, the
  shared-C-core option, recommended sequencing, and the non-negotiable
  acceptance bar (verify on NPS 7.2 AND NPS 11, multilingual + external
  tables + injection-safe + container-safe).

## The hard-won invariants (apply to ALL targets)
These cost real debugging in the three forks; bake them in from line one:
1. CHAR/VARCHAR are **LATIN9**, NCHAR/NVARCHAR/TEXT/JSON are UTF-8 — decode
   accordingly or you corrupt €/Š/ž/œ/Ÿ.
2. Client-side param interpolation must **double single quotes** (backslash
   is literal on NPS) — else injection + breakage.
3. The `<query> ANALYZE` describe is refused by **NPS < 11** — skip it there.
4. External-table `REMOTESOURCE` literal is **per-generation** ('odbc' on
   NPS < 11, native literal on 11+) — rewrite, gated on the server version.
5. **Probe the server version eagerly at connect**, never lazily mid-query.
6. Guard the OS-user lookup (arbitrary-UID containers) — never panic.
7. The client version string must start with the word `Release`.

## Reference implementations to cross-check
`../smartwire-python/` (Python), `../smartwire-go/driver-src/` (Go),
`../smartwire-sqlalchemy/` (SQLAlchemy) — the fork sources and wheels as
distributed here. Lab: the NPS 7.2 lab appliance (NPS 7.2.1.11), the NPS 11.2 lab appliance
(NPS 11.2.1.10), a second NPS 7.2 appliance; the lab admin login (local config only).

## Policy
Same as the driver forks: Smart Associates internal/commercial assets. When
a driver is built, ship it to its ecosystem registry under an SA identity
(or via team-skills vendoring), and it is NOT added to SMF unless SMF
itself needs that language (SMF is Python → nzpy only).

## Status
Protocol spec complete and validated. Roadmap sequenced (JDBC → Rust →
.NET → Perl → Ruby/Elixir/R/Julia). No driver started — awaiting
sequencing sign-off.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
