# Rotating the NPS server TLS certificate


**Applies to:** IBM® Netezza® / PureData® for Analytics, NPS 7.x and 11.x
(including simulator installs).

**Why you are here:** an NPS appliance serves its TLS certificate from a
*template in the kit*, and that template is a **factory certificate that
expired years ago**. Any client that actually verifies the certificate will
refuse the connection. Encryption still works; authentication of the server does
not.

---

## 1. What is wrong out of the box

Measured on four systems at their installed defaults — NPS 7.2.1.11-P2,
7.2.1.11-P4, 11.2.1.10 and 11.3.0.2-IF1. **Every one was serving an expired
certificate**, but which one depends on the generation:

| Generation | Certificate served | Signature | Key | Expired |
|---|---|---|---|---|
| 7.x | `CN=PSPL` (O=Persistent) | **md5WithRSAEncryption** | **1024-bit** | **7 Jun 2008** |
| 11.x | `CN=dashDB` (O=IBM-Netezza) | sha512WithRSAEncryption | 4096-bit | **13 Sep 2025** |

These come from the two templates below. **No template on any of the four
systems was valid** — the unused pair was expired too (2008 on the 11.x hosts,
and as far back as **August 2014** on one 7.2 rack), so there is no combination
that yields a working certificate.

None of them carries a `subjectAltName`, so hostname verification cannot succeed
against any of them even before expiry is considered. The common names are
build-machine artefacts (`PSPL` is a vendor's initials, `dashDB` a different
product), so there was never a hostname there to match.

The 7.x certificate is the serious one: **MD5-signed and 1024-bit, issued in
2007**. MD5 signatures have been considered forgeable for well over a decade, and
most current TLS stacks will not accept that certificate at their default
security level *at all* — which is why clients that talk to Netezza tend to end
up with verification disabled, and then stay that way.

Note that the 2008 MD5 certificate is **still shipped in NPS 11.3 kits** (seen in
a kit installed September 2025), so this is not only a 7.x concern: it is dormant
there rather than absent, and a mode change can bring it into service.

**None of this is a misconfiguration.** It is the shipped default, so unless
somebody has deliberately replaced the templates, this is the state of the
system.

## 2. Why editing `$NZ_DATA_DIR/security` does not work

The obvious move — drop a good certificate into the data directory — appears to
work and then silently reverts. `nzstart` copies the kit template over it on
**every start**:

```sh
# from $NZ_KIT_DIR/bin/nzstart
cp -f $sourceCertificateDir/server-cert.pem.sample "$NZ_DATA_DIR"/security/server-cert.pem
cp -f $sourceCertificateDir/server-key.pem.sample  "$NZ_DATA_DIR"/security/server-key.pem
```

So `$NZ_DATA_DIR/security/server-cert.pem` is an **output**, not a setting.
That single line is why a 2007 certificate is still in service in 2026: every
restart restores it.

**The file you must replace is the template in
`$NZ_KIT_DIR/share/security/`.**

There are two template pairs and which one is used depends on whether the system
is running in SP800-131A mode:

| Mode | Certificate template | Key template |
|---|---|---|
| normal | `server-cert.pem.sample` | `server-key.pem.sample` |
| SP800-131A | `server-cert-sp800-131a.pem.sample` | `server-key-sp800-131a.pem.sample` |

Rather than work out which applies, **replace both pairs with the same
certificate.** A certificate that satisfies SP800-131A (RSA ≥2048 + SHA-256) is
valid in normal mode too, so one certificate is correct either way and the
system cannot be left serving a stale template after a mode change.

> Check the sizes of the files in `$NZ_DATA_DIR/security` against the templates
> to see which pair your system is actually deploying.

## 3. Rotate it

Run as `root` on the appliance. The private key is generated **on the
appliance** and never crosses the network.

