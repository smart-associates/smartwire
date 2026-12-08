# TLS certificates on IBM® Netezza®: what you have, and how to replace it safely

Practical guide for anyone using the smartwire drivers who wants **verified** TLS
rather than merely encrypted TLS.

**You do not need to read this to use the drivers.** They work against every
appliance we have tested, including ones whose certificate expired in 2008.
Certificate verification is **opt-in** precisely so that a broken default cannot
stop you connecting. This document is for when you want the stronger guarantee.

---

## 1. What your appliance is almost certainly serving

An appliance serves its certificate from a **template in the NPS kit**, and those
templates ship expired. Measured on four systems at their installed defaults
(two 7.2 racks, an 11.2 install, an 11.3 install):

| Generation | Certificate served | Signature | Key | Expired |
|---|---|---|---|---|
| 7.x | `CN=PSPL` | **md5WithRSAEncryption** | **1024-bit** | **7 Jun 2008** |
| 11.x | `CN=dashDB` | sha512WithRSAEncryption | 4096-bit | 13 Sep 2025 |

Every system we checked was serving an expired certificate, and **no template on
any of them was valid** — the unused template was expired too, on one rack since
2014. None carries a `subjectAltName`, so hostname checking cannot pass against
any of them even ignoring expiry.

The background story is written up separately in
[`../docs/articles/netezza-default-tls-certificate.md`](../docs/articles/netezza-default-tls-certificate.md).
The short version: the copy in `$NZ_DATA_DIR/security/` is an **output**, not a
setting — `nzstart` overwrites it from the kit template on every start — which is
why the obvious fix appears to work and silently reverts.

### What that means in practice

Your traffic **is encrypted**. What you do not have is any assurance about *who
you are talking to*: because no client can verify that certificate, every client
runs with verification off, and a client with verification off accepts *any*
certificate. Someone able to redirect the connection presents their own, decrypts
everything, and forwards it on.

So the exposure is not "someone reads your traffic". It is "anyone who can get
between a client and the appliance can read and change all of it, and the client
cannot tell". Whether that matters is a decision about your network, not a
universal emergency.

## 2. Generating a replacement certificate safely

"Safely" is doing work here. Six things matter, and most guides skip at least
two.

**1. Generate the private key ON the appliance.** A key that never leaves the
host it protects cannot be intercepted in transit or left in a shell history, a
scratch directory, or a ticket attachment. Nothing below copies a key over the
network.

**2. Never distribute the key. Distribute the certificate.** Clients need the
certificate to pin. If you find yourself sending a `server-key.pem` to anyone,
stop.

**3. Fix the key's permissions.** The shipped templates leave the **private key
world-readable** (`0444`/`0664`). Any local account can read it. `nzstart` runs as
`nz`, so `0400 nz:nz` is sufficient and correct.

**4. Put real SANs in it, and do not derive them.** Modern hostname verification
ignores `CN` and reads `subjectAltName`. Derivation is where this goes wrong: on
one system we rotated, `hostname -f` returned a **short name with no domain** and
`getent hosts` resolved it to **`::1`** — a derived SAN would have been the IPv6
loopback. That certificate installs cleanly, looks right, and can never match a
client. List the names and addresses **clients actually use**, including a second
address if the appliance is reached on more than one network.

**5. Prefer self-signed unless you have a PKI requirement.** A self-signed
certificate is its own trust anchor, so any client can pin it directly.
Certificates *issued by* something else are the awkward case, because the
appliance sends only the leaf with no intermediate — a client pinning that leaf
must be able to treat a non-self-signed certificate as an anchor, and not all
can. If you must use an internal CA, distribute the **CA** certificate instead of
the leaf.

**6. Give it a long life and check the key/cert pair before installing.** A
mismatched pair leaves the appliance unable to start TLS at all. Verify the
moduli match *before* the files go anywhere near the kit.

### The commands

Run as `root` on the appliance.

