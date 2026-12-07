# SmartWire.jl - pure-Julia driver for IBM® Netezza®

Query IBM Netezza (NPS) from Julia with **zero registry packages**: the NPS
wire protocol implemented on Julia's standard library (Sockets, SHA,
Base64), TLS via a direct `ccall` into the system libssl. No ODBC, no
build step, installs where `Pkg.add` cannot reach.

Verified live against classic **NPS 7.2** (MD5 auth) and current
**NPS 11.2** (SHA-256 auth) from the same code path.

## Quick start

```julia
include("src/SmartWire.jl"); using .SmartWire

conn = SmartWire.connect(host="nps-host", database="DEVELOPMENT",
                       user="admin", password="secret")

res = SmartWire.query(conn, "SELECT id, name FROM customers")
# res.columns :: [(name, oid), ...]
# res.rows    :: [[String | missing, ...], ...]   (missing = SQL NULL)

# injection-safe '?' parameters
res = SmartWire.query_params(conn,
    "SELECT * FROM customers WHERE name = ?", ["O'Brien"])

n = SmartWire.execute(conn, "UPDATE customers SET active = false")  # row count

SmartWire.close(conn)
```

TLS floor (#179): the driver offers TLS 1.2 and later only, at OpenSSL
security level 1. Both NPS 7.2 and NPS 11.2 refuse TLS 1.0 and 1.1. A stock
NPS 7.x certificate (RSA 1024, MD5 signature) still connects with
`ssl_verify="none"`.

Forward secrecy (#134): NPS 7.2 negotiates TLS 1.2 with RSA key exchange
(`AES256-SHA256`). A recorded session of that kind can be decrypted later with
the server's RSA key. The driver logs one `@warn` per such connection. Pass
`require_forward_secrecy=true` to refuse the session: the driver closes the
socket before any authentication byte and throws `SmartWireError` with the
protocol and cipher. The option also needs a TLS session. With it, `security_level` 0 asks
for TLS as level 2 does, level 1 is refused before any network I/O, and a
server that declines TLS is refused before any authentication byte.

## Feature matrix (all live-tested on NPS 7.2 and 11.2)

| Capability | Status |
|---|---|
| Connect + authenticate (MD5 / SHA-256, negotiated) | ✅ |
| Full type decoding incl. real-table scans (dbos tuples) | ✅ NUMERIC(38) exact via native Int128 |
| Injection-safe `?` parameters | ✅ |
| Affected-row counts | ✅ |
| External tables (bulk load AND unload) + .nzlog/.nzbad | ✅ |
| TLS (`security_level=` 2/3, incl. NPS 7 self-signed certs) | ✅ via system libssl ccall |
| Multilingual correctness (€, accented, CJK, quotes) | ✅ |

External tables (`REMOTESOURCE 'odbc'`):

```julia
SmartWire.execute(conn, "CREATE EXTERNAL TABLE '/data/out.dat' " *
    "USING (REMOTESOURCE 'odbc' DELIMITER '|') AS SELECT * FROM t")
```

Registry publication coming soon. Until then: `include` the single source
file, or `Pkg.develop(path=...)` this directory.

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. Driver #8 (the final one) of our native-drivers
programme: Python, Go, Java/JDBC, Rust, .NET, Perl, Ruby, Elixir, R, Julia.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
