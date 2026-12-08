# TLS, forward secrecy and post-quantum key exchange with smartwire

This note tells you what TLS protection a smartwire connection gets today.
It covers the TLS version, the key exchange, and post-quantum key exchange
(ML-KEM). The measurements are from 2026-12-07 (Issue #134).

Two different settings have the name "security level". This note always
uses the full name:

- **smartwire `securityLevel`**: the driver option (0 to 3). Level 3 means
  "TLS only".
- **OpenSSL `@SECLEVEL`**: the OpenSSL security level (0 to 5). It sets the
  minimum strength of keys and algorithms.

## Summary

1. Each smartwire driver with TLS offers TLS 1.3. Most drivers also offer the
   hybrid post-quantum group X25519MLKEM768 when the TLS library supports it.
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
before that change. A refusal of the protocol version names the fix: set
`enable_tls_v12 = true` in `postgresql.conf` (NPS 7.x) and restart.

## What each driver offers

We ran each driver against a test endpoint that answers the NPS handshake and
records the TLS ClientHello. The test system was Linux x86_64 with OpenSSL
3.5.9, the Go 1.27.4 toolchain, OpenJDK 17.0.21, .NET 8 and Erlang/OTP 26.
Each driver ran with smartwire `securityLevel` 3. We recorded each
OpenSSL-based driver two times:

- With the RHEL 9 `DEFAULT` system crypto policy. This policy does not list
  ML-KEM groups and sets a TLS 1.2 minimum.
- With the OpenSSL 3.5 built-in defaults (no system policy). These defaults
  put X25519MLKEM768 first.

| Driver | TLS library | TLS 1.3 offered | X25519MLKEM768 offered | Lowest version offered |
|---|---|---|---|---|
| smartwire-python, smartwire-sqlalchemy, smartwire-pyida (Python path) | Python `ssl` (OpenSSL) | Yes | Yes with OpenSSL 3.5 defaults. No with the RHEL 9 policy. | TLS 1.2 |
| smartwire-python-async, smartwire-airbyte, smartwire-singer, smartwire-arrow | Python `ssl` (OpenSSL), OpenSSL `@SECLEVEL=0` | Yes | Yes with OpenSSL 3.5 defaults. No with the RHEL 9 policy. | TLS 1.2 with the RHEL 9 policy. TLS 1.0 with OpenSSL defaults. |
| smartwire-go | Go `crypto/tls` | Yes | Yes if you build your application with Go 1.24 or later and its `go.mod` file says `go 1.24` or later. No if `go.mod` says `go 1.23` or earlier. Measured with the Go 1.27.4 toolchain and `go.mod` lines `go 1.21`, `go 1.23`, `go 1.24` and `go 1.27`. | TLS 1.2 |
| smartwire-jdbc, smartwire-pyida (JDBC path) | Java JSSE | Yes | No with JDK 17. Newer JDKs not measured. | TLS 1.2 |
| smartwire-dotnet | `SslStream` (OpenSSL on Linux) | Yes | Yes with OpenSSL 3.5 defaults. No with the RHEL 9 policy. | TLS 1.2 |
| smartwire-c, smartwire-php | OpenSSL, OpenSSL `@SECLEVEL=0` | Yes | Yes with OpenSSL 3.5 defaults. No with the RHEL 9 policy. | TLS 1.0 |
| smartwire-rust | OpenSSL, OpenSSL `@SECLEVEL=0` | Yes | Yes with OpenSSL 3.5 defaults. No with the RHEL 9 policy. | TLS 1.0 |
| smartwire-julia | OpenSSL, OpenSSL `@SECLEVEL=0` | Yes | Yes with OpenSSL 3.5 defaults. No with the RHEL 9 policy. | TLS 1.2 with the RHEL 9 policy. TLS 1.0 with OpenSSL defaults. |
| smartwire-ruby | Ruby `openssl`, OpenSSL `@SECLEVEL=1` (Issue #179) | Yes | Yes with OpenSSL 3.5 defaults. No with the RHEL 9 policy. | TLS 1.2 (Issue #179) |
| smartwire-perl | `IO::Socket::SSL` (OpenSSL), OpenSSL `@SECLEVEL=1` (Issue #179) | Yes | Yes with OpenSSL 3.5 defaults. No with the RHEL 9 policy. | TLS 1.2 (Issue #179) |
| smartwire-elixir | Erlang/OTP `ssl` | Yes, from the version with the Issue #134 fix. Before that fix: No. | No with OTP 26 | TLS 1.2 (Issue #179) |
| smartwire-r | none | Not applicable. The R driver has no TLS and refuses `security_level` 2 and 3. | Not applicable | Not applicable |

Notes:

1. An OpenSSL-based driver offers X25519MLKEM768 only with OpenSSL 3.5 or
   later, and only if the system crypto policy allows the group.
2. A driver that offers TLS 1.0 still gets TLS 1.2 from both appliances,
   because the two appliances we measured refuse TLS 1.0 and TLS 1.1.
3. We did not measure the Windows and macOS TLS libraries. On Windows,
   smartwire-dotnet uses SChannel.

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