> **Set `CN` and the SANs explicitly — do not derive them.** It is tempting to
> take them from `hostname -f` and `getent hosts`, and on a domain-joined rack
> that works. It is not safe in general: on one system tested here `hostname -f`
> returned a **short name with no domain**, and `getent hosts` resolved it to
> **`::1`** — so a derived SAN would have been the IPv6 loopback. That produces a
> certificate that looks right, installs cleanly, and can never match a client
> connection. Check what the commands actually return before trusting them, and
> list the names and addresses **clients really use** — including a second
> address if the appliance is reached on more than one network.

```sh
KIT=$NZ_KIT_DIR/share/security          # e.g. /nz/kit/share/security

# CHECK these, do not assume. Fill in what clients actually connect to.
hostname -f; hostname -s; getent hosts "$(hostname -f)"; ip -4 addr show | grep inet

CN="nzhost.example.com"                 # what clients type
SANS="DNS:nzhost.example.com, DNS:nzhost, IP:10.0.0.5"   # every name/address in use

# 1. BACK UP the templates. Keep these: they are your rollback.
BK=/root/nz-cert-backup-$(date +%Y%m%d%H%M%S); mkdir -p "$BK"
cp -p "$KIT"/server-cert*.pem.sample "$KIT"/server-key*.pem.sample "$BK/"

# 2. Describe the certificate. The SANs are the part people forget, and they
#    are what makes full hostname verification possible.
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

# 3. Generate. Self-signed on purpose (see the note below). 10-year validity so
#    this does not quietly expire again.
openssl genrsa -out "$TMP/k.pem" 2048
openssl req -new -key "$TMP/k.pem" -out "$TMP/c.csr" -config "$TMP/ext.cnf"
openssl x509 -req -in "$TMP/c.csr" -signkey "$TMP/k.pem" -out "$TMP/c.pem" \
        -days 3650 -sha256 -extfile "$TMP/ext.cnf" -extensions v3

# 4. Prove the key and certificate match BEFORE installing them. Getting this
#    wrong leaves the system unable to start TLS.
[ "$(openssl x509 -noout -modulus -in "$TMP/c.pem" | openssl md5)" = \
  "$(openssl rsa  -noout -modulus -in "$TMP/k.pem" | openssl md5)" ] \
  || { echo "key/cert mismatch - do not install"; exit 1; }

# 5. Install over BOTH template pairs. Note the key permissions: the shipped
#    templates leave the PRIVATE KEY world-readable (0444/0664), which is worth
#    correcting while you are here. nzstart runs as nz, so 0400 nz:nz is enough.
for cf in server-cert.pem.sample server-cert-sp800-131a.pem.sample; do
    install -o nz -g nz -m 0444 "$TMP/c.pem" "$KIT/$cf"
done
for kf in server-key.pem.sample server-key-sp800-131a.pem.sample; do
    install -o nz -g nz -m 0400 "$TMP/k.pem" "$KIT/$kf"
done

# 6. Keep a copy of the CERTIFICATE (not the key) to distribute to clients.
cp "$TMP/c.pem" /root/appliance-cert.pem
rm -rf "$TMP"
```

### Restart is required

The postmaster builds its TLS context at startup, so a running system keeps
serving the old certificate. As `nz`:

```sh
nzstop -timeout 180
nzstart
nzstate              # wait for "System state is 'Online'"
```

A restart drops all sessions. `nzstart` passes through `Discovering` /
`Initialized` before `Online`; on a full rack this takes a few minutes.

#### If it sticks in `Discovering`: the SPU VMs need rebooting too

On a simulator or VM-based system, **`nzstop` does not stop the SPUs** — it says
so, easily missed in the output:

```
Warning: nzstop does not stop SPU virtual machines!
```

That matters on restart. The host waits for each SPU to *request* a boot image,
and an SPU only does that when it actually reboots. SPUs left running from the
previous boot never ask, so the system sits in `Discovering` until the
app-download timeout, power-cycles them, fails (`Failed to get initCall`,
`getconsole ... returned non-zero exit status :1` — the AMM console does not work
in a simulated rack), and retries on a ~13-minute loop indefinitely.

