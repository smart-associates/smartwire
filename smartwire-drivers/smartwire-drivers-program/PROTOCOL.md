# Netezza (NPS) Wire Protocol — implementation reference

The shared foundation for every native Netezza driver. Compiled from the
published open source drivers (IBM/nzpy and IBM/nzalchemy, Apache-2.0;
IBM/nzgo, MIT) and from the documented, observable behaviour of multiple
different versions of Netezza systems we have access to, verified live
against NPS 7.2.1.11 and NPS 11.2.1.10. No IBM proprietary binary was
decompiled, disassembled or otherwise inspected in producing this
document, and no non-public IBM material was used.

Netezza's protocol is a heavily modified PostgreSQL v3 frontend/backend
protocol with an NPS-specific handshake, an NPS "dbos tuple" result
format, and an external-table data channel.

This document is language-agnostic: it is the spec a Perl/Rust/Java/C#/
Ruby/Elixir/R/Julia driver implements. Every gotcha below cost real
debugging in an existing driver; a greenfield driver that reads this first
skips that pain.

## 1. Transport
- TCP, default port **5480**. (5481 = client/other; 5483 = classic BNR.)
- Optional TLS negotiated during handshake (see §3). `securityLevel`:
  0 = preferUnsecured, 1 = onlyUnsecured, 2 = preferSecured, 3 = onlySecured.

## 2. Handshake version negotiation
Client opens by proposing a **CP_VERSION** and negotiating down:
`CP_VERSION_6 → 5 → 4 → 3 → 2` on server pushback. NPS 11 typically lands
on 6/5; NPS 7 on lower. The handshake uses an **HSV2** opcode/value stream,
NOT the raw PG startup packet.

HSV2 opcodes (send in this order):
```
CLIENT_BEGIN=1  DB=2  USER=3  OPTIONS=4  TTY=5  REMOTE_PID=6  PRIOR_PID=7
CLIENT_TYPE=8   PROTOCOL=9  HOSTCASE=10  SSL_NEGOTIATE=11  SSL_CONNECT=12
APPNAME=13  CLIENT_OS=14  CLIENT_HOST_NAME=15  CLIENT_OS_USER=16
64BIT_VARLENA_ENABLED=17   CLIENT_DONE=1000
SERVER_BEGIN=1001  PWD=1002  SERVER_DONE=2000
```

