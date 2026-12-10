# smartwire-go — Smart Associates build of IBM/nzgo for IBM® Netezza® (`12.0.12+smart.14`)

A maintained build of **[IBM/nzgo](https://github.com/IBM/nzgo)**, the
open-source Go driver for IBM Netezza, carrying fixes for six defects.
Wires into Go's standard `database/sql`. Verified live against classic
**NPS 7.2** (MD5 auth) and current **NPS 11.2** (SHA-256 auth).

We do not write Go ourselves. We found these while fixing the equivalent
defects in the Python drivers, discovered most of them were present here
too, and fixed them because they were worth fixing.

## What this build fixes

| Defect | Stock nzgo | This build |
|---|---|---|
| Parameter escaping | `fmt.Sprintf("'%s'", arg)` with no escaping at all: `O'Brien` produced broken SQL, and a crafted value could break out of its string literal | Single quotes doubled; backslashes left alone, since NPS treats them as literal characters |
| Parameter types | `nil`, `bool` and `time.Time` all failed with "unknown type of parameter" | All render correctly |
| Parameterised queries on NPS 7.x | Failed outright: the prepare/describe round-trip is refused by NPS below 11 for Go clients | Server generation probed once per connection and cached; the describe is skipped where it is refused |
| CHAR/VARCHAR character set | Returned as invalid UTF-8, corrupting `€ Š ž` and accented European text | Decoded as LATIN9 (ISO 8859-15) via a dependency-free table |
| Containers under an arbitrary UID | Two connect-time `user.Current()` results dereferenced without a nil check, so the driver **panicked on every connection** where the process user has no passwd entry. The normal case on OpenShift and scratch images | Guarded |
| Quoted identifiers | The whole statement was lowercased for a keyword check, so `"MyTable"` became `"mytable"` and the query failed | Only a throwaway copy is lowercased; the executed SQL is untouched |
| External tables on NPS 7.x | Failed outright, same compiled-in `REMOTESOURCE` client literal list as the Python driver | The literal is adapted to the server generation; load and unload verified on both |

## Install

The module path `biz.smartassociates/smartwire-go/v12` is not on a public
server, so `go get` fails with "no such host". Point your module at the
`driver-src` folder of this repository with a `replace` directive. Run these
commands in your own module:

```bash
go mod edit -require=biz.smartassociates/smartwire-go/v12@v12.0.12 \
            -replace=biz.smartassociates/smartwire-go/v12=/path/to/smartwire-drivers/smartwire-go/driver-src
go mod tidy
```

Go ignores the version after `@` when a `replace` directive names a folder.
`go mod tidy` adds the one dependency of the driver (`golang-jwt/jwt/v5`) to
your `go.mod`. Go 1.21 or later is needed. Then import the driver as shown
in the next section. Or vendor the `driver-src` folder into your own tree.

## Use

```go
import _ "biz.smartassociates/smartwire-go/v12"   // this build, vendored

db, err := sql.Open("smartwire", "host=nps-host port=5480 dbname=DEV user=admin password=... sslmode=require")   // require demands TLS; an unknown key or value fails before the dial (#226)
rows, err := db.Query("SELECT id, name FROM customers WHERE name = ?", "O'Brien")
```

**Migrating from `nzgo`:** the API is identical, but the module path and the
registered driver name are ours, because this build is distributed under a
Smart Associates name rather than upstream's (see `../../NOTICE`):

```go
import _ "biz.smartassociates/smartwire-go/v12"   // was: github.com/IBM/nzgo/v12
db, err := sql.Open("smartwire", dsn)              // was: sql.Open("nzgo", dsn)
```

Beyond those two lines the API is unchanged from stock nzgo, so existing code needs no
modification.

## TLS 1.2 floor

The driver refuses TLS 1.0 and TLS 1.1. The driver's `tls.Config` sets
`MinVersion` to TLS 1.2, and no option takes a user `tls.Config`. An NPS 7.x
rack that sets only `ssl = true` offers only SSLv3/TLS 1.0, so a TLS
connection to it fails. The error names the fix: set
`enable_tls_v12 = true` in `postgresql.conf` (NPS 7.x) and restart.

## TLS forward secrecy

After the TLS handshake, the driver reads the negotiated protocol and cipher.
A TLS 1.2 session with the RSA key exchange (`TLS_RSA_*`) has no forward
secrecy: whoever records the session and later gets the server's RSA key can
decrypt it. NPS 7.2 negotiates `TLS_RSA_WITH_AES_128_CBC_SHA256` with this
driver. NPS 11.2 negotiates ECDHE, which is forward secret.

- By default the driver connects and writes one line per connection that
  starts with `WARNING: TLS session without forward secrecy`. The line goes
  to `smartwire.SecurityWarnings`, a standard library `*log.Logger` that
  writes to stderr, also when `logLevel` is off. When `logLevel` is `Info` or
  `Debug`, the driver log gets the line too.
- To silence the warning, call
  `smartwire.SecurityWarnings.SetOutput(io.Discard)`. To route it, give
  `SetOutput` any `io.Writer`.
- With `require_forward_secrecy=true` in the DSN, the driver refuses such a
  session before it sends any authentication data. The error names the
  protocol and the cipher.
- The key also demands TLS, because cleartext is worse than TLS without
  forward secrecy. At `securityLevel=0` (prefer unsecured, the default) the
  driver then asks for TLS, as at level 2. When the server declines TLS, the
  driver closes the connection before it sends any login data. With
  `securityLevel=1` (only unsecured), the driver refuses at once, before any
  network I/O.

## Cancel

A context cancel or timeout sends the NPS cancel request (a new plaintext
socket, also on a TLS connection) while a statement runs. The driver waits
until the server closes the cancel socket, so a late cancel cannot stop the
next statement. One 5 s deadline covers the whole cancel exchange. The
driver then reads the answer to the end for 10 s at most and keeps the
connection. It
closes the connection only when that read fails.

## Kerberos

**Not supported in this build, on purpose.** Kerberos authentication
requires calling `gss_init_sec_context()` in the system GSSAPI C library,
and Go's only way to call an arbitrary existing C function is **cgo**.
This fork deliberately avoids cgo already — `conn.go` has a guarded
`user.Current()` fallback specifically so the driver works "in a container
whose arbitrary UID has no passwd entry (OpenShift/scratch images
**without cgo**)" (see the comment above `userCurrent()`), i.e. staying
cgo-free on `CGO_ENABLED=0` builds is an existing, load-bearing design
goal, not an oversight. Turning on cgo just for Kerberos would:
- require a C compiler and `CGO_ENABLED=1` at every build, including the
  scratch/OpenShift containers this driver is explicitly built to run in
  today with no C toolchain present;
- break static, fully self-contained cross-compilation (`GOOS=linux
  GOARCH=amd64 go build` producing one binary that runs anywhere) — cgo
  binaries dynamically link libc and the target's GSSAPI library, so a
  binary built on one distro can fail to run on another;
- apply to every consumer of this package, not just the ones who need
  Kerberos, since cgo is a whole-binary compilation mode, not a
  per-feature opt-in.

An external, Kerberos-capable module (calling into `golang.org/x/net/`
style OS-specific hooks, or invoking `kinit`-populated tickets via a
separate GSSAPI wrapper package with its own cgo/build tag) is a
legitimate design for a DIFFERENT package, but it is not "add Kerberos to
this zero-cgo driver" — it is a second driver with a different
dependency profile. Out of scope here.

Two honest workarounds:
1. **Password authentication** - fully supported today (MD5 and
   SHA-256, negotiated automatically).
2. **Use a driver that supports Kerberos** - the C, Python, JDBC, .NET,
   or Rust smartwire drivers all implement it live against NPS.

## Behaviour changes in 0.2.9

These changes alter what your code receives. Read them before you upgrade.

- **Read-only transactions (#429).** `BeginTx` with `ReadOnly: true` sends
  `SET TRANSACTION READ ONLY` after `BEGIN`. If the server refuses it, `BeginTx`
  rolls back and returns the error. A writable transaction never stands in for a
  read-only one. NPS runs every isolation level as SERIALIZABLE.
- **One Go type for each column type (#374, #428).** A table column gives the
  same Go type as an expression. DATE, TIME, TIMETZ and TIMESTAMP are
  `time.Time` (a BC year uses the astronomical year, so 1 BC is year 0).
  DOUBLE PRECISION is `float64`, FLOAT4 is `float64`, VARBINARY is `[]byte`,
  BOOLEAN is `bool`, and INTEGER, SMALLINT and BYTEINT are `int64`. NUMERIC and
  NVARCHAR are `string`. Before, a `Scan` into the natural Go type failed.
- **Text dates (#374).** A date or timestamp text has a four-digit year and a
  ` BC` marker. TIMETZ keeps its offset and its seconds. TIME keeps its
  microseconds.
- **NCHAR (#376).** NCHAR(n) is padded to n characters, not n bytes.
- **Load log (#333).** The driver writes the server's load log files inside
  `localdatadir` only.
- **Unload to an existing file (#656).** An unload (`CREATE EXTERNAL TABLE ...
  REMOTESOURCE`) refuses to replace an existing client file, and the
  statement fails with an error that names the file. Set the connection option
  `unloadoverwrite=true` to replace the file. An existing FIFO still receives
  the rows. Set `unloadtimestamp=true` to write a taken name to
  `NAME.YYYYMMDD-HHMMSS` (local time, then `.2`, `.3`) with a WARNING
  notice; `unloadoverwrite` wins when both are set. A load log, bad or stats file never replaces an existing file:
  the driver writes it to a fresh name (job.nzlog.2) and a notice names it.

## Licence and attribution

This is a derivative work of IBM/nzgo, used and redistributed under the
**MIT Licence**. The upstream `LICENSE.md` is retained in the source tree
with its copyright notices intact:

```
Copyright (c) 2019 IBM Corp.
Copyright (c) 2011-2013, 'pq' Contributors
Portions Copyright (C) 2011 Blake Mizerany
```

MIT requires that the copyright notice and permission notice travel with
the software, which they do. `README-SMART.md` in the source tree records
what we changed.

The `+smart.N` version suffix marks this as a modified build and keeps it
distinguishable from any upstream release.

We would rather these fixes were upstream than carried here. See the
Netezza community post for the contribution offer.

---

Built and maintained by [Smart Associates](https://smart-associates.biz) -
IBM Netezza engineering since 2003. Part of our native-drivers programme.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
