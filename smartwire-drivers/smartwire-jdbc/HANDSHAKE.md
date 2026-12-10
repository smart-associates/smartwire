# NPS connect sequence — exact byte layout (for the increment-1 port)

Extracted verbatim from the verified nzgo reference. Every message is
length-prefixed: build `[int32 len][payload…]` where `len` counts the 4
length bytes too (nzgo's `writeBuf(0)` reserves 4 bytes, appends payload,
then `wrap()` writes the total length into the first 4). All integers are
**big-endian**. Reads: `recvSingleByte()` for control bytes, `recv_n_bytes(n)`
for fixed reads. This makes increment 1 a mechanical port — no re-reading nzgo.

## Order (conn.startup)
1. Version negotiation
2. `Conn_secure_session` (SSL_NEGOTIATE with securityLevel)
3. Handshake: `hsVersion` 6/4 → `send_handshake_version4`; 5/3/2 →
   `send_handshake_version2`  (DB name is sent inside the handshake step)
4. `Conn_authenticate`
5. bootstrap queries (PROTOCOL.md §5), incl. eager `_v_system_info` probe
   — though with client type = JDBC (3) the version gymnastics are moot.

## 1. Version negotiation
Send `[len][int16 opcode=HSV2_CLIENT_BEGIN(1)][int16 version=CP_VERSION_6(6)]`.
Loop reading one control byte:
- `'N'` → accepted; `hsVersion = version`; done.
- `'M'` → unsupported; read one more byte = ASCII digit '2'..'5'; set
  `version = CP_VERSION_<digit>`; resend the CLIENT_BEGIN packet; loop.
- `'E'` → fatal ("Bad attribute value"); anything else → fatal.

## 2. Conn_secure_session  (securityLevel 0 = preferUnsecured)
Send `[len][int16 opcode=HSV2_SSL_NEGOTIATE(11)][int32 securityLevel]`.
For securityLevel 0 the server proceeds unsecured; if it answers `'S'` it
wants TLS (upgrade the socket then send HSV2_SSL_CONNECT(12)). `information`
loops to 0 when done. (TLS is increment 3; start with securityLevel=0.)

## 3a. send_handshake_version2  (hsVersion 5/3/2)
Each sub-message is its own length-prefixed packet; after each (except
CLIENT_DONE) read one byte, expect `'N'` (ok) / `'E'` (fail):
- `HSV2_USER(3)`      : `int16 opcode` + `string user`  (string = bytes + NUL)
- `HSV2_PROTOCOL(9)`  : `int16 opcode` + `int16 protocol1` + `int16 protocol2`
- `HSV2_REMOTE_PID(6)`: `int16 opcode` + `int32 pid`
- `HSV2_CLIENT_TYPE(8)`: `int16 opcode` + `int16 3` **(JDBC — the universal client type)**
  - if hsVersion == CP_VERSION_5: then `HSV2_64BIT_VARLENA_ENABLED(17)` :
    `int16 opcode` + `int16 IPS_CLIENT(1)`
- `HSV2_CLIENT_DONE(1000)`: `int16 opcode` + `string ""` (no read after)
DB name: `Conn_send_database` sends `[len][int16 HSV2_DB(2)][string dbname]`,
read `'N'` ok / `'E'` fail. (Called in the startup DB step.)

## 3b. send_handshake_version4  (hsVersion 6/4) — TODO read+port
Newer layout; the NPS 11.2 lab appliance (NPS 11) likely negotiates CP_VERSION_6. Port from
nzgo `Conn_send_handshake_version4` (conn.go). Same primitives.

## 4. Conn_authenticate
Read one byte, expect `'R'` (if `'N'` first, read again). If not `'R'`,
read the error string and fail. Then `recv_n_bytes(4)` → int32 auth code:
- `AUTH_REQ_OK(0)`       : done.
- `AUTH_REQ_PASSWORD(3)` : send `[len,'p'][string password]`; process resp.
- `AUTH_REQ_MD5(5)`      : `recv_n_bytes(2)` salt; `md5(salt || password)`;
  base64, strip trailing `=`; send `[len,'p'][string digest]`; process resp.
- `AUTH_REQ_SHA256(6)`   : same as MD5 with sha256.
- JWT password → send verbatim, skip hashing.
Note the message-type byte: `writeBuf('p')` puts `'p'` as the first byte,
then the 4-byte length overwrites — i.e. the response packet is
`['p'][int32 len][string]`. (Match nzgo's `wrap()` exactly: it writes len
starting at pos; for `writeBuf('p')` pos=0 so byte0='p' is preserved by the
`[1:]`… — verify against a live capture during the port.)
After auth: server sends `K` (BackendKeyData: pid+key) and `Z` (ready).

## 5. Query + response (simple query, no params)
Send `['P'][int32 0xFFFFFFFF][query bytes][NUL]` (nzgo simpleQuery uses the
`\xFF\xFF\xFF\xFF` command marker; the parameterised path uses an int32
command number). Read control-byte stream:
`P`(portal), `T`(row desc → column OIDs/types), `D` or dbos `X`/`Y` tuples,
`C`(complete), `Z`(ready), `E`(error), `N`(notice), `L`. For results NPS
sends **dbos tuples** (`X` = column descriptors, `Y` = data) — decode per
PROTOCOL.md §8; CHAR/VARCHAR via Latin9, NVARCHAR/etc UTF-8.

## Increment-1 test (must pass on the NPS 7.2 lab appliance AND the NPS 11.2 lab appliance before removing the throw)
```
DriverManager.getConnection("jdbc:smartwire://nzhost.smart.lab:5480/DEVELOPMENT?user=admin&password=password&securityLevel=0")
  → SELECT 1                              (int decode)
  → SELECT system_software_version ...    (varchar decode)
  → SELECT 'café €'::nvarchar(20)          (utf8 decode)
```
Then the same against nzhost2.smart.lab (NPS 11). Cross-check every byte against a
parallel nzgo `logLevel=DEBUG` capture of the identical connection.
