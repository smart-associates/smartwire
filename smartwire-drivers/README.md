# smartwire — Smart Associates Native Driver Programme for IBM® Netezza®

**Status: 2026-07-22 — 17 deliverables complete, all live-tested on NPS 7.2 AND NPS 11.2.**
Everything in this directory speaks the NPS wire protocol natively — no ODBC,
no IBM® client binaries. See `smartwire-drivers-program/` for the shared
PROTOCOL.md, ROADMAP.md and the master-key design note.

## The set

The **Origin** column is load-bearing: four of the eighteen are derivative
works of IBM code under their own upstream licences (see [`../NOTICE`](../NOTICE));
the other fourteen are clean-room implementations written from the protocol.
All four derivative components ship under Smart Associates names — no upstream
project name is used as the identity of anything shipped.

| Deliverable | Directory | Origin | What it is | Live E2E |
|---|---|---|---|---|
| **Python** — `smartwire` (alias `smartwire-python`), `import smartwire` (0.2.12) | `smartwire-python` | Fork of IBM/nzpy (Apache-2.0) | Python DB-API driver — exttab on NPS7, charset, params, injection fix | ✅ both gens |
| **SQLAlchemy** — `smartwire-sqlalchemy`, `smartwire://` (0.2.12) | `smartwire-sqlalchemy` | Fork of IBM/nzalchemy (Apache-2.0) | SQLAlchemy 2.0 dialect | ✅ both gens |
| **Go** — `github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12`, `sql.Open("smartwire", …)` (12.0.12+smart.15) | `smartwire-go` | Fork of IBM/nzgo (MIT/BSD) | Go database/sql driver | ✅ both gens |
| **In-database analytics** — `smartwire-pyida`, `import smartwire_pyida` (0.2.12) | `smartwire-pyida` | Fork of IBM/nzpyida (BSD-3-Clause) | pandas-like data frames run as SQL in the appliance, INZA wrappers; on smartwire | ✅ both gens (INZA analytics on 7.2 only: the 11.2 lab has no INZA; Analytic Executables not supported, see its README) |
| **JDBC** (`smartwirejdbc.jar`) | `smartwire-jdbc` | Clean-room | Pure-Java Type-4 driver; DBeaver auto-discovery, DatabaseMetaData, PreparedStatement, exttab, TLS | ✅ both gens |
| **Rust** (crate `smartwire`, lib `smartwire_rs`) | crate only, no installer package | Clean-room | Zero-dep crate; in-crate MD5/SHA256; TLS via OpenSSL FFI feature | ✅ both gens |
| **.NET** (`SmartAssociates.SmartWire`) | `smartwire-dotnet` | Clean-room | Pure managed ADO.NET provider | ✅ both gens |
| **Perl** | `smartwire-perl` | Clean-room | `Smart::Wire::Client` + `DBD::SmartWire` (DBI), pure Perl | ✅ both gens |
| **Ruby** | `smartwire-ruby` | Clean-room | Single-file stdlib-only driver | ✅ both gens |
| **Elixir** (`:smart_wire`) | `smartwire-elixir` | Clean-room | OTP-stdlib driver, binary pattern matching | ✅ both gens |
| **R** | `smartwire-r` | Clean-room | R package with a DBI backend; the `sw_*` functions need base R only; TLS and Kerberos through a small C file (OpenSSL, krb5); exact BIGINT/NUMERIC(38) | ✅ both gens |
| **Julia** (`SmartWire.jl`) | `smartwire-julia` | Clean-room | Stdlib + in-file MD5; TLS via libssl ccall; Int128 numerics | ✅ both gens |
| **C** (`libsmartwire`) | `smartwire-c` | Clean-room | The "libpq of Netezza": one .c/.h pair, `-DSMARTWIRE_NO_TLS` = zero deps; FFI foundation | ✅ both gens |
| **PHP** (`smart-associates/smartwire`) | `smartwire-php` | Clean-room | FFI binding over libnz (no PDO_ODBC bridge) | ✅ both gens |
| **smartwire_async** | `smartwire-python-async` | Clean-room | Async-native Python (asyncpg model), pure stdlib | ✅ both gens, concurrently |
| **smartwire_arrow** | `smartwire-arrow` | Clean-room | Arrow columnar + Polars bridge + DuckDB in-process SQL | ✅ both gens (Polars API present; lab CPU lacks AVX2) |
| **smartwire-singer** | `smartwire-singer` | Clean-room | `tap-smartwire` + `target-smartwire` (Meltano ELT) | ✅ round-trip both gens |
| **smartwire-airbyte** | `smartwire-airbyte` | Clean-room | Airbyte source + destination (full protocol + Dockerfile) | ✅ spec/check/discover/read/write both gens |

