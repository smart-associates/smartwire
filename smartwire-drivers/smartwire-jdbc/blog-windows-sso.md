# Single sign-on that survives Credential Guard: a JDBC driver that sets itself up

**Smart Associates Engineering · 29 July 2026 · 7 min read**
*IBM® Netezza® · Java / Kerberos / Windows*

---

A Netezza user who wants to query the appliance from DBeaver has always had the same afternoon ahead of them: find `nzjdbc.jar` behind a support login, register it by hand, type the driver class into a dialog, guess at a URL template, and then, if the estate uses Kerberos, discover that authentication fails while `klist` cheerfully lists a dozen valid tickets. We have watched people give up at that last step and go back to typing passwords into a shared spreadsheet.

So we built the driver we wanted: one installer, no dependencies, and Kerberos that works on a locked-down corporate laptop without anyone running `kinit`.

## The part that is genuinely new

Start with the failure, because it is more interesting than the fix.

On a domain-joined Windows 11 machine, our driver reported no Kerberos ticket. `klist` on the same machine, in the same session, listed seven healthy AES-256 tickets with hours left on them. Both statements were true.

The cause was **Windows Defender Credential Guard**. It moves the Local Security Authority into a virtualisation-based enclave and never exports the Kerberos TGT session key into user-mode memory. That single design decision splits every Kerberos client into two camps. Java's JGSS builds the authentication token itself, in its own process memory, so it needs that session key and cannot proceed without it. Microsoft's SSPI asks the LSA to build the token inside the enclave and hands back only an opaque blob, so it never needs the key at all.

Which means that on any Credential Guard estate, and it is on by default on much modern enterprise hardware, **every** Java Kerberos client is blocked, and every .NET one works. That is not specific to our driver. IBM's own JDBC driver has the same constraint, as does any JGSS-based tool. The usual advice is to set the registry value `allowtgtsessionkey` so Java can read the LSA cache; under Credential Guard there is no user-mode session key for that value to expose, so it changes nothing. We watched it change nothing.

MIT Kerberos for Windows plus a `kinit` into a file cache does work. It is also a second product to deploy, a manual step before every working day, and a hard sell to a security team.

## Borrowing the LSA's hands

The fix is a 100 KB Windows executable written in plain C, linking nothing but `secur32`. It performs the SSPI handshake and exchanges base64 tokens with the driver over stdin and stdout, one token per line, staying alive across both legs of the exchange because the appliance replies with an AP-REP for mutual authentication.

The driver spawns it only on Windows, and only after its own Java credentials have failed. If the helper is absent, the driver behaves exactly as it did before: the same error, byte for byte.

Two properties of that design matter more than the code.

The jar stays pure Java with **zero dependencies**. No JNI, no JNA, no Waffle. The helper is a separate process, not a linked library, which is what lets a 150 KB driver keep its only-file-you-need promise while still reaching a Windows API that Java cannot call.

And it is *more* secure than the registry workaround it replaces. `allowtgtsessionkey` exists to push a secret out of the enclave into ordinary process memory. The helper does the opposite: the session key stays where Microsoft put it, and only opaque tokens cross the boundary. We are not asking a security team to weaken anything. That turns out to be a much easier conversation.

On the machine we tested, DBeaver connected to the appliance with the password field empty, MIT Kerberos uninstalled, and no registry change. `klist` gained a service ticket for the appliance, which is the tell that the exchange was real.

## The other half: not making the user configure anything

A driver that authenticates beautifully is still useless if registering it takes twenty minutes of dialog-box archaeology.

The installer writes the DBeaver driver entry itself: class name, the `jdbc:smartwire://{host}:{port}/{database}` template, default port, the jar path, and the setting nobody guesses, **Allow Empty Password**, without which DBeaver refuses to attempt a connection that has no password, so Kerberos never gets a chance. There is also a standalone script per platform for people who would rather see what is happening, and a `--install-dbeaver` mode in the jar itself for anyone with a JVM handy.

Three things we learned building that, all of them the kind of detail that only shows up on real hardware:

DBeaver rewrites its own `drivers.xml` from memory when it exits. Edit that file while DBeaver is running and your change vanishes on shutdown, silently. Every path that touches it now refuses to run while DBeaver is open, because a tool that reports success and does nothing is worse than one that declines.

A byte-order mark ahead of the XML declaration makes DBeaver's SAX parser reject the file, and DBeaver then discards the **entire** driver configuration and falls back to built-ins. So one stray BOM does not merely hide the driver you just added; it also drops any customisation the user already had, which resurfaces later as a completely unrelated "class not found" error. We shipped that bug ourselves for about an hour. PowerShell's `[System.Text.Encoding]::UTF8` emits a BOM; only `UTF8Encoding($false)` does not.

Windows' own `klist` works with no `krb5.ini` anywhere on the machine, because the LSA gets its realm and KDC from the domain join. Java gets nothing from the domain join and cannot resolve the realm without a config file, which it reports as the deeply unhelpful *"Unable to obtain Principal Name for authentication"*. The installer writes that config if the machine lacks one, discovering the realm from the machine's own domain membership, and merges only the missing keys into an existing file rather than overwriting a config someone tuned on purpose.

## Three requirements nobody documents

If you deploy Kerberos against Netezza, these will cost you an afternoon each.

**Connect by hostname, never by IP.** Kerberos names services, not addresses: the client asks for a ticket to `netezza/host.example.com`, and no such principal exists for `192.0.2.10`. The error is `SEC_E_TARGET_UNKNOWN`, which does not obviously mean "use a DNS name". Do not be tempted to solve it with a reverse lookup either. Reverse-DNS canonicalisation is exactly what builds the wrong principal and produces *"Server not found in Kerberos database"*.

**The appliance user must not be pinned to local authentication.** An account created with `AUTH LOCAL` is restricted to passwords, and the appliance will refuse a Kerberos exchange for it without explaining why. `SELECT USERNAME, USEAUTH FROM _V_USER` is the first thing to check; `ALTER USER X WITH AUTH DEFAULT` is the fix. This cost us three rounds of debugging on an account that looked identical to a working one in every other respect.

**Do not trust DNS SRV discovery for KDCs.** We assumed every AD deployment publishes `_kerberos._tcp.<realm>` records and can therefore find its own KDCs. Then we met a machine where a VPN adapter took DNS precedence over the domain-joined adapter, making the AD zone unresolvable from user space while Windows logon carried on working because the LSA already knew its controller. A client that trusts DNS discovery there does not fail fast; it hangs for a full timeout on every attempt, and users read a hang as broken software. The installer now asks Windows' own domain-controller locator for an address and verifies it answers on TCP/88 before writing it down. An unverified KDC is worse than none.

## What this build does not do

TLS is compiled out of the Windows and macOS builds of our C library, because neither ships an OpenSSL your build can link against and we would rather say so than silently downgrade. Certificate verification is implemented in the JDBC driver (`sslVerify=ca` plus `sslRootCert=<pem>`) and not yet in the others, so treat their transport as encrypted but unauthenticated. Note that stock appliance certificates carry `CN=dashDB` with no subjectAltName, so full hostname verification cannot succeed against one — pin the certificate instead. The installers are unsigned, which means SmartScreen and Gatekeeper will warn on first run, and an estate enforcing WDAC or AppLocker may refuse them outright. Code signing is the fix, and it is on the roadmap rather than done.

The Kerberos work has been exercised against two appliance generations. Everything above about Credential Guard comes from one machine, which is one more than we had last week and fewer than we would like.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility. Host names, realms and addresses in this article are illustrative.*