```sh
KIT=$NZ_KIT_DIR/share/security          # e.g. /nz/kit/share/security

# CHECK these rather than assuming; fill in what clients actually connect to.
hostname -f; hostname -s; getent hosts "$(hostname -f)"; ip -4 addr show | grep inet

CN="nzhost.example.com"
SANS="DNS:nzhost.example.com, DNS:nzhost, IP:10.0.0.5"

# BACK UP the templates — this is your rollback.
BK=/root/nz-cert-backup-$(date +%Y%m%d%H%M%S); mkdir -p "$BK"
cp -p "$KIT"/server-cert*.pem.sample "$KIT"/server-key*.pem.sample "$BK/"

TMP=$(mktemp -d)
cat > "$TMP/ext.cnf" <<EOF
[req]
distinguished_name = dn
prompt             = no
[dn]
C  = GB
O  = Your Organisation
CN = $CN
[v3]
basicConstraints       = critical,CA:TRUE
keyUsage               = critical,digitalSignature,keyEncipherment,keyCertSign
extendedKeyUsage       = serverAuth
subjectAltName         = $SANS
subjectKeyIdentifier   = hash
EOF

openssl genrsa -out "$TMP/k.pem" 2048
openssl req  -new -key "$TMP/k.pem" -out "$TMP/c.csr" -config "$TMP/ext.cnf"
openssl x509 -req -in "$TMP/c.csr" -signkey "$TMP/k.pem" -out "$TMP/c.pem" \
        -days 3650 -sha256 -extfile "$TMP/ext.cnf" -extensions v3

# The pair MUST match, or TLS will not start.
[ "$(openssl x509 -noout -modulus -in "$TMP/c.pem" | openssl md5)" = \
  "$(openssl rsa  -noout -modulus -in "$TMP/k.pem" | openssl md5)" ] \
  || { echo "key/cert mismatch — do not install"; exit 1; }

# Install over BOTH template pairs (see below). Certificate public, key 0400.
for cf in server-cert.pem.sample server-cert-sp800-131a.pem.sample; do
    [ -e "$KIT/$cf" ] && install -o nz -g nz -m 0444 "$TMP/c.pem" "$KIT/$cf"
done
for kf in server-key.pem.sample server-key-sp800-131a.pem.sample; do
    [ -e "$KIT/$kf" ] && install -o nz -g nz -m 0400 "$TMP/k.pem" "$KIT/$kf"
done

cp "$TMP/c.pem" /root/appliance-cert.pem     # give THIS to clients
rm -rf "$TMP"
```

### Why both template pairs

There are two, and which one is deployed depends on whether the system runs in
SP800-131A mode:

| Mode | Certificate template | Key template |
|---|---|---|
| normal | `server-cert.pem.sample` | `server-key.pem.sample` |
| SP800-131A | `server-cert-sp800-131a.pem.sample` | `server-key-sp800-131a.pem.sample` |

Replacing both with the same certificate means it is correct either way, and a
later mode change cannot bring a stale template back into service. A certificate
meeting SP800-131A (RSA ≥2048 + SHA-256) is valid in normal mode too. Compare the
file sizes in `$NZ_DATA_DIR/security` against the templates to see which pair your
system currently deploys.

## 3. Restart, and the trap waiting for you

The postmaster builds its TLS context at startup, so a running system keeps
serving the old certificate. As `nz`:

```sh
nzstop -timeout 180
nzstart
nzstate                       # wait for "System state is 'Online'"
```

**On a simulator or VM-based system, `nzstop` does not stop the SPUs.** It says
so, in a line that is easy to miss. That matters on restart: the host waits for
each SPU to *request* a boot image, and an SPU only does that when it genuinely
reboots. SPUs left running never ask, so the system sits in `Discovering` until
the app-download timeout, tries to power-cycle them, fails (`Failed to get
initCall`; the AMM console does not exist in a simulated rack) and retries on a
~13-minute loop indefinitely.

Two tells:

```sh
nzpush -all status -s
#  spu0101: ... uptime: 16:49    nzinit: stopped    <-- hours of uptime = never rebooted
```

and `$NZ_KIT_DIR/log/bootsvr/bootsvr.log` containing **no** `Responded to boot
request` lines, where a healthy start logs one per SPU.

The fix:

```sh
nzpush -all reboot   # "NPS shutdown FAILED!" is expected: NPS was already stopped
```

