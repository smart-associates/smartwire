# TLS, forward secrecy and post-quantum key exchange with smartwire

This note tells you what TLS protection a smartwire connection gets today.
It covers the TLS version, the key exchange, and post-quantum key exchange
(ML-KEM). The appliance measurements are from 2026-12-07, and the driver
measurements are from 2026-12-08 (Issue #134).

Two different settings have the name "security level". This note always
uses the full name:

- **smartwire `securityLevel`**: the driver option (0 to 3). Level 3 means
  "TLS only".
- **OpenSSL `@SECLEVEL`**: the OpenSSL security level (0 to 5). It sets the
  minimum strength of keys and algorithms.

## Summary

1. Each smartwire driver with TLS offers TLS 1.3. No driver limits the key
   exchange groups. Thus each driver offers the hybrid post-quantum group
   X25519MLKEM768 when its TLS library offers it by default. Read
   [Conditions for post-quantum key exchange](#conditions-for-post-quantum-key-exchange).
2. The two appliances we measured (NPS 7.2.1.11 and NPS 11.2.1.10) do not
   accept TLS 1.3. A client that offers only TLS 1.3 gets a handshake
   failure from both. A client that offers TLS 1.3 and TLS 1.2 gets TLS 1.2.
   Thus no driver can negotiate ML-KEM with these
   appliances today. The appliance sets this limit, not the driver.
3. NPS 11.2 negotiates an ECDHE key exchange. ECDHE gives forward secrecy.
4. NPS 7.2 negotiates static RSA key transport. Static RSA gives **no forward
   secrecy**. Read [The NPS 7.2 risk](#the-nps-72-risk-no-forward-secrecy).
5. The two appliances we measured do not accept TLS 1.0 or TLS 1.1.

## What each appliance negotiates

We connected to two lab appliances with TLS on (smartwire `securityLevel`
3). The client offered TLS 1.3, TLS 1.2, ECDHE suites, DHE suites and static RSA
suites. The server selects the suite.

| Appliance | Version | Cipher suite | Key exchange | Forward secrecy |
|---|---|---|---|---|
| NPS 7.2.1.11 | TLS 1.2 | `AES256-SHA256` (`TLS_RSA_WITH_AES_256_CBC_SHA256`) | static RSA | **No** |
| NPS 11.2.1.10 | TLS 1.2 | `ECDHE-RSA-AES256-GCM-SHA384` | ECDHE | Yes |

More results from the same appliances. Each probe ran the NPS handshake
with smartwire `securityLevel` 3, then a TLS handshake from Python `ssl`
(OpenSSL 3.5.9) with certificate verification off. Each probe stops after
the TLS handshake, before the login. We ran each probe two times on
2026-12-07, with the same results each time.

| Client setting (Python `ssl`) | NPS 7.2.1.11 | NPS 11.2.1.10 |
|---|---|---|
| `minimum_version` = `maximum_version` = TLS 1.3 | refused: `handshake failure` alert | refused: `handshake failure` alert |
| TLS 1.2 only, OpenSSL `@SECLEVEL=1` or `@SECLEVEL=2` | connects | connects |
| TLS 1.2 only, OpenSSL `@SECLEVEL=3` | refused: `handshake failure` alert | connects |
| minimum TLS 1.2, cipher list `ECDHE:DHE:!aNULL:!eNULL` (forward-secret suites only) | refused: `handshake failure` alert | connects |
| TLS 1.1 only or TLS 1.0 only, OpenSSL `@SECLEVEL=0` | refused: `protocol version` alert | refused: `protocol version` alert |

NPS 7.2.1.11 accepted no forward-secret suite. A client cannot make that
appliance use one. A client can only refuse to connect. OpenSSL
`@SECLEVEL=3` also refuses it, because OpenSSL `@SECLEVEL=3` requires
forward secrecy.

The two appliances we measured (NPS 7.2.1.11 and NPS 11.2.1.10) accept a
TLS 1.2 minimum with OpenSSL `@SECLEVEL=1` and `@SECLEVEL=2`. They do not
need TLS 1.0, TLS 1.1 or OpenSSL `@SECLEVEL=0`. Other releases can differ.

## Why ML-KEM is not possible today

ML-KEM key exchange in TLS (for example the hybrid group X25519MLKEM768) is
available only in TLS 1.3. The two appliances we measured refuse a client
that offers only TLS 1.3 (see the table above). Thus a smartwire
connection to NPS 7.2 or NPS 11.2 uses a classical key exchange, whatever
driver you use.

When an appliance release accepts TLS 1.3, the drivers in the table below
that offer X25519MLKEM768 can use it with no driver change.

## The NPS 7.2 risk: no forward secrecy

With static RSA key transport, the client encrypts the session secret with
the RSA public key of the appliance certificate. The traffic is encrypted.
But a person who records the traffic can decrypt it later if that person
gets the RSA private key of the appliance. This attack needs no quantum
computer. It is possible today, and it works on traffic from the past.

The risk is higher when the appliance uses its stock certificate. This
statement does not come from the 2026-12-07 measurement: the lab appliances
have replaced certificates (RSA 2048). An earlier check of stock appliances,
in [TLS-CERTIFICATES.md](../../smartwire-drivers/TLS-CERTIFICATES.md), found
that the stock NPS 7.x certificate has a 1024-bit RSA key. On such an
appliance, a 1024-bit RSA key protects every session.

NPS 11.2 uses ECDHE. A stolen private key of an NPS 11.2 appliance does not
decrypt recorded sessions.

### What you can do

1. Move the workload to NPS 11.x, which negotiates ECDHE, when you can.
2. Replace the stock NPS 7.2 certificate with a certificate that has an RSA
   key of 2048 bits or more. Follow
   [nps-server-certificate-rotation.md](../nps-server-certificate-rotation.md).
3. Keep the appliance private key secret. Limit the people and the backups
   that can read it.
4. If the private key leaks, treat all recorded NPS 7.2 sessions as
   disclosed. Change the passwords and the secrets that those sessions
   carried.
5. Send NPS 7.2 traffic only over networks that you control. For traffic
   over a network that you do not control, put it in a tunnel that has
   forward secrecy, for example IPsec or WireGuard.
6. Turn on certificate verification (`ssl_verify=ca` with the pinned
   appliance certificate). Verification stops an active attacker. It does not
   add forward secrecy.

Release 0.2.8 adds two functions for this risk:

- A WARNING in the driver log, once for each connection, when a session uses a
  key exchange that has no forward secrecy.
- An opt-in option, `require_forward_secrecy`, that refuses such a session
  before any login byte. It also refuses a cleartext session. The default
  stays as it is: the driver connects to NPS 7.2. Against NPS 7.2 the option
  always refuses, because that appliance offers no forward-secret suite.

Release 0.2.8 also sets a TLS 1.2 floor in every driver and removes OpenSSL
`@SECLEVEL=0` (Issue #179). The per-driver table below records the drivers
after that change. A refusal of the protocol version names the fix: set
`enable_tls_v12 = true` in `postgresql.conf` (NPS 7.x) and restart.

## What each driver offers

We measured each driver on 2026-12-08, with the code of release 0.2.8
(Issue #134). We used two methods:

1. **ClientHello record.** Each driver connected with smartwire
   `securityLevel` 3 to the test endpoint
   `scripts/tls-hello/fake_nps_tls.py`. The endpoint answers the NPS
   handshake and records the TLS ClientHello of the driver.
2. **ML-KEM-only server.** A local OpenSSL 3.5.9 server
   (`openssl s_server -tls1_3 -groups X25519MLKEM768`) accepts only TLS 1.3
   and only the group X25519MLKEM768. A TLS library that can use that group
   connects. Every other TLS library gets a `handshake failure` alert. We
   used this method for the .NET, Erlang/OTP and Java TLS libraries, with
   their default settings and with the settings that the driver sets.

The test system was Linux x86_64 (RHEL 9 family) with OpenSSL 3.5.9, the
Go 1.27.4 toolchain, .NET 8.0.34, Erlang/OTP 26 (`ssl` 11.1.4), OpenJDK
17.0.21 and Eclipse Temurin 27.0.1.1. We ran each OpenSSL-based driver two
times:

- With the RHEL 9 `DEFAULT` system crypto policy. This policy does not list
  ML-KEM groups.
- With an empty OpenSSL configuration file (`OPENSSL_CONF` set to an empty
  file). OpenSSL 3.5 then uses its built-in defaults, which put
  X25519MLKEM768 first.

No driver sets the list of key exchange groups. Each driver offers the
groups that its TLS library offers by default.

| Driver | TLS library | TLS 1.3 offered | X25519MLKEM768 offered | Lowest version offered | First TLS 1.2 suite offered |
|---|---|---|---|---|---|
| smartwire-python, smartwire-sqlalchemy, smartwire-pyida (Python path) | Python `ssl` (OpenSSL) | Yes | Yes with OpenSSL 3.5 defaults. No with the RHEL 9 `DEFAULT` policy. | TLS 1.2 | `ECDHE-ECDSA-AES256-GCM-SHA384` |
| smartwire-python-async, smartwire-airbyte, smartwire-singer, smartwire-arrow | Python `ssl` (OpenSSL), OpenSSL `@SECLEVEL=1` | Yes | Yes with OpenSSL 3.5 defaults. No with the RHEL 9 `DEFAULT` policy. | TLS 1.2 | `ECDHE-ECDSA-AES256-GCM-SHA384` |
| smartwire-go | Go `crypto/tls` (does not use OpenSSL) | Yes | Yes, with both OpenSSL settings, if you build your application with Go 1.24 or later and its `go.mod` file says `go 1.24` or later. No if `go.mod` says `go 1.23` or earlier. | TLS 1.2 | `ECDHE-ECDSA-AES128-GCM-SHA256` (see [Cipher suite order](#cipher-suite-order-with-tls-12)) |
| smartwire-jdbc, smartwire-pyida (JDBC path) | Java JSSE | Yes | No with JDK 17. Yes with JDK 27. | TLS 1.2 | `ECDHE-ECDSA-AES256-GCM-SHA384` |
| smartwire-dotnet on Linux | `SslStream` (OpenSSL) | Yes | Yes with OpenSSL 3.5 defaults. No with the RHEL 9 `DEFAULT` policy. | TLS 1.2 | `ECDHE-ECDSA-AES256-GCM-SHA384` |
| smartwire-dotnet on Windows | `SslStream` (SChannel) | Not measured | No by default. Read [Windows](#windows-schannel). | Not measured | Not measured |
| smartwire-c, smartwire-php | OpenSSL, OpenSSL `@SECLEVEL=1` | Yes | Yes with OpenSSL 3.5 defaults. No with the RHEL 9 `DEFAULT` policy. | TLS 1.2 | `ECDHE-ECDSA-AES256-GCM-SHA384` |
| smartwire-rust | OpenSSL, OpenSSL `@SECLEVEL=1` | Yes | Yes with OpenSSL 3.5 defaults. No with the RHEL 9 `DEFAULT` policy. | TLS 1.2 | `ECDHE-ECDSA-AES256-GCM-SHA384` |
| smartwire-julia | OpenSSL | Yes | Yes with OpenSSL 3.5 defaults. No with the RHEL 9 `DEFAULT` policy. | TLS 1.2 | `ECDHE-ECDSA-AES256-GCM-SHA384` |
| smartwire-ruby | Ruby `openssl`, OpenSSL `@SECLEVEL=1` | Yes | Yes with OpenSSL 3.5 defaults. No with the RHEL 9 `DEFAULT` policy. | TLS 1.2 | `ECDHE-ECDSA-AES256-GCM-SHA384` |
| smartwire-perl | `IO::Socket::SSL` (OpenSSL), OpenSSL `@SECLEVEL=1` | Yes | Yes with OpenSSL 3.5 defaults. No with the RHEL 9 `DEFAULT` policy. | TLS 1.2 | `ECDHE-ECDSA-AES256-GCM-SHA384` |
| smartwire-elixir | Erlang/OTP `ssl` | Yes | No with OTP 26. Read [Erlang/OTP](#erlangotp-elixir). | TLS 1.2 | `ECDHE-ECDSA-AES256-GCM-SHA384` |
| smartwire-r | none | Not applicable. The R driver has no TLS and refuses `security_level` 2 and 3. | Not applicable | Not applicable | Not applicable |

Results against the ML-KEM-only server:

| TLS library and settings | With the RHEL 9 `DEFAULT` policy | With OpenSSL 3.5 defaults |
|---|---|---|
| `openssl s_client` 3.5.9 | refused | connects, group X25519MLKEM768 |
| .NET 8 `SslStream`, default settings | refused | connects, TLS 1.3 |
| .NET 8 `SslStream`, the smartwire-dotnet suite list | refused | connects, TLS 1.3 |
| Erlang/OTP 26 `ssl`, default settings | refused | refused |
| Erlang/OTP 26 `ssl`, the smartwire-elixir `versions` and `ciphers` | refused | refused |
| OpenJDK 17.0.21, default settings and the smartwire-jdbc protocol list | refused | refused |
| Temurin 27.0.1.1, default settings and the smartwire-jdbc protocol list | connects, TLS 1.3 | connects, TLS 1.3 |

Erlang/OTP and Java do not use the OpenSSL TLS settings. Thus the OpenSSL
configuration does not change their result.

## Conditions for post-quantum key exchange

A smartwire connection can use X25519MLKEM768 only when all of these
conditions are true:

1. The appliance accepts TLS 1.3 and the group X25519MLKEM768. NPS 7.2 and
   NPS 11.2 accept only TLS 1.2. Thus this condition is false for every
   appliance that we measured.
2. The TLS library of the driver offers the group. The sections below give
   the condition for each TLS library.

### OpenSSL (Python, C, PHP, Rust, Julia, Ruby, Perl, .NET on Linux)

1. OpenSSL must be version 3.5 or later. OpenSSL 3.0 to 3.4 have no ML-KEM
   (for example Ubuntu 24.04 ships OpenSSL 3.0).
2. The system configuration must allow the group. On RHEL 9 the `DEFAULT`
   crypto policy sets this group list for OpenSSL, with no ML-KEM group:
   `X25519:secp256r1:X448:secp521r1:secp384r1:ffdhe2048:ffdhe3072:ffdhe4096:ffdhe6144:ffdhe8192`.
   The system administrator controls this setting with
   `update-crypto-policies`. The drivers do not change it.

### Go

The application must be built with Go 1.24 or later, and its `go.mod` file
must say `go 1.24` or later. We measured the Go 1.27.4 toolchain with the
`go.mod` lines `go 1.21`, `go 1.23`, `go 1.24` and `go 1.27` on 2026-12-07,
and with `go 1.24` again on 2026-12-08. Go `crypto/tls` does not use OpenSSL, so the
OpenSSL version and the RHEL crypto policy do not change the result.

### Java (JDBC)

JDK 27 is the first OpenJDK release that offers X25519MLKEM768 by default.
[JEP 527: Post-Quantum Hybrid Key Exchange for TLS 1.3](https://openjdk.org/jeps/527)
has the status Closed / Delivered with Release 27. The JEP says: "TLS 1.3
clients will offer the X25519MLKEM768 and x25519 key shares". JDK 27 reached
General Availability on 15 September 2026
([JDK 27 project page](https://openjdk.org/projects/jdk/27/)). JDK 17 does
not offer the group, and the driver cannot add it on JDK 17.

We measured Temurin 27.0.1.1 two times: with its own `java.security` file,
and with the RHEL 9 Java policy file
(`/etc/crypto-policies/back-ends/java.config`) added. Both offered
X25519MLKEM768 first.

**Caution:** the Temurin 27 `java.security` file disables the static RSA
suites (`TLS_RSA_*` in `jdk.tls.disabledAlgorithms`). NPS 7.2 accepts only
static RSA suites. Thus a JDK with that setting cannot connect to NPS 7.2
over TLS. smartwire-jdbc then gives an error that names the JVM setting
(Issue #216).

### .NET

On Linux, `SslStream` uses OpenSSL. The OpenSSL conditions above apply.

#### Windows (SChannel)

On Windows, `SslStream` uses SChannel. Microsoft documents that the
SChannel ML-KEM groups (`x25519_mlkem768`, `secp256r1_mlkem768`,
`secp384r1_mlkem1024`) are "disabled by default, and must be enabled". The
minimum builds are 26100.8514 for Windows 11 24H2 and 25H2, and 29550 for
Windows Server 2025. An administrator enables a group with a group policy
("ECC Curve Order") or with the TLS cmdlets (for example
`Enable-TlsEccCurve`). Source:
[TLS Supported Groups in Windows 11 versions 24H2, Windows Server 2025, and later](https://learn.microsoft.com/en-us/windows/win32/secauthn/tls-supported-groups-in-windows-11-24h2-and-later).
We did not measure Windows or macOS.

### Erlang/OTP (Elixir)

1. OTP 26 has no ML-KEM group (measured: OTP 26, `ssl` 11.1.4).
2. OTP 28.3 (`ssl` 11.5) adds X25519MLKEM768, but does not offer it by
   default ([OTP 28.3 release notes](https://www.erlang.org/patches/otp-28.3),
   OTP-19767).
3. OTP 29.0 (`ssl` 11.7) makes X25519MLKEM768 "the most preferred key
   exchange group in the default configuration"
   ([OTP 29.0 release notes](https://www.erlang.org/patches/otp-29.0),
   OTP-20070).
4. The OTP `crypto` application gets ML-KEM from OpenSSL 3.5 or later
   ([crypto release notes](https://www.erlang.org/doc/apps/crypto/notes.html),
   OTP-19657).

smartwire-elixir sets `versions` and `ciphers`. It does not set
`supported_groups` or `eccs`. Thus with OTP 29.0 or later the driver offers
the OTP default groups. We did not measure OTP 28 or OTP 29.

## Cipher suite order with TLS 1.2

With TLS 1.2 the appliance selects the cipher suite. Both appliances that we
measured select an AES-256 suite (see the first table). The client order
can change the result only on a server that follows the client preference.

The ClientHello records show this order:

1. Every driver except smartwire-go offers AES-256 suites before the
   AES-128 suites of the same key exchange. The first TLS 1.2 suite is
   `ECDHE-ECDSA-AES256-GCM-SHA384`. The first TLS 1.3 suite is
   `TLS_AES_256_GCM_SHA384`. In the static RSA suites that NPS 7.2 needs,
   `AES256-GCM-SHA384` and `AES256-SHA256` come before their AES-128 forms.
2. smartwire-go offers AES-128 first (`ECDHE-ECDSA-AES128-GCM-SHA256`, and
   `TLS_AES_128_GCM_SHA256` for TLS 1.3). Go `crypto/tls` sets this order
   itself. The Go documentation of `tls.Config.CipherSuites` says: "The
   order of the list is ignored. Note that TLS 1.3 ciphersuites are not
   configurable." Thus the driver cannot change the order. AES-128-GCM has
   no known practical weakness.

We did not change a cipher list for this item.

## Check a driver yourself

The repository has the test endpoint:
`scripts/tls-hello/fake_nps_tls.py`.

1. Start the endpoint:
   `python3 scripts/tls-hello/fake_nps_tls.py --port 15480 --out hello.jsonl`
2. Connect the driver to `127.0.0.1`, port 15480, with TLS on.
3. Read the JSON line in `hello.jsonl`. The fields `tls13_offered` and
   `x25519mlkem768_offered` give the result.

The driver then reports a TLS error. This error is expected, because the
endpoint closes the connection after it reads the ClientHello.

---

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