Every driver ships: full live E2E tests (`test/`), SKILL.md (build/continue
notes + gotchas), README (user-facing), and an SA-branded blog pair
(`blog.md` + `blog.html`).

## Capability matrix

Every cell below reflects something that was actually run, not intended. A blank
or ✗ is a real gap, stated rather than rounded up. Installers live in
[`installers/`](../installers/) at the repo root.

| Driver | Directory | NPS 7.x | NPS 11.x | Kerberos ⁷ | Windows SSO (no kinit) | Windows installer | macOS installer | Linux installer | Build from source |
|---|---|:--:|:--:|:--:|:--:|:--:|:--:|:--:|:--:|
| C library | `smartwire-c` | ✅ | ✅ | ✅ | ✗ | ✗ ¹ | ✅ `.pkg` | ✅ `.rpm` `.deb` | ✅ |
| JDBC | `smartwire-jdbc` | ✅ | ✅ | ✅ | ✅ ² | ✅ `.msi` | ✅ `.pkg` | ✅ `.rpm` `.deb` | ✅ |
| .NET | `smartwire-dotnet` | ✅ | ✅ | ✅ | ✅ ³ | ✅ `.msi` | ✅ `.pkg` | ✅ `.rpm` `.deb` | ✅ |
| PHP | `smartwire-php` | ✅ | ✅ | ✅ | ✗ | ✗ ¹ | ✅ `.pkg` | ✅ `.rpm` `.deb` | ✅ |
| Rust | crate only ⁴ | ✅ | ✅ | ✅ | ✗ | — | — | — | ✅ |
| Python (DB-API) | `smartwire-python` | ✅ | ✅ | ✅ | ✗ | — | — | — | ✅ |
| Python (async) | `smartwire-python-async` | ✅ | ✅ | ✅ | ✗ | — | — | — | ✅ |
| SQLAlchemy | `smartwire-sqlalchemy` | ✅ | ✅ | ✅ ⁵ | ✗ | — | — | — | ✅ |
| Arrow / ADBC | `smartwire-arrow` | ✅ | ✅ | ✅ ⁵ | ✗ | — | — | — | ✅ |
| Singer tap/target | `smartwire-singer` | ✅ | ✅ | ✅ ⁵ | ✗ | — | — | — | ✅ |
| Airbyte connector | `smartwire-airbyte` | ✅ | ✅ | ✅ | ✗ | — | — | — | ✅ |
| Julia | `smartwire-julia` | ✅ | ✅ | ✅ | ✗ | — | — | — | ✅ |
| Ruby | `smartwire-ruby` | ✅ | ✅ | ✅ | ✗ | — | — | — | ✅ |
| Go | `smartwire-go` | ✅ | ✅ | ✗ ⁶ | ✗ | — | — | — | ✅ |
| R | `smartwire-r` | ✅ | ✅ | ✅ | ✗ | — | — | — | ✅ |
| Perl | `smartwire-perl` | ✅ | ✅ | ✗ ⁶ | ✗ | — | — | — | ✅ |
| Elixir | `smartwire-elixir` | ✅ | ✅ | ✗ ⁶ | ✗ | — | — | — | ✅ |

`—` = no installer by design: these are single-file or package-manager drivers,
where downloading one file and importing it is genuinely simpler than an
installer. Every driver can be built from source.