Online roughly six minutes later, with `nzpush -all status -s` reporting
`nps: ready`.

## 4. Verify it — and do not accept "it connected"

This is the step people get wrong. **A verification setting that is silently
ignored also connects.** In some stacks the classic error — a certificate
callback that returns "trusted" unconditionally — connects exactly like real
verification. So a successful connection proves nothing on its own.

Check the **negative** case:

- verification on, **no** trusted certificate configured → must be **REFUSED**
- verification on, certificate pinned → must **succeed**

If both succeed, nothing is being verified.

With the C driver:

```c
smartwire_opts o; memset(&o, 0, sizeof o);
o.host = "nzhost.example.com";      /* a NAME, not an IP, unless the cert has an IP SAN */
o.port = 5480; o.database = "DEVELOPMENT";
o.user = "admin"; o.password = "...";
o.security_level = 3;               /* only TLS: never fall back to cleartext */
o.ssl_verify     = "full";          /* chain + hostname; "ca" = chain only */
o.ssl_root_cert  = "/etc/smartwire/appliance-cert.pem";
```

JDBC:

```
jdbc:smartwire://nzhost.example.com:5480/DEVELOPMENT?user=admin&password=...\
&securityLevel=3&sslVerify=full&sslRootCert=/etc/smartwire/appliance-cert.pem
```

.NET:

```
Host=nzhost.example.com;Database=DEVELOPMENT;Username=admin;Password=...;
SecurityLevel=3;SslVerify=full;SslRootCert=/etc/smartwire/appliance-cert.pem
```