Confirm it with:

```sh
nzpush -all status -s
#  spu0101: ... uptime: 16:49    nzinit: stopped     <-- hours of uptime = never rebooted
```

Two tells: **uptime far longer than the restart** and **`nzinit: stopped`**. In
`$NZ_KIT_DIR/log/bootsvr/bootsvr.log` you will see *no* "Responded to boot
request" lines, where a healthy start has one per SPU.

The fix is to reboot the SPUs so they re-request boot:

```sh
nzpush -all reboot     # "NPS shutdown FAILED!" here is expected — NPS was already stopped
```

Then wait for `Online`, and confirm `nzpush -all status -s` reports `nps: ready`
with a fresh uptime. Measured recovery on one such system: ~6 minutes.

This is not certificate-specific — it applies to any restart of a VM-based NPS —
but it will bite you here, because rotating the certificate is what makes you
restart in the first place.

### Self-signed, or a real CA?

Self-signed is recommended here, and not out of laziness: a self-signed
certificate is **its own trust anchor**, so a client can pin it and verify
against it directly. Appliance certificates that are *issued by* something else
are the awkward case — the appliance sends only the leaf, with no intermediate,
so a client pinning that leaf must be able to treat a non-self-signed
certificate as an anchor (OpenSSL needs `X509_V_FLAG_PARTIAL_CHAIN`; Java gets
it implicitly from a KeyStore trust entry). Not every client can. Self-signed
avoids the whole problem.

If your organisation requires a proper PKI, issue from your internal CA and
distribute the **CA** certificate to clients instead of the leaf.

## 4. Verify it

On the appliance:

```sh
openssl x509 -in $NZ_DATA_DIR/security/server-cert.pem -noout -subject -dates -text \
  | grep -E "subject=|Not (Before|After)|DNS:|Signature Algorithm"
```

The data-directory copy should now be *your* certificate. If it is still the old
one, `nzstart` restored a template you did not replace — check both pairs.

From a client, confirm a verifying connection actually succeeds. With the
smartwire C driver:

```c
smartwire_opts o; memset(&o, 0, sizeof o);
o.host = "nzhost.example.com";     /* a NAME, not an IP, for ssl_verify="full" */
o.port = 5480; o.database = "DEVELOPMENT";
o.user = "admin"; o.password = "...";
o.security_level  = 2;             /* prefer TLS */
o.ssl_verify      = "full";        /* chain + hostname */
o.ssl_root_cert   = "/etc/smartwire/appliance-cert.pem";
```

Do not treat "it connected" as proof on its own — an ignored verification
setting also connects. Confirm the negative case too: the same connection with
`ssl_root_cert` unset must be **refused**. If both succeed, nothing is being
verified.

`smartwire_tls_peer_cert_pem()` returns the certificate the appliance actually
presented, which is the quickest way to see what a given system is serving
without shell access to it.

## 5. Rolling back

```sh
cp -p /root/nz-cert-backup-<stamp>/*.sample $NZ_KIT_DIR/share/security/
# then nzstop / nzstart
```

## 6. What to tell clients afterwards

- Distribute the **certificate**, never the key.
- Clients must connect **by hostname**, not IP, for hostname verification —
  unless the certificate carries an `IP:` SAN as above. (This matches the
  Kerberos requirement, which is also name-based.)
- Verification stays **opt-in** in our drivers: appliances in the field have the
  broken default, and turning verification on by default would break every
  working TLS connection on upgrade.

## 7. Upgrades will undo this

The templates live in the **kit**, so an NPS upgrade that lays down a new kit
restores the factory certificate and the next restart deploys it. Re-apply this
procedure after any NPS upgrade, and check the certificate as part of
post-upgrade validation.

---

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
