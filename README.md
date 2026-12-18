# smartwire — native drivers for IBM® Netezza®

A family of database drivers that speak the NPS wire protocol directly — no
ODBC layer, no vendor client install. One protocol, implemented natively in
each language, verified live against real appliances.

Fifteen of the nineteen are clean-room implementations written from the
protocol. The remaining four — the Python driver, the SQLAlchemy dialect, the
Go driver and the in-database analytics library — are **derivative works of
IBM code**, not clean-room: they are maintained forks under their own upstream
licences. Which is which is stated
per row in [`smartwire-drivers/README.md`](smartwire-drivers/README.md), and
the full inventory is in [`NOTICE`](NOTICE).

## Install from a package registry

These packages are published. Each row was checked by an install from the registry and a live query on NPS 7.2 and NPS 11.2.

| Driver | Registry | Package | Install |
|---|---|---|---|
| JDBC | [Maven Central](https://central.sonatype.com/artifact/biz.smart-associates/smartwire-jdbc) | `biz.smart-associates:smartwire-jdbc` | Maven: `<groupId>biz.smart-associates</groupId>` `<artifactId>smartwire-jdbc</artifactId>` |
| Python (DB-API) | [PyPI](https://pypi.org/project/smartwire/) | `smartwire` | `pip install smartwire` |
| SQLAlchemy dialect | [PyPI](https://pypi.org/project/smartwire-sqlalchemy/) | `smartwire-sqlalchemy` | `pip install smartwire-sqlalchemy` |
| In-database analytics (pyida) | [PyPI](https://pypi.org/project/smartwire-pyida/) | `smartwire-pyida` | `pip install smartwire-pyida` |
| Python native row decoder (optional) | [PyPI](https://pypi.org/project/smartwire-speedups/) | `smartwire-speedups` | `pip install smartwire-speedups` |
| Python asyncio | [PyPI](https://pypi.org/project/smartwire-async/) | `smartwire-async` | `pip install smartwire-async` |
| Arrow, Polars and DuckDB | [PyPI](https://pypi.org/project/smartwire-arrow/) | `smartwire-arrow` | `pip install smartwire-arrow` |
| Singer tap and target | [PyPI](https://pypi.org/project/smartwire-singer/) | `smartwire-singer` | `pip install smartwire-singer` |
| Go | [pkg.go.dev](https://pkg.go.dev/github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12) | `github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12` | `go get github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12` |
| Rust | [crates.io](https://crates.io/crates/smartwire) | `smartwire` | `cargo add smartwire` |
| .NET | [NuGet](https://www.nuget.org/packages/SmartAssociates.SmartWire) | `SmartAssociates.SmartWire` | `dotnet add package SmartAssociates.SmartWire` |
| Node.js | [npm](https://www.npmjs.com/package/smartwire) | `smartwire` | `npm install smartwire` |
| Ruby | [RubyGems](https://rubygems.org/gems/smartwire) | `smartwire` | `gem install smartwire` |
| Elixir | [Hex](https://hex.pm/packages/smart_wire) | `smart_wire` | `{:smart_wire, "~> 0.2.15"}` in `deps` |
| R | [r-universe](https://smart-associates.r-universe.dev/smartwire) | `smartwire` | `install.packages("smartwire", repos = c("https://smart-associates.r-universe.dev", "https://cloud.r-project.org"))` |
| PHP | [Packagist](https://packagist.org/packages/smart-associates/smartwire) | `smart-associates/smartwire` | `composer require smart-associates/smartwire` |

`smartwire-python` on [PyPI](https://pypi.org/project/smartwire-python/) is an alias that installs `smartwire`.

The PHP package needs `ext-ffi` and libsmartwire 0.2.12 or later. Composer installs PHP code only: get libsmartwire from the `smartwire` package in the [installers](installers/README.md).

The other drivers install from the [installers](installers/README.md) or from their folder in [`smartwire-drivers/`](smartwire-drivers/). This table gets a row when a driver reaches its registry.

## Quick start

```python
import smartwire

# Placeholder host, user and password: use your own.
conn = smartwire.connect(host="nps.example.com", port=5480, database="SYSTEM",
                         user="myuser", password="mypassword")
cur = conn.cursor()
cur.execute("SELECT 1")
print(cur.fetchone())
conn.close()
```

Install with `pip install smartwire`. The other drivers are in the table above and in [`smartwire-drivers/`](smartwire-drivers/).

## Supported versions

Appliances: NPS 7.2 and NPS 11.x. Language floors, from the manifest of each driver:

| Driver | Minimum |
|---|---|
| Python, async, Arrow, Singer, pyida | Python 3.9 (`requires-python`) |
| JDBC | Java 11 (`maven.compiler.release`) |
| Go | Go 1.26 (`go.mod`) |
| .NET | net8.0, net10.0 and net11.0 (target frameworks) |
| Node.js | Node 18 (`engines`) |
| Ruby | Ruby 3.0 (`required_ruby_version`) |
| PHP | PHP 8.0 with `ext-ffi` (`composer.json`) |
| Julia | Julia 1.10 (`compat`) |
| Elixir | Elixir 1.14 (`mix.exs`) |
| R | R 4.0.0 (`DESCRIPTION`) |
| Rust | edition 2021, Rust 1.82 (`rust-version`) |
| Perl | The repository states no minimum version. |

## Not yet in a registry

| Driver | State |
|---|---|
| Perl | CPAN publication is pending. |
| Julia | General registry registration is pending. |
| Airbyte connector | The Airbyte connector registry has no entry yet. |
| Sequel adapter | The gem `sequel-smartwire` is not published yet. |
| C library | It ships in the [installers](installers/README.md), not in a registry. |

## Project files

[SECURITY.md](SECURITY.md) · [CONTRIBUTING.md](CONTRIBUTING.md) · [CHANGELOG.md](CHANGELOG.md) · [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) · Support: smartwire-support@smart.associates

## DBeaver plug-in

Use this plug-in until DBeaver includes the SmartWire driver itself. It adds the driver entry **SmartWire (Netezza)** with the SmartWire icons. DBeaver then downloads the driver jar from Maven Central. The plug-in does not change the built-in Netezza driver or existing connections.

> **Not for the Microsoft Store version of DBeaver.** Windows keeps the program folder of a Store app read-only, and the plug-in install writes into it. With the Store version, use the JDBC installer `windows-smartwire-jdbc-*.msi` from [installers](installers/README.md) and the [DBeaver guide](smartwire-drivers/smartwire-jdbc/DBEAVER.md).

You need DBeaver CE 26.3 or later, installed from the zip, the tar.gz or the installer of dbeaver.io.

### Install

1. Download [`smartwire-dbeaver-0.2.15.v20261213221058.zip`](https://smartassociates.gateway.scarf.sh/smartwire-dbeaver/0.2.15/smartwire-dbeaver-0.2.15.v20261213221058.zip) from the [release page](https://github.com/smart-associates/smartwire/releases/tag/dbeaver-plugin-v0.2.15).
2. In DBeaver, select **Help > Install New Software...**.
3. Click **Add...**, then **Archive...**, and select the downloaded file. Click **Add**.
4. Tick **SmartWire**. Click **Next**, then **Next** again.
5. Select **I accept the terms of the license agreement**. Click **Finish**.
6. If the dialog **Trust Authorities** opens, tick the listed site and click **Trust Selected**.
7. In the dialog **Trust Artifacts**, tick the row **Unsigned** and click **Trust Selected**. The plug-in is not signed.
8. Click **Restart Now**.

### Connect

1. Select **Database > New Database Connection**.
2. Type `smartwire` in the search field, select **SmartWire (Netezza)** and click **Next**.
3. Type the host, the database, the user name and the password. The default port is 5480.
4. Click **Test Connection ...**. The first time, DBeaver asks to download the driver files. Click **Download**.

For Kerberos, leave the password empty and read the [DBeaver guide](smartwire-drivers/smartwire-jdbc/DBEAVER.md).

### Uninstall

1. Delete the connections that use **SmartWire (Netezza)**.
2. Select **Help > Installation Information**, tab **Installed Software**.
3. Select **SmartWire (Netezza)**, click **Uninstall...**, then **Finish**, then **Restart Now**.

The steps for an install without the user interface are in [`packaging/dbeaver-plugin/README.md`](packaging/dbeaver-plugin/README.md).

## What's here

| Directory | Contents |
|---|---|
| [`smartwire-drivers/`](smartwire-drivers/) | The drivers — one directory per language/connector, each with its own README, tests, and build notes. Start at [`smartwire-drivers/README.md`](smartwire-drivers/README.md) for the status matrix. |
| [`packaging/`](packaging/) | The manifest-driven installer generator (`.rpm` / `.deb` / `.msi` / `.pkg`), payload verifier, and publish tooling. |
| [`installers/`](installers/) | Prebuilt, payload-verified installers for Linux, Windows and macOS — download one directly, no build toolchain needed. See [`installers/README.md`](installers/README.md). |
| [`docs/`](docs/) | Operational guides, incl. [rotating the appliance TLS certificate](docs/nps-server-certificate-rotation.md). |

## Security

Client-side literal NUL-byte rejection and injection-safe parameter escaping
are implemented in **every** driver (re-audited 2026-09, including the two
IBM-derived forks). Optional TLS certificate verification (`ssl_verify` /
`sslVerify` = `none` | `ca` | `full`) and external-table local-path
containment are implemented in **most but not all** drivers — the per-driver
capability matrix in
[`smartwire-drivers/README.md`](smartwire-drivers/README.md) is the audited
source of truth. Notably, Elixir refuses every write below a subdirectory of
`local_data_dir`, and R is not contained against a swapped directory. The
matrix also shows which drivers verify certificates. When a driver is asked for
`security_level=3` ("only secured"), every driver now fails closed if the
server — or an on-path attacker — answers that TLS is unavailable. Kerberos
(GSSAPI) authentication is supported where the language allows it. See each
driver's README.

**TLS in release 0.2.8:** every driver that supports TLS offers TLS 1.2 or
later only, and none uses OpenSSL security level 0. The R driver gets TLS
from compiled code that links OpenSSL; a build without OpenSSL refuses every
TLS setting.
NPS 7.x needs `enable_tls_v12 = true` in `postgresql.conf`. NPS 7.2 sessions
have no forward secrecy: each driver with TLS logs one warning, and `require_forward_secrecy` refuses them. The JDBC driver on a
JDK that disables `TLS_RSA_*` needs a security-properties file for NPS 7.x.
See [`smartwire-drivers/TLS-CERTIFICATES.md`](smartwire-drivers/TLS-CERTIFICATES.md).

**On TLS:** appliances ship an expired factory certificate, so verification is
**opt-in and off by default** — a broken default must never stop you connecting.
When you want the stronger guarantee, see
[`smartwire-drivers/TLS-CERTIFICATES.md`](smartwire-drivers/TLS-CERTIFICATES.md).

## What we tested

Each driver has offline tests that CI runs on each change, and live tests that
we run on NPS 7.2 and NPS 11.2. [`docs/what-we-tested.md`](docs/what-we-tested.md)
says what we checked and where the evidence is: login and Kerberos, TLS, values
bound into SQL, the cancel rule that keeps NPS 7.2 from restarting, memory
during large reads, the data types in our differential test, encodings,
external-table load and unload, catalog and metadata calls, the installers and
reproducible builds. It also shows how to run the tests yourself.

## Licence

MIT for the code Smart Associates authored (see [`LICENSE`](LICENSE)).

Four components are derivative works of IBM code under their own upstream
licences, and those licences are **not all the same**: Apache-2.0 for the
Python driver and the SQLAlchemy dialect, a permissive MIT/BSD-style licence
(lib/pq lineage) for the Go driver, and BSD-3-Clause for the in-database
analytics library (`smartwire-pyida`, from IBM nzpyida). For the two Apache-2.0
components the full Apache License 2.0 text ships inside the wheel itself and
every modified file carries a §4(b) modification notice; the `smartwire-pyida`
wheel carries the BSD-3-Clause text, and each file we changed says so. All four
are distributed
under Smart Associates names — no upstream project name is used as the
identity of anything we ship. See [`NOTICE`](NOTICE) for the full third-party
inventory, the per-component list of modified files, and provenance.

---

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
