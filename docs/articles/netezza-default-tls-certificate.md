# Every Netezza we checked is serving an expired TLS certificate

## On 7.x, the one it ships with expired in 2008 — and it is signed with MD5


*Draft — internal review before publication. Publication is gated on the
programme's legal checkpoint.*

---

We have been adding TLS certificate verification to our Netezza drivers. The
feature is unremarkable: let the caller say "verify the server's certificate,
here is the certificate I trust", and refuse the connection if it does not match.
Every database driver has this.

Ours refused to connect. Repeatedly. So we went looking at what the appliance was
actually presenting, and the answer turned out to be more interesting than the
bug we were chasing.

## What the appliance sends

Four systems, at their installed defaults, spanning both generations. What each
one actually presents on the wire:

| System | NPS release | Certificate presented | Signature | Key | Expired |
|---|---|---|---|---|---|
| Rack A | 7.2.1.11-P2 | `CN=PSPL` | **md5WithRSAEncryption** | **1024-bit** | **7 Jun 2008** |
| Rack B | 7.2.1.11-P4 | `CN=PSPL` | **md5WithRSAEncryption** | **1024-bit** | **7 Jun 2008** |
| System C | 11.2.1.10 | `CN=dashDB` | sha512WithRSAEncryption | 4096-bit | 13 Sep 2025 |
| System D | 11.3.0.2-IF1 | `CN=dashDB` | sha512WithRSAEncryption | 4096-bit | 13 Sep 2025 |

Every one of them is expired. Which certificate you get depends on the
generation, and it is worth being precise about that rather than picking the
scariest row:

The **7.x** systems serve a certificate **issued in 2007 and expired in 2008** —
eighteen years ago — signed with **MD5** using a **1024-bit** key. MD5 collision
attacks against certificates were demonstrated in 2008, the same year this
certificate lapsed. Most current TLS libraries will not accept it at their
default security level at all; our driver has to explicitly lower the security
level just to complete a handshake.

The **11.x** systems serve better crypto — SHA-512, 4096-bit — that expired in
**September 2025**. Less alarming, still unverifiable.

Two details that apply to all four. None of these certificates carries a
`subjectAltName`, so even setting expiry aside, hostname verification cannot
succeed against any of them. And the common name is a build-machine artefact —
`PSPL` is a vendor's initials, `dashDB` a different product entirely — so there
was never a hostname there to match.

One more thing we did not expect. The 2008-expired MD5 certificate is not merely
a 7.x relic: it is **still present in the kit of the 11.3 system**, in a kit
installed in **September 2025**. It sits in the template pair that host does not
happen to deploy. On the 7.2 racks the second template is expired too — one of
them since **August 2014**. There is no combination, on any of these systems,
that yields a valid certificate.

## This is not a misconfiguration

That was our first assumption too: somebody set this up badly years ago and never
revisited it. It is not that. These are the **templates that ship in the kit**,
byte-identical on systems installed years apart, on different generations, in
different data centres — including on a kit laid down in September 2025.

If you have never deliberately replaced them, this is what your appliance is
serving right now.

## Why nobody has fixed it

Here is the part that makes this stick. The obvious fix — put a good certificate
in the data directory where the documentation points you — appears to work, and
then quietly undoes itself. From `nzstart`:

```sh
cp -f $sourceCertificateDir/server-cert.pem.sample "$NZ_DATA_DIR"/security/server-cert.pem
cp -f $sourceCertificateDir/server-key.pem.sample  "$NZ_DATA_DIR"/security/server-key.pem
```

The certificate in the data directory is **not a setting**. It is a copy, refreshed
from the kit template on **every single start**. Replace it, restart to pick up the
change, and the restart is exactly what puts the 2007 certificate back.

We watched this happen. We installed a proper certificate, restarted, and found
the old one being served again — with our new file's timestamp replaced by the
restart's. It took reading the startup script to understand why.

That one line is, we think, the whole explanation — both for these certificates
still shipping in current kits and for an expired one being served on every
system we looked at. Not negligence: a fix that
silently reverts is nearly indistinguishable from a fix that did not work, and
after one or two attempts people reasonably conclude the appliance simply cannot
do verified TLS, disable verification, and move on. Which is the state we found
every Netezza client library in, including, until recently, our own.

