# smartwire — native drivers for IBM® Netezza®

A family of independent, clean-room database drivers that speak the NPS wire
protocol directly — no ODBC layer, no vendor client install. One protocol,
implemented natively in each language, verified live against real appliances.

## What's here

| Directory | Contents |
|---|---|
| [`smartwire-drivers/`](smartwire-drivers/) | The drivers — one directory per language/connector, each with its own README, tests, and build notes. Start at [`smartwire-drivers/README.md`](smartwire-drivers/README.md) for the status matrix. |
| [`packaging/`](packaging/) | The manifest-driven installer generator (`.rpm` / `.deb` / `.msi` / `.pkg`), payload verifier, and publish tooling. |
| [`installers/`](installers/) | Prebuilt, payload-verified installers for Linux, Windows and macOS — download one directly, no build toolchain needed. See [`installers/README.md`](installers/README.md). |
| [`docs/`](docs/) | Operational guides, incl. [rotating the appliance TLS certificate](docs/nps-server-certificate-rotation.md). |

## Security

Every driver supports optional TLS certificate verification (`ssl_verify` /
`sslVerify` = `none` | `ca` | `full`), client-side literal NUL-byte rejection,
and external-table local-path containment. Kerberos (GSSAPI) authentication is
supported where the language allows it. See each driver's README.

**On TLS:** appliances ship an expired factory certificate, so verification is
**opt-in and off by default** — a broken default must never stop you connecting.
When you want the stronger guarantee, see
[`smartwire-drivers/TLS-CERTIFICATES.md`](smartwire-drivers/TLS-CERTIFICATES.md).

## Licence

MIT for the code Smart Associates authored (see [`LICENSE`](LICENSE)). Three
components are derivative works under their own upstream licences (Apache-2.0 for
the nzpy and nzalchemy forks, MIT/BSD for the nzgo fork) — see [`NOTICE`](NOTICE)
for the full third-party inventory.

---

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