### CLIENT_TYPE (opcode 8) — THE critical field, and the universal client type
The value is a small integer naming the client. Empirically verified
assignments (from the server's own error messages, NPS 11.2.1.10):
```
0  = NPS_CLIENT (generic)
1  = nzsql / CLI
2  = ODBC / OLEDB          <-- announce THIS
3  = JDBC / DOTNET
12 = golang (nzgo)
13 = python (nzpy)
15 = cyclops
```
The set of client types AND the external-table `REMOTESOURCE` literals are
**compiled into the appliance backend** (`et::ETOptions::setRemoteSource`).
NPS 7.x predates python/golang, so as a golang/python client it rejects
`REMOTESOURCE 'golang'`/`'python'` and refuses the `ANALYZE` prepare
("supported only with ODBC, JDBC, OLE-DB").

**★ THE UNIVERSAL CLIENT TYPE (verified live NPS 7.2.1.11 AND 11.2.1.10):** the
client-type field is chosen by the driver, and NPS treats **type 2 (ODBC)**
as a first-class, trusted client on *every* generation. So a new driver
should simply **announce itself as ODBC (client type = 2) and always use
`REMOTESOURCE 'odbc'`**. With that single choice:
- external-table unload/load works on NPS 7 and NPS 11 (no per-generation
  literal rewriting),
- the `ANALYZE` prepare/describe is accepted on NPS 7 (no version-gated
  skip),
- result decoding is unaffected (dbos tuples decode identically — verified
  with multibyte/LATIN9 data).

This collapses the entire "detect server version → rewrite literal → skip
ANALYZE" gymnastics (see §6/§7) into **one universal code path**. The
appliance shows the session as ODBC; nobody downstream cares. Prefer this
for all NEW drivers. (The nzgo fork kept its native identity + version-gated
adaptation before `12.0.12+smart.6`, and the nzpy fork before `1.17.6+smart.9`;
both now announce ODBC: NPS 7 cannot abort a session of a client type that it does
not know, so the native identity left hung sessions that nobody could end.)

## 3. TLS
If negotiating secured: send SSL_NEGOTIATE, read the server's single-byte
willingness, then SSL_CONNECT and start the TLS handshake before continuing
HSV2. On self-signed appliance certs, validation is typically disabled.

## 4. Authentication
After handshake the server sends an auth request; `recv 4 bytes` = auth type:
```
AUTH_REQ_OK=0  KRB4=1  KRB5=2  PASSWORD=3(plaintext)  CRYPT=4  MD5=5  SHA256=6
GSS=7  GSS_CONTINUE=8
```
A Kerberos-mapped user is offered 2 or 7 depending on the announced
CLIENT_TYPE — see "Auth code offered per announced client type" below. A
driver that wants Kerberos to work regardless of the client type it announces
must implement BOTH.
- **PASSWORD**: send the plaintext password (over TLS ideally).
- **MD5 / SHA256**: hash password (+salt the server provides), base64 the
  digest, send it. nzgo/nzpy both implement MD5 and SHA256.
- **JWT tokens** (cloud NPS): if the "password" is a JWT, SKIP the hashing
  and send it verbatim (IBM/nzgo #63). Detect JWT by shape (three
  dot-separated base64url segments).
- On auth failure the server sends its message as an error; surface it
  (early drivers nil-deref'd here and hid the lockout message).
Server then sends `K` (BackendKeyData: PID + secret key for cancel) and `Z`
(ReadyForQuery).

### KRB5 (auth code 2)
Verified against a real successful login capture (42 packets, appliance
port 5480 only, no KDC traffic) plus the appliance's own `krb5.conf` /
`krb5.keytab`. This is a **single AP-REQ/AP-REP round trip**, not a loop —
do not build a generic multi-leg GSS negotiation state machine for it.

**Byte-level exchange** (each length prefix below is `int32`, network
order, counting only the bytes that follow it — this is a *different*
convention from the HSV2 handshake framing in §2, where the length
includes itself):

```
S -> C   52 00000002                          'R' + AUTH_REQ_KRB5 (2)
C -> S   00000013 "KRB5_SENDAUTH_V1.0\0"       len=19, sendauth version string
C -> S   00000008 "netezza\0"                  len=8,  service name (SPN service component)
S -> C   00                                    ONE ack byte, 0 = strings accepted  <-- see correction
C -> S   [int32 len] <raw Kerberos AP-REQ>     len=1318 in this capture (1322 on the wire)
S -> C   00000000                              int32 status, 0 = AP-REQ accepted
S -> C   [int32 len] <raw Kerberos AP-REP>     len=85 in this capture (89 on the wire)
S -> C   52 00000000                          'R' + AUTH_REQ_OK (0)
S -> C   K ...                                 BackendKeyData, as in the base auth flow
```

**CORRECTION (2026-07-28, live bytes beat the capture): the single `00` ack
byte after the two strings is real and mandatory**, and was missing from the
original reading of this capture (where it was folded into the following
4-byte status word). Verified by writing each field separately against NPS
7.2.1.11 with a 3-second socket read timeout between writes: nothing arrives
after the version string alone, exactly **one** `0x00` byte arrives once the
service name has also been sent, and only then does the appliance read the
AP-REQ. The bytes actually observed on the wire between the AP-REQ and the
AP-REP are therefore **nine**, not eight:

```
00                    ack byte (0 = the two strings were accepted)
00 00 00 00           int32 status (0 = AP-REQ accepted)
00 00 00 83           int32 length = 131 = the AP-REP that follows
6f 81 80 30 7e ...    the bare AP-REP ([APPLICATION 15]), 131 bytes
```

A driver that skips the ack byte is one byte out of phase for the rest of the
exchange: it mistakes the ack + the first three status bytes for the status
word, then reads `00 00 00 00` as a zero-length AP-REP, then blocks forever on
the next read. This was found and fixed while implementing the C driver, which
is the first of ours to walk this path live (it announces CLIENT_TYPE ODBC, so
it is offered code 2 rather than code 7 — see the client-type matrix below).

The two version/service strings in step 2 are sent as **two separate
back-to-back length-prefixed fields**, not one blob — this is the wire
format of the MIT krb5 `krb5_sendauth()` library call (the "old-style"
Kerberos V5 sendauth handshake predating GSS-API SPNEGO), which NPS uses
verbatim. The "netezza" string is not cosmetic: it is literally the
service component the server expects in the ticket's SPN (see below).

**Annotated hex, from the real capture** (realm/host/user sanitized):

```
S->C  (5 bytes)   52 00000002
C->S  (35 bytes)  00000013 4b5242355f53454e44415554485f56312e30 00   "KRB5_SENDAUTH_V1.0\0"
                  00000008 6e6574657a7a61 00                         "netezza\0"
C->S  (1322 bytes) 00000526                                          len=1318
                    6e 82 05 22                                      [APPLICATION 14] AP-REQ, long-form len
                    30 82 05 1e                                        SEQUENCE
                      a0 03 02 01 05                                    [0] pvno = 5
                      a1 03 02 01 0e                                    [1] msg-type = 14 (AP-REQ)
                      a2 07 03 05 00 20000000                           [2] ap-options BIT STRING = 0x20000000
                                                                            -> bit 2 set = mutual-required
                      a3 82 04 96 61 82 04 92                           [3] Ticket ([APPLICATION 1])
                        a0 03 02 01 05                                    tkt-vno = 5
                        a1 0b 1b 09 "SMART.LAB"                          realm
                        a2 29 30 27 a0 03 02 01 03                       sname name-type = 3 (NT-SRV-HST)
                          a1 20 30 1e 1b 07 "netezza"
                                     1b 13 "nzhost.smart.lab"            sname name-string[1] = SPN host component
                        a3 82 04 4d 30 82 04 49 a0 03 02 01 12 ...       ticket enc-part, etype=18 (AES256), opaque
                      a4 ...                                           authenticator, opaque (encrypted)
S->C  (1 byte)     00                                                 ack (see CORRECTION above)
S->C  (4 bytes)    00000000                                           status = 0
S->C  (89 bytes)  00000055                                            len=85
                    6f 53                                              [APPLICATION 15] AP-REP
                    30 51
                      a0 03 02 01 05                                    pvno = 5
                      a1 03 02 01 0f                                    msg-type = 15 (AP-REP)
                      a2 45 30 43 a0 03 02 01 12 a2 3c 04 3a ...        enc-part, etype=18, cipher (58 bytes, opaque)
S->C  (5 bytes)   52 00000000
```

**GSS framing verdict (item 3 in the brief): raw Kerberos AP-REQ, not
GSS-API-wrapped, not SPNEGO.** The leading tag byte of the client's big
token is `0x6e` = ASN.1 `[APPLICATION 14]` constructed — that is the
`AP-REQ` tag straight from RFC 4120 §5.5.1. A GSS-API InitialContextToken
would start with `0x60` (APPLICATION 0) followed by a mechanism OID
(Kerberos 5 = `06 09 2a 86 48 86 f7 12 01 02 02`); SPNEGO would start with
`0x60` + OID `06 06 2b 06 01 05 05 02`. Neither prefix is present. The
server's reply is the bare `AP-REP` (`[APPLICATION 15]`), same story.
**Implication: a driver does not need any GSS-API/SPNEGO library layer
for this — it needs to build a raw AP-REQ (or call a Kerberos library's
`mk_req`/`sendauth`-equivalent that emits one) and parse a raw AP-REP.**

**SPN**: `netezza/<fqdn>@<REALM>` — service component is the literal
string `netezza` (also sent in plaintext as the sendauth service name in
step 2, so the driver derives the SPN's service component from the same
constant it already sends on the wire, not from guesswork). Host
component is the appliance's FQDN as it appears in its own keytab.
Confirmed by reading the appliance's own keytab (`klist -k
/nz/data/config/krb5.keytab`): the sole entry is
`netezza/nzhost.smart.lab@SMART.LAB`, matching the ticket's sname
byte-for-byte. `krb5.conf` on the appliance sets
`ignore_acceptor_hostname = true`, i.e. this particular server does not
hard-enforce the ticket's host component against its own hostname — do
not rely on that leniency from the client side; always build the SPN
correctly.

**Mutual auth**: the client's AP-REQ sets `ap-options` bit 2
(mutual-required), and the server's reply is a genuine AP-REP (only
producible by a party that decrypted the AP-REQ's authenticator with the
session key) — so mutual authentication was performed in this capture.
Whether the server would *accept* a connection from a client that leaves
mutual-required unset is not shown by this capture (see below).

**Termination into normal flow**: after the AP-REP, the server sends the
identical `R` + int32 framing used for every other auth code, now with
value `0` (`AUTH_REQ_OK`), then `K` (BackendKeyData) — i.e. the GSS
exchange is fully self-contained between one `AUTH_REQ_KRB5` and one
`AUTH_REQ_OK`; there is no separate KRB5-specific "session start" step.
From there the flow is identical to §5 (session bootstrap runs
immediately after `AUTH_REQ_OK`, same as PASSWORD/MD5/SHA256).

**Implementation notes for driver authors**:
- On receiving `AUTH_REQ_KRB5` (code 2), send, in order: the two
  length-prefixed strings `"KRB5_SENDAUTH_V1.0\0"` and `"<service>\0"`
  (service = `netezza`, matching what NPS expects in the SPN), then the
  length-prefixed raw AP-REQ token for SPN `netezza/<host>@<REALM>`
  with `ap-options` mutual-required set.
- Use whatever Kerberos library the target language has (MIT krb5,
  GSSAPI bindings, or a pure-language Kerberos implementation) to build
  the AP-REQ from the caller's ticket cache or keytab — do NOT wrap it in
  a GSS-API generic token or SPNEGO; send the bare AP-REQ bytes.
- Read the single ack byte after the two strings BEFORE writing the AP-REQ
  (see the CORRECTION above — omitting it desyncs the rest of the exchange).
  After the AP-REQ read an int32 status (0 = accepted) and then one
  length-prefixed field containing the raw AP-REP; check its first byte is
  `0x6f` before handing it to a Kerberos library, and optionally complete
  mutual auth with it. Then read the standard `R` + int32 and expect `0`
  (AUTH_REQ_OK).
- If the language's Kerberos support is GSS-API only (Java JGSS, MIT
  `gss_init_sec_context`, .NET), the token it produces is a GSS
  InitialContextToken, NOT a bare AP-REQ. Strip the envelope
  (`0x60 <BER len> 06 <oidlen> <mech OID> <2-byte token id>`) with a real BER
  length parser and assert the remainder starts with `0x6e`; to complete mutual
  auth, re-wrap the server's bare AP-REP in the same envelope with token id
  `02 00`. Live-proven in the C driver against NPS 7.2.1.11: the AP-REP
  verification succeeds, so both directions of the surgery are correct.
- On any Kerberos failure (no valid ticket, KDC unreachable, principal
  unknown), fail before sending anything rather than sending a malformed
  token — this capture has no failure case to confirm what the server
  does with a bad AP-REQ; treat the connection as unusable.

**What this capture does NOT tell us** (do not guess past these):
- The exact semantics of the 4-byte `00000000` status field sent by the server
  immediately before the AP-REP — plausibly a GSS major-status/
  continue-needed word mirroring `krb5_sendauth()`'s return convention,
  but neither the capture nor the live C-driver run (which only ever saw 0)
  can prove that. *Confidence: low.* (The preceding single ack byte is no
  longer in this list — it is confirmed live, see CORRECTION above.)
- Server behavior if the client's AP-REQ does NOT set mutual-required —
  does the server refuse, or silently skip the AP-REP? Not captured.
  *Confidence: none — untested.*
- Ticket-cache vs. keytab-sourced client credentials: this capture shows
  one successful path; whether the wire format differs by credential
  source is not something the wire capture can distinguish (it's a
  client-local decision). *Confidence: none.*
- Channel binding, or any interaction between KRB5 auth and TLS/STARTTLS
  (§3) — this capture is plaintext TCP throughout, no SSL negotiation was
  in play. *Confidence: none — untested combination.*
- Failure-path wire behavior (expired ticket, clock skew, unknown
  principal, replay) — this is a success-only capture; the doc's general
  auth-failure guidance (§4 intro) is the only fallback. *Confidence:
  none — untested.* (The C driver's negative test only covers the
  client-side "no ticket at all" case, which never reaches the wire.)
- Whether `ignore_acceptor_hostname = true` seen on this appliance is an
  IBM default or a site-specific setting; do not assume it is safe to
  build an SPN loosely on the strength of it. *Confidence: low.*

**Update 2026-11-11 (#107):** NPS 7.2 and 11.2 end the GSS (7) exchange with
AUTH_OK and no AP-REP, for every client, so a client cannot verify the server
there. KRB5 sendauth (2) returns an AP-REP, which the client verifies. JDBC
and .NET therefore announce ODBC (2) since 0.2.7. An ODBC session refuses
`REMOTESOURCE 'jdbc'` ("Remotesource option of external table was not
defined to load/unload using a odbc/oledb client"; measured on 7.2 and 11.2),
so those drivers rewrite the option value to `'odbc'`, as Python does.

### Auth code offered per announced client type

Captured live 2026-07-28 against two appliance generations (NPS 7.2.1.11 and
NPS 11.2.1.10), against a database user mapped to Kerberos auth (principal
`TEST@SMART.LAB`, ticket from the ambient credential cache), sweeping the
HSV2 `CLIENT_TYPE` (opcode 8) value 0–15 and reading the auth code offered
at the `'R'` + int32 step immediately after `CLIENT_DONE` — authentication
was never completed, the probe closed the socket right after reading the
code. The same sweep against an ADMIN-style user with plain password/hash
auth (no Kerberos mapping) returned the *same* MD5/SHA256 code for every
client type on both generations — i.e. client type only visibly affects the
offered auth code when the target user is Kerberos-mapped in the first
place; it is not a universal auth-code switch.

**Re-run 2026-07-30 against NPS 11.2.1.10 with a genuinely Kerberos-mapped
user** (the 2026-07-28 NPS 11 column above was inconclusive because no such
user existed yet on that appliance — it had no Kerberos configuration at
all). With Kerberos now enabled on 11.2 and a `USEAUTH=DEFAULT` principal in
place, the sweep was repeated using the same method (raw HSV2 negotiation,
reading the auth code right after `CLIENT_DONE`, socket closed before any
credential is sent):

| client type value | name (if known) | NPS 7.2.1.11 | NPS 11.2.1.10 | notes |
|---|---|---|---|---|
| 0 | NPS_CLIENT (generic) | KRB5 (2) | KRB5 (2) | |
| 1 | nzsql / CLI | KRB5 (2) | KRB5 (2) | matches the original nzsql observation |
| 2 | ODBC / OLEDB | KRB5 (2) | KRB5 (2) | |
| 3 | JDBC / DOTNET | **GSS (7)** | **GSS (7)** | flips to GSS on both generations |
| 4 | (unnamed) | KRB5 (2) | KRB5 (2) | |
| 5 | (unnamed) | KRB5 (2) | KRB5 (2) | |
| 6 | (unnamed) | KRB5 (2) | KRB5 (2) | |
| 7 | (unnamed) | KRB5 (2) | KRB5 (2) | |
| 8 | (unnamed) | KRB5 (2) | KRB5 (2) | |
| 9 | (unnamed) | KRB5 (2) | KRB5 (2) | |
| 10 | (unnamed) | KRB5 (2) | KRB5 (2) | |
| 11 | (unnamed) | **GSS (7)** | **GSS (7)** | flips to GSS on both generations |
| 12 | golang (nzgo) | KRB5 (2) | KRB5 (2) | |
| 13 | python (nzpy) | KRB5 (2) | KRB5 (2) | |
| 14 | (unnamed) | KRB5 (2) | KRB5 (2) | |
| 15 | cyclops | KRB5 (2) | KRB5 (2) | |

No client type was rejected outright at the `CLIENT_TYPE` ack step (every
value in 0–15 got a normal `'N'` ack on both generations) — the divergence
only shows up later, in which auth code the server offers.

**Headline result: NPS 11.2.1.10 reproduces the exact same client-type →
auth-code pattern as NPS 7.2.1.11**, once a real Kerberos-mapped user is
present. Client types 3 and 11 are singled out for GSS (7); every other
value in 0–15 (including 0, 1, 2, and the driver-specific golang/python/
cyclops values) gets legacy KRB5 (2). It is not "native vs non-native" in
general — it is specifically types 3 and 11 that differ from the rest, on
both generations identically. The earlier "SHA256 uniformly, no client-type
effect on NPS 11" reading from 2026-07-28 is now understood to have been an
artifact of testing against a non-Kerberos-mapped account on that
appliance, not a generational difference in the auth-code logic — retracted.

**Practical consequence:** since NPS 11.2.1.10 reproduces the 7.2 pattern
exactly, drivers that announce client type 2 (ODBC) — including the C and
Rust drivers — still only ever get offered KRB5 (2) on 11.2, same as on
7.2. Their code-7 branch therefore does NOT get exercised merely by moving
to 11.2 with an unmodified announced client type; it would only fire if a
driver announced client type 3 or 11 specifically. See Task 2's results
below for which drivers were actually tested and which auth code each one
took live.

**What this capture does NOT tell us** (do not guess past these):
- Why client types 3 and 11 specifically get GSS while all other types
  (0–2, 4–10, 12–15) get KRB5, on either generation — the compiled-in
  decision table inside the appliance backend was not inspected; only its
  observed behavior. *Confidence: none — the mechanism is unknown.*
- Whether the GSS (7) path offered to client types 3/11 is actually
  walkable (i.e. whether the server would accept a real SPNEGO/GSS-API
  token at that point) on either generation from this sweep alone — this
  capture only recorded the offered code, authentication was never
  completed here. (Task 2 below separately tests any driver that actually
  announces client type 3 or 11 and completes the exchange live.)
  *Confidence: none from this sweep alone.*
- Behavior for client type values above 15, or negative/out-of-range
  values — not swept. *Confidence: none — untested.*
- Whether the divergence tracks the *numeric* value 3/11 specifically, or
  some grouping the appliance derives from it (e.g. "JDBC/.NET-like" vs
  everything else) that happens to include exactly those two values in
  this build — cannot be distinguished from a two-point sample per
  generation, and the pattern being IDENTICAL across two generations
  strengthens but does not prove it is that specific grouping rather than
  coincidence. *Confidence: low-medium.*

### 4.x Appliance account shape for Kerberos — check this FIRST

Two rounds of debugging on two different appliances came down to the account,
not the protocol. Before suspecting the driver, run:

```sql
SELECT USERNAME, USEAUTH FROM _V_USER WHERE UPPER(USERNAME) LIKE '%YOURNAME%';
```

**`USEAUTH` must not be `LOCAL`.** An account created with `AUTH LOCAL` is
restricted to passwords and the appliance refuses a Kerberos exchange for it
without saying why. The fix is exactly `ALTER USER X WITH AUTH DEFAULT` —
`WITH AUTHENTICATION`, `AUTH DEFAULT` alone and `WITH USEAUTH` are all
rejected.

**The account must exist, in the case the mapping produces.** With
`USERCASE=MATCHDB` an undelimited name folds to upper case, while a delimited
`"name@REALM"` is case-sensitive. A working lab 7.2 host carries all four
spellings, and copying that shape to a new appliance is the cheapest way to
avoid a one-variant-missing failure:

```sql
CREATE USER ADAM;                  ALTER USER ADAM WITH AUTH DEFAULT;
CREATE USER "ADAM@SMART.LAB";      ALTER USER "ADAM@SMART.LAB" WITH AUTH DEFAULT;
CREATE USER "adam";                ALTER USER "adam" WITH AUTH DEFAULT;
CREATE USER "adam@SMART.LAB";      ALTER USER "adam@SMART.LAB" WITH AUTH DEFAULT;
```

**Enabling Kerberos on the appliance does NOT create accounts.** An 11.2 host
brought up with `SET AUTHENTICATION KERBEROS`, a valid keytab and a correct
`krb5.conf` still refused every client until the accounts existed. The GSS
handshake succeeds first (`gss_accept_sec_context major: 0, minor: 0` in
`/nz/kit/log/postgres/pg.log`) and the rejection happens *after*, at user
lookup — so a working handshake is not evidence of a working login.

**The server log names the cause precisely.** When a client reports something
vague, read it rather than guessing:

```
creds_getuser: user 'ADAM@SMART.LAB' not found in database
connection failed: host=... user=ADAM@SMART.LAB database=SYSTEM
              error=GSSAPI authentication failed for user 'ADAM@SMART.LAB'
```

## 5. Session bootstrap (run once, right after auth)
The reference drivers issue these on connect. A native driver should too:
```
set nz_encoding to 'utf8'
set DateStyle to 'ISO'            (or US/EUROPEAN per datestyle option)
select version(), '<client version string>', ...   -- see version-string rule
SET CLIENT_VERSION = 'Release X.Y.Z'
select ascii(' ') as space, encoding as ccsid from _v_database where objid = current_db
select feature from _v_odbc_feature where spec_level = '3.5'
select identifier_case, current_catalog, current_user
```
- **Version-string rule**: the client version string you send MUST begin
  with the literal word `Release` (e.g. `Release 11.1.0.0`) or the server's
  parser rejects it (IBM/nzalchemy/nzgo both hit this).
- **Capture the server version HERE** (eagerly): `select
  system_software_version from _v_system_info` → e.g. `Release 7.2.1.11-P2
  [Build 7]`; the first integer is the major release (7, 11, …). Do this in
  the bootstrap, NOT lazily mid-query — a lazy probe re-enters the
  connection and desyncs it (nzgo lesson: "Unknown response 0x00").

## 6. Query execution & the ANALYZE trap
- **Simple query**: send `P` message with the SQL; read the response
  stream (`P`, `T` row-desc, `D`/dbos-tuple data, `C` complete, `Z` ready,
  `E` error, `N` notice, `L`).
- **Parameters**: Netezza's newer client types can server-side prepare, but
  the pure protocol path most drivers use is **client-side interpolation**
  of `?` placeholders. TWO hard rules:
  1. **Escape single quotes by doubling them** (`'` → `''`). Backslash is
     LITERAL in Netezza string literals — do NOT escape it (verified NPS
     7.2 + 11.2). Skipping this is a SQL-injection hole (all three forks
     had it or its cousin).
  2. A prepare/describe that appends **`ANALYZE`** to fetch the row shape is
     REFUSED by NPS < 11 for non-ODBC/JDBC clients ("ANALYZE is supported
     only with ODBC, JDBC, OLE-DB Prepared Statements"). On NPS < 11, skip
     the describe and let execution return its own row description.
- Do NOT lowercase the whole query for keyword detection — it corrupts
  double-quoted identifiers. Lowercase a throwaway copy only.

## 7. External tables (bulk load/unload) — the high-value path
`CREATE EXTERNAL TABLE '<file>' USING (REMOTESOURCE '<lit>' ...) AS SELECT …`
(unload) and `INSERT INTO t SELECT * FROM EXTERNAL '<file>' USING (…)`
(load). The driver implements the client side of the data channel:
- **A load that cannot read its file** (live, NPS 7.2 and 11.2, #29): after
  the version exchange of `l`, the client must answer `EXTAB_SOCK_ERROR`
  (int32 2), then the message and the object, each an int16 length and the
  bytes: the same frame as the server's own ERROR in an unload. The code
  alone, or no answer, makes the server wait for ever. The server then
  sends `ERROR: Transaction rolled back by client` and ENDS THE SESSION, so
  the driver must report the file error and treat the connection as
  closed. `DONE` is not an answer: it reads as an empty file.
- Backend control bytes: `u` = init unload (reads filename), `U` = unload
  data blocks (EXTAB_SOCK_DATA / DONE / ERROR), `l` = load (client reads
  the local file and streams it up), `x` = parser abort, `e` = fetch
  BE-produced log file.
- **REMOTESOURCE literal**: if you announced as ODBC (the universal client type,
  §2), just always use `'odbc'` — it works on every generation. (If you
  kept a native client type, you must rewrite the literal per generation:
  native on NPS ≥ 11, `'odbc'` on NPS < 11.) The data-channel byte protocol
  is identical across generations either way.
- Log/bad files: default LogDir to a writable temp path; a bad path must be
  a returned error, not a panic (Windows bit nzgo here).

## 8. Data types (dbos tuple decoding)
Results come as NPS "dbos tuples", not plain PG rows. Key type facts:
- **CHAR / VARCHAR are LATIN9 (ISO 8859-15)** on the wire even when
  `nz_encoding=utf8`. Decode them as LATIN9 (Latin-1 with 8 substitutions:
  0xA4=€ 0xA6=Š 0xA8=š 0xB4=Ž 0xB8=ž 0xBC=Œ 0xBD=œ 0xBE=Ÿ). **NCHAR /
  NVARCHAR / TEXT / JSON are UTF-8.** Decoding CHAR/VARCHAR as UTF-8 or
  Latin-1 silently corrupts €/Š/ž/œ/Ÿ — the #1 charset bug in every driver.
- The server REQUIRES NFC-normalised UTF-8 on input (rejects NFD).
- Non-LATIN9 chars inserted into CHAR/VARCHAR are silently replaced with
  `?` — international data belongs in NVARCHAR.
- `abstime` (OID 702) is a 4-byte Unix-epoch-seconds timestamp.
- NUMERIC uses a base-10000 digit-array encoding.
- BOOL, INT2/4/8, FLOAT4/8, DATE/TIME/TIMESTAMP/TIMETZ, BYTEA, VARBINARY,
  GEOMETRY, JSON/JSONB/JSONPATH are all present.
- dbos tuple header size differs by client class (16 for IPS_CLIENT).

## 9. Type OIDs (subset, from oid tables)
```
char=18  int8=20  int2=21  int4=23  text=25  float4=700  float8=701
bpchar=1042  varchar=1043  date=1082  time=1083  timestamp=1114  numeric=1700
nchar=2522  nvarchar=2530  abstime=702  bool=16  bytea=17
```

## 10. Container / environment gotchas (apply in any language)
- OS-user lookup for the handshake CLIENT_OS_USER: guard it. On
  arbitrary-UID containers (OpenShift/scratch) there is no passwd entry and
  a naive lookup fails — fall back to `$USER`/`$LOGNAME`/`unknown`, never
  crash the connection.
- Do not write a log file to the process CWD at import/init; make logging
  opt-in and, if file-based, PID-suffixed (multi-process safety).

## Reference implementations (ours, for cross-checking)
- Python: `../smartwire-python/` (nzpy fork, package `smartwire` 0.2.12)
- Go: `../smartwire-go/driver-src/` (nzgo 12.0.12+smart.5)
- SQLAlchemy dialect: `../smartwire-sqlalchemy/`
Lab appliances: the NPS 7.2 lab appliance (NPS 7.2.1.11), the NPS 11.2 lab appliance
(NPS 11.2.1.10), a second NPS 7.2 appliance (NPS 7.2.1.11-P4); DB creds
the lab admin login (local config only).

---

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