## What it does and does not mean

Let us be precise, because "expired certificate" invites overstatement.

Traffic to your appliance **is encrypted**. Anyone passively capturing packets
sees ciphertext. The expiry does not weaken the cipher.

What you do not have is any assurance about **who you are talking to**. Because
no client can verify that certificate, every client has verification switched
off — and a client with verification off accepts *any* certificate. An attacker
positioned to redirect the connection presents their own, and the client accepts
it, decrypts everything, and forwards it on. The credentials go to them.

So the exposure is not "someone reads your traffic". It is "anyone who can get
between a client and the appliance can read and modify all of it, and there is no
mechanism by which the client could notice". On a flat internal network with an
appliance holding the analytical estate, that is worth an afternoon.

The 1024-bit MD5 key deserves its own mention: it means the certificate itself
offers no meaningful protection even if a client did check it.

## Fixing it

The short version: generate a certificate with real SANs, and install it over the
**kit templates**, not the data directory. Replace both template pairs so it
holds whichever mode the system runs in. Restart. Then distribute the
certificate to clients and turn verification on.

We have written the procedure up properly, with the backup and rollback steps and
the verification commands:
[Rotating the NPS server TLS certificate](../nps-server-certificate-rotation.md).

Two things worth knowing before you start.

**Prefer a self-signed certificate** unless you have a PKI requirement. A
self-signed certificate is its own trust anchor, so any client can pin it
directly. Certificates *issued by* something else are the awkward case here,
because the appliance sends only the leaf with no intermediate — a client pinning
that leaf has to be able to treat a non-self-signed certificate as an anchor, and
not all of them can. We hit precisely this: our C driver needed OpenSSL's
`X509_V_FLAG_PARTIAL_CHAIN` before pinning worked, while our JDBC driver had
never noticed because a Java KeyStore trust entry is an anchor implicitly.

**Re-apply it after every NPS upgrade.** The templates live in the kit, so a new
kit restores the factory certificate and the next restart deploys it. Add a
certificate check to your post-upgrade validation.

## Verifying you actually fixed it

One trap, and it is an easy one. Do not accept "it connected" as proof. A
verification option that is silently ignored also connects — which is exactly how
you end up believing you have verified TLS when you have nothing of the kind.

Check the negative case. Connect with verification on and **no** trusted
certificate configured; that must be **refused**. Then connect with the
certificate pinned; that must **succeed**. If both succeed, nothing is being
verified, and you have learned something more useful than a green tick.

This is not a hypothetical caution. Writing the tests this way is how we found two
real bugs in our own implementation, one of which made a rejected path look
accepted.

## What we tested

We ran that negative case ourselves. After replacing the factory certificates on an NPS 7.2.1.11 and an NPS 11.2.1.10 appliance, we ran nine of our drivers against both: .NET, Elixir, Go, JDBC, Julia, Perl, async Python, Ruby and Rust. Each run connects with verification off, connects with the new certificate pinned, and must be refused when verification is on and no certificate is trusted. The Go and Elixir runs also pin an unrelated certificate, which must be refused too. The C library ran against the untouched factory certificates on both, where the right answer is a refusal even with the certificate pinned, because it has expired. The output of every run is in [`packaging/proof/transcripts`](../../packaging/proof/transcripts), in the files named `*-tls-verify*.log`, with the appliance addresses replaced.

Two things changed in the drivers after this article first appeared. Every driver that has TLS now offers TLS 1.2 or later only. And because NPS 7.2 negotiates a cipher without forward secrecy, each of those drivers logs one warning for such a connection, and the option `require_forward_secrecy` refuses it. Both rules have an offline test in each driver that fails if the rule is removed. The wider list of what we checked is in [What we tested](../what-we-tested.md).

---

*Smart Associates builds native drivers for IBM Netezza — no ODBC layer, no
vendor client install. If you would like the certificate procedure reviewed
against your estate, get in touch.*

---

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