¹ **No Windows installer for the C library or the PHP binding.** The C source is
POSIX-only (unconditional `netdb.h`, `sys/socket.h`, `unistd.h`, no `_WIN32`
guards), so there is no Windows DLL to ship, and PHP is an FFI binding over it.
Porting the socket layer to Winsock is real transport work
([issue #7](https://github.com/smart-associates/smartwire/issues/7)).

² **JDBC Windows SSO works even under Credential Guard**, via a bundled Win32
SSPI helper — no `kinit`, no registry change, no MIT Kerberos. Proven end to end
in DBeaver on a Credential Guard host. See
[`smartwire-jdbc/blog-windows-sso.md`](smartwire-jdbc/blog-windows-sso.md) for
why pure Java cannot do this alone.

³ **.NET gets Windows SSO for free** through `NegotiateAuthentication` (SSPI),
with no configuration at all — the LSA does the crypto, so no session key is
needed in user-mode memory. On a Credential Guard estate this is the least-effort
path to zero-touch SSO.

⁴ **Rust ships as a crate, not as an installer package.** The shared library the crate builds exports no C symbols, so no rpm, deb, pkg or msi carries it (issue #784). Use a Cargo path or git dependency. C programs use the `smartwire` C package.

⁵ Inherited from the Python driver rather than implemented separately, and
confirmed by running these packages, not by assuming inheritance.

⁷ **Kerberos ✅ marks are now live-proven on BOTH NPS 7.2 and NPS 11.2** (as
of 2026-07-30 — 11.2 had no Kerberos configuration at all before that date,
so earlier claims of NPS 11.2 Kerberos coverage in this repo were aspirational
for that generation specifically; see
[`smartwire-drivers-program/PROTOCOL.md`](smartwire-drivers-program/PROTOCOL.md)
and [`packaging/proof/transcripts/kerberos-nps11.log`](../packaging/proof/transcripts/kerberos-nps11.log)
for the per-driver auth code taken and the client-type sweep on both
generations. C, Rust, Python and (from 0.2.7, #107) JDBC and .NET announce
CLIENT_TYPE=ODBC(2) and are offered legacy KRB5(2) on both generations, with
a verified AP-REP. Client type 3 gets GSS(7), which NPS 7.2 and 11.2 end
without an AP-REP, so the server never proves its identity there. JDBC and
.NET keep their GSS(7) path for a server that offers it, and rewrite
`REMOTESOURCE 'jdbc'`/`'dotnet'` to `'odbc'`. Arrow's convenience
`fetch_arrow()`/`fetch_arrow_async()` helpers do not expose a `kerberos`
kwarg — only the lower-level `connect()` passthrough does, and that is what
was tested.

⁶ **Kerberos deliberately unsupported**, with the reason documented in each
driver's README: reaching GSSAPI would mean adding a dependency or a C compile
step to a driver whose entire value is having neither. Base R cannot call a C
function taking struct-by-pointer arguments without compiled glue (the R driver
has that glue and Kerberos since #988); core Perl has
no FFI; Elixir needs a NIF or Port; Go needs cgo, which would force a C toolchain
on every consumer and break the static cross-compile. An honest "unsupported"
beats four drivers claiming Kerberos that do not deliver it.

**Known limitations across the board:** the installers are **unsigned** in v1
(SmartScreen and Gatekeeper will warn; WDAC/AppLocker may refuse outright —
[#10](https://github.com/smart-associates/smartwire/issues/10)); TLS is compiled out of
the Windows and macOS builds of the C library because neither platform ships a
linkable OpenSSL; and certificate verification (`ssl_verify` = none|ca|full,
audited driver by driver in the 2026-09 security review) is implemented in
**C, Rust, Go (`sslmode`), JDBC, .NET, smartwire_async, Ruby, Perl, Elixir,
Julia and R** (R: the installed package on Linux and macOS). It is NOT available in: **smartwire-python** (the nzpy-derived fork —
use `ssl.ca_certs` for chain pinning; no hostname check) and therefore
**smartwire-sqlalchemy**; **PHP** (the FFI binding does not yet expose the C
API's `smartwire_connect_opts`); and the **arrow / singer /
airbyte** integrations do not yet plumb it through
([#13](https://github.com/smart-associates/smartwire/issues/13)). Where it is
missing, treat the transport as at best encrypted but unauthenticated.

**Other known limits (release 0.2.9):**

- **Elixir has no guard process for cancel.** The socket belongs to the process
  that called `connect/1`. If that process, or a process that runs a statement,
  is killed during a query, the socket closes under the query. An NPS 7.2 system
  then restarts. Call `SmartWire.cancel(conn)` or `SmartWire.close(conn)` from
  another process.
- **The .NET query timeout uses a thread-pool timer.** Under thread-pool
  starvation the timer can fire late. It never cancels the wrong statement.
- **A failed unload still receives the data.** The driver reads the rest of the
  data stream and discards it, so the connection stays in step. A large failed
  unload therefore still costs the transfer.
- **No post-quantum key exchange.** Today's appliances accept TLS 1.2 only, so
  no driver can use a post-quantum key exchange with them. See
  [`../docs/security/tls-and-post-quantum.md`](../docs/security/tls-and-post-quantum.md).

**TLS certificates — read this before turning verification on.** Appliances ship
a certificate that **expired years ago** (2008 on 7.x, 2025 on 11.x), served from
a kit template that `nzstart` restores on every start, so verified TLS is
impossible against an untouched appliance. The drivers are built to work anyway:
**verification is opt-in and off by default**, deliberately and permanently, so a
broken appliance default can never stop you connecting. When you do want the
stronger guarantee, [`TLS-CERTIFICATES.md`](TLS-CERTIFICATES.md) covers generating
a replacement safely, the full rotation procedure, and how to prove verification
is actually happening rather than being silently ignored.

**External-table files and `local_data_dir`.** The appliance names the client
file for each external-table load, unload and log transfer. With
`local_data_dir` (`localDataDir`, `LocalDataDir`) set, a driver refuses any such
path outside that directory, and it opens the file so that a symbolic link or a
swapped directory cannot move a write outside it. Writing below a
**subdirectory** of `local_data_dir` needs a descriptor walk (`openat`). Where a
platform has none, the driver refuses that write; a file directly in
`local_data_dir` always works
([#122](https://github.com/smart-associates/smartwire/issues/122)):

| Driver | Write below a subdirectory of `local_data_dir` |
|---|---|
| C, PHP, Julia, Python, Python async | allowed on every platform (`openat` walk) |
| Rust | allowed on Linux and macOS; refused on the BSDs and Windows |
| Go | allowed on Linux, and on macOS and the BSDs with Go 1.24 or later; refused on Windows and with an older Go |
| JDBC | allowed on Linux (SecureDirectoryStream); refused on macOS and Windows |
| .NET | allowed on Linux; refused on macOS and Windows |
| Perl, Ruby | allowed where `/proc/self/fd` exists (Linux); refused elsewhere |
| Elixir | refused on every platform (Erlang has no `openat`) |
| R | not contained against a swapped directory; accepted limit ([#51](https://github.com/smart-associates/smartwire/issues/51)) |

## What we tested

[`../docs/what-we-tested.md`](../docs/what-we-tested.md) is the overview of what
we checked across the drivers, area by area, with the test files and the live
transcripts that back each statement, and the commands to run the tests
yourself. The posts in [`../docs/articles/`](../docs/articles/) go into detail
for the Python, JDBC, Go, SQLAlchemy and pyida drivers.

## Release 0.2.8

Release 0.2.8 changes these things for customers.

**TLS**

- Every driver with TLS offers TLS 1.2 or later only. OpenSSL security level 0
  is gone. The R driver has no TLS: base R sockets cannot do it, so it refuses
  security levels 2 and 3. Both NPS 7.2 and NPS 11.2 accept this setting.
- NPS 7.x may need `enable_tls_v12 = true` in `postgresql.conf`. If a server
  refuses the protocol version, the error names the fix: "set enable_tls_v12 =
  true in postgresql.conf (NPS 7.x) and restart". If a server answers with
  bytes that are not TLS, the error says to check the host and port.
- NPS 7.2 negotiates static RSA (`AES256-SHA256`), which has no forward
  secrecy. NPS 11.2 negotiates ECDHE. Each driver with TLS logs one warning for each
  connection that has no forward secrecy. The option `require_forward_secrecy`
  refuses such a session before any login byte. It also refuses a cleartext
  session.
- JDBC on a JDK that disables `TLS_RSA_*` (Temurin and most JDKs other than
  RHEL OpenJDK) cannot use TLS to NPS 7.x. The error names the fix. Start the
  JVM with `-Djava.security.properties=<file>`. See the JDBC README and
  [`TLS-CERTIFICATES.md`](TLS-CERTIFICATES.md).
- `smartwire-python` now connects with TLS to NPS 7.2 on stock Python 3.10 and
  later (#202).

**Cancel and close**

- Every driver that has cancel or timeout now cancels the query and drains the
  reply before it closes the socket (#188). A close during a running query
  restarts an NPS 7.2 system. Elixir has a limit: see above.

**Transactions and results**

- Transactions are real in `smartwire-python` and `smartwire-sqlalchemy`
  (#146, #154, #157), in JDBC (#140), in Go (#152) and in .NET (#155).
- Multi-statement SQL returns every result set in `smartwire-python` (#154)
  and JDBC (#150). In C, `smartwire_query_multi` and `smartwire_next_result`
  return every result, and an empty or multi-statement string no longer
  desyncs the connection (#153). JDBC returns server notices through
  `getWarnings()` (#151). PHP exposes multi-result, notices and transaction
  status (#175).

**Python packages**

| Package (PyPI) | Version | IBM base |
|---|---|---|
| `smartwire` | 0.2.12 | nzpy 1.17.6 (commit 76434bb) |
| `smartwire-python` (alias of `smartwire`) | 0.2.12 | none, no code |
| `smartwire-sqlalchemy` | 0.2.12 | nzalchemy master a844fbe (after 11.1.1) |
| `smartwire-pyida` | 0.2.12 | nzpyida 1.2 (commit 3d889d0) |

From 0.2.12 (#941) the Python packages carry the SmartWire release number;
before, they had `+smart.N` local versions, which PyPI refuses. The code of
0.2.12 is the code of `1.17.6+smart.69`, `11.1.1+smart.23` and `1.2+smart.20`.

## Blog links (share format)

```
https://github.com/smart-associates/smartwire/blob/main/smartwire-drivers/<dir>/blog.md
```
for each `<dir>` above (all 17 have one).

## The settings (programme rules — do not drift)

1. **The universal client type**: every driver announces a "blessed" client type in the
   HSV2 handshake (2=odbc or 3=jdbc/dotnet) → one code path on NPS 7 AND 11;
   external-table SQL uses the matching `REMOTESOURCE 'odbc'|'jdbc'` literal.
2. **Test-everything bar**: no deliverable is "done" without a live E2E on
   BOTH lab generations — one NPS 7.2 appliance (MD5 login) and one NPS 11.2
   system (SHA-256), DEVELOPMENT db. Clean up test tables. Addresses come from
   the environment, never hardcoded: see SMARTWIRE_TEST_HOSTS.
3. **Publication gate**: team-skills GitHub is "our premises" — push freely.
   NOTHING goes outside it (Maven Central, crates.io, PyPI, CPAN, RubyGems,
   hex.pm, Packagist, NuGet, Airbyte registry, Docker Hub, CRAN, Julia
   registry) until explicitly approved. Blogs say "coming soon".
4. **Everything commented and clear** — these will be open-sourced to promote
   the company.
5. Protocol truth lives in `smartwire-drivers-program/PROTOCOL.md`;
   per-driver gotchas live in each SKILL.md. Cross-cutting security-hardening
   backlog (opt-in TLS verification, exttab path allowlist) is in ROADMAP.md
   — if applied, apply to ALL drivers together.

## What remains (infra-gated — see ROADMAP.md "Delivery status")

R2DBC (genuine Netty reactive rewrite), Kafka Connect, NiFi processors,
dagster-netezza / Airflow provider, Metabase driver (Clojure), Superset
EngineSpec, WebAssembly build. Each needs a runtime we didn't have in the
dev lab (or, for R2DBC, is a project-sized effort) — build when the runtime
is available rather than shipping untested code.

---
Smart Associates Limited · smartwire-support@smart.associates · smart-associates.biz

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