Python (sync `smartwire`, #74):

```python
smartwire.connect(host="nzhost.example.com", port=5480, database="DEVELOPMENT",
                  user="admin", password="...", securityLevel=3,
                  ssl={"ssl_verify": "full",
                       "ca_certs": "/etc/smartwire/appliance-cert.pem"})
```

A `ca_certs` without `ssl_verify` means `ca` (chain only), as before.

`sslRootCert` on its own implies `ca`. Modes: `none` (encrypt only, the default),
`ca` (validate the chain), `full` (chain **and** hostname).

**Use security level 3 with verification.** The server sends its answer to the
TLS request in cleartext, before any TLS exists. An on-path attacker can answer
"no TLS" and so remove the encryption and the certificate check together. The
drivers therefore refuse a cleartext answer when `ssl_verify` is `ca` or `full`,
or when a root certificate is set, at every security level. Level 3 states the
same requirement explicitly, and it also protects a connection that sets no
verification option.

**Getting the certificate without appliance shell access:** the C driver exposes
`smartwire_tls_peer_cert_pem()`, which returns the certificate the appliance
presented on the current connection. Connect once with the default `none`, write
the PEM out, then reconnect with it pinned. Treat that as trust-on-first-use — it
is only as trustworthy as the network at that moment, so confirm the fingerprint
out of band before relying on it in production.

## 5. Known limits, stated plainly

**An NPS upgrade undoes this.** The templates live in the kit, so a new kit
restores the factory certificate and the next restart deploys it. Re-apply after
every upgrade and add a certificate check to post-upgrade validation.

**On NPS 7.x you may have to enable TLS 1.2 explicitly — this one is worth
checking first.** A 7.2 rack we tested refused the handshake with `unsupported
protocol` *before any certificate was considered*. At that time the client
permitted legacy protocol versions and low-strength parameters, and a
permissive OpenSSL configuration did not help either.

Since release 0.2.8 (#179), **every driver offers TLS 1.2 or later only**, and
none uses OpenSSL security level 0. Both appliance generations that we measured
accept this setting, and both refuse TLS 1.0 and TLS 1.1. Against a 7.x rack
that is not configured for TLS 1.2, the driver refuses the connection and the
error names the fix: "set enable_tls_v12 = true in postgresql.conf (NPS 7.x)
and restart". The server-side change below is then the only way to get TLS. If
the server answers the TLS request with bytes that are not TLS, the error says
to check the host and port. A client cannot lower the floor.

The cause is that NPS 7.x has explicit per-protocol switches in
`$NZ_DATA_DIR/postgresql.conf`, and on that rack **none of them were set**. A
working rack of the same version and patch level had:

```
enable_tls_v12 = true
enable_ssl_v3  = false
enable_tls_v10 = false
ssl_cipher_list_append = '!SSLv3:!RC4:!MD5:!3DES'
```

while the failing one had only `ssl = true`. Unset, it offers SSLv3/TLS 1.0 —
and **current OpenSSL has SSLv3 compiled out entirely**, so no client-side
setting can reach it. Both machines ran the same OpenSSL and both were *capable*
of TLS 1.2; only one was configured for it.

So if TLS fails against a 7.x appliance with a protocol error, add those lines
(back the file up first) and restart. It needs the same restart as a certificate
change, so do both at once. Until then, a connection can use cleartext only when
the appliance declines TLS, the security level is below 3 and no verification is
requested. A failed handshake gives the real OpenSSL reason rather than a bare
"handshake failed".

**JDBC to NPS 7.x needs a JVM that allows static-RSA key exchange.** NPS 7.x
offers only `TLS_RSA_*` cipher suites (no ECDHE or DHE). Upstream JDK builds,
such as Temurin, list `TLS_RSA_*` in `jdk.tls.disabledAlgorithms`, so the TLS
handshake fails with `handshake_failure`. RHEL OpenJDK uses the system crypto
policy, which allows static RSA, so it connects. NPS 11.x negotiates ECDHE and
works with every JVM. The setting applies to the whole JVM, so the driver does
not change it. When the handshake fails for this reason, the driver error names
the fix. To allow static RSA in one JVM:

1. Print the JVM list: `java -XshowSettings:security:properties -version`.
2. Copy the `jdk.tls.disabledAlgorithms` value without the `TLS_RSA_*` entry into a file, for example `allow-static-rsa.security`:

   ```
   jdk.tls.disabledAlgorithms=SSLv3, TLSv1, TLSv1.1, DTLSv1.0, RC4, DES, \
       MD5withRSA, DH keySize < 1024, EC keySize < 224, 3DES_EDE_CBC, anon, \
       NULL, ECDH, rsa_pkcs1_sha1 usage HandshakeSignature, \
       ecdsa_sha1 usage HandshakeSignature, dsa_sha1 usage HandshakeSignature
   ```

3. Start the JVM with `-Djava.security.properties=/path/to/allow-static-rsa.security`.

Use one `=`: the file then overrides only that property. Two `==` replace the
whole `java.security` file. The example list is from Temurin 17; copy the list
from your own JVM. Static RSA has no forward secrecy (see the next paragraph), so prefer
NPS 11.x where you can.

**NPS 7.2 sessions have no forward secrecy (#134).** NPS 7.2 negotiates static
RSA key exchange (`AES256-SHA256`). Anyone who records the traffic and later
obtains the server's private key can decrypt it. NPS 11.2 negotiates ECDHE,
which has forward secrecy. A client cannot change this: the 7.2 appliance
accepts no forward-secret suite. Each driver therefore does two things:

- It logs one warning for each connection whose session has no forward secrecy.
  The warning names the protocol and the cipher.
- The option `require_forward_secrecy` (`requireForwardSecrecy` in JDBC and PHP,
  `RequireForwardSecrecy` in .NET) refuses such a session. The driver
  closes the connection before it sends any login byte. The option also
  refuses a cleartext session. Against NPS 7.2 it always refuses, so use it
  only for NPS 11.x.

Verification does not add forward secrecy. Read
[`../docs/security/tls-and-post-quantum.md`](../docs/security/tls-and-post-quantum.md)
for the mitigations, and for why no driver can use a post-quantum key exchange
with today's appliances.

**Verification stays opt-in in the drivers, permanently.** Appliances in the
field have the broken default. Turning verification on by default would break
every working TLS connection the moment someone upgraded a driver, which is the
fastest way to make people disable it for good.

## 6. If you would rather not do this yourself

Rotating certificates across an estate, working out which template each system
deploys, handling the SPU restart behaviour, and proving verification actually
works are all things we do routinely. Smart Associates can carry out the rotation
and hand back the client-side configuration and proof. Get in touch.

---

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
