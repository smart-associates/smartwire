# A Netezza JDBC driver that is one file and asks you for nothing

**Smart Associates Engineering · 29 July 2026 · 6 min read**
*IBM® Netezza® · Java / JDBC / Kerberos*

---

The driver is a 150 KB jar with zero dependencies. Drop it on a classpath and it works: `jdbc:smartwire://host:5480/database`, MD5 or SHA-256 login negotiated automatically depending on which appliance generation answers, typed results, prepared statements, external tables in both directions, TLS. No `nzjdbc.jar` hunt behind a support login, no companion native library, no `LD_LIBRARY_PATH`.

That last point is the one people underestimate. IBM's JDBC driver is Type 4 and self-contained too, but everything *around* Netezza on the JVM has historically dragged in the C client: ODBC bridges, ADBC, tooling that shells out to `nzsql`. We wrote the wire protocol in Java, so the jar is the whole dependency graph. It runs on a build agent with no appliance client installed, inside a scratch container, on an air-gapped machine.

## It sets up DBeaver for you

Registering a JDBC driver in DBeaver by hand is six fields and one non-obvious checkbox. Get the checkbox wrong and Kerberos silently never engages.

So the installer does it:

```
java -jar smartwirejdbc.jar --install-dbeaver
```

That writes DBeaver's driver entry with the class name, the URL template, the default port, the jar path, and **Allow Empty Password**, the checkbox in question. Without it DBeaver refuses to attempt a connection that has no password, so a Kerberos login never gets a chance to happen. Nobody guesses that on the first try. We didn't.

The Windows MSI and macOS `.pkg` run the same step during installation, as the account that will actually use DBeaver rather than as `SYSTEM` or `root`. There are standalone `setup-dbeaver.sh` and `setup-dbeaver.ps1` scripts too, for people who would rather read what a tool is about to do to their config than trust it.

Three guards in there earned themselves the hard way. The tool refuses to run while DBeaver is open, because DBeaver rewrites its own `drivers.xml` from memory on exit and would silently discard the edit. It writes the file without a byte-order mark, because a BOM makes DBeaver's SAX parser reject the file and then fall back to built-in drivers, which loses not just our entry but any customisation the user already had. And it re-parses the result before replacing the live file, because we would rather fail loudly than leave someone with a driver configuration that cannot load.

## Kerberos, and what "out of the box" honestly means

The driver speaks both Kerberos paths the appliance family uses. Which one you get depends on the client type the driver announces, something we established by sweeping every client type against a live appliance rather than reading it in a manual: type 3, which JDBC announces, is offered modern GSS. Most other client types are offered the legacy `krb5_sendauth` exchange, which is PostgreSQL's original scheme and predates GSSAPI entirely. Both are implemented, so the driver is built for the whole family.

Being precise about proof: Kerberos is verified end to end against **both NPS 7.2 and NPS 11.2** appliances — the exchange completes and `SELECT CURRENT_USER` returns the ticket principal on each. The client-type sweep behind the paragraph above was re-run against NPS 11.2 too, and it reproduces the NPS 7.2 pattern exactly: type 3, which JDBC announces, is offered GSS; everything else is offered legacy KRB5. Two generations, one behaviour, which is what lets us describe the driver as built for the family rather than for a version.

There is no configuration to write. If a ticket exists, the driver uses it. There is no `authMethod` property, because the appliance decides: it asks for Kerberos, and the driver answers.

## Windows single sign-on, including where Java cannot normally do it

On Windows the driver will authenticate as the logged-in user with no `kinit`, no MIT Kerberos installation, and no registry change.

This is more interesting than it sounds, because on a modern locked-down laptop pure Java **cannot** do it. Windows Defender Credential Guard keeps the Local Security Authority in a virtualisation-based enclave and never releases the Kerberos ticket session key into ordinary process memory. Java's own Kerberos implementation builds authentication tokens itself, so it needs that key, and gets nothing. The symptom is memorable: `klist` lists a dozen healthy tickets while every Java tool insists there are none. Every JGSS-based JDBC driver hits this, IBM's included.

The driver ships a 100 KB Windows helper written in plain C that asks the LSA to perform the handshake instead, exchanging only opaque tokens. The session key stays inside the enclave. That makes it *safer* than the `allowtgtsessionkey` registry setting normally recommended for this problem, whose entire purpose is to push that secret out into user memory — and which is inert under Credential Guard anyway, so people set it and nothing changes.

The jar stays pure Java through all of this. The helper is a separate process, not a linked library, so there is no JNI, no JNA, and no new dependency. If it is absent the driver behaves exactly as before.

We have watched this work: DBeaver, password field empty, MIT Kerberos uninstalled, Credential Guard active, connected.

## What it looks like

The connection below is a redacted transcription of a real session on a
domain-joined Windows 11 laptop with Credential Guard active. Host name, realm
and account are replaced with placeholders; nothing else is changed.

```
Connection "SYSTEM" configuration
SmartWire connection settings

  Connect by:   ( ) Host   (o) URL
  JDBC URL:     jdbc:smartwire://nzhost.smart.lab:5480/SYSTEM
  Host:         nzhost.smart.lab                    Port: 5480
  Database:     SYSTEM

  Authentication (Username/password)
  Username:     <user>@SMART.LAB
  Password:     [                    ]   <- empty
  
  Driver name:  SmartWire
```

The password field is empty because there is nothing to type. The driver asks
the Windows LSA for a ticket to `netezza/nzhost.smart.lab`, the LSA performs the
handshake inside its enclave, and the appliance accepts it. What comes back is an
ordinary connection:

```
SYSTEM  nzhost.smart.lab:5480
  └─ SYSTEM
       └─ ADMIN
            Tables ─ 1 item
```

No `kinit` was run. MIT Kerberos was not installed. No registry value was
changed. The only local configuration is the `krb5.ini` the installer wrote so
that Java could resolve the realm at all.

## The installers do the Kerberos plumbing too

Java needs its own `krb5.conf` before it can resolve a realm. Windows does not, because the LSA gets that from the domain join, which is why `klist` works on a machine where Java reports *"Unable to obtain Principal Name for authentication"* and nobody can see why.

So the installers write one if the machine lacks it, discovering the realm from the machine's own domain membership, an existing ticket, or an MDM-delivered SSO profile. If a config already exists it is **never overwritten**; only genuinely missing keys are added, and anything already set is left alone and reported. An enterprise machine may have a Kerberos configuration someone tuned deliberately, and clobbering it would break every Kerberos application on that host.

There is also a `-Check` audit that changes nothing and reports what is wrong in plain English, with the symptom each problem produces. That exists because every one of those findings cost us an afternoon: a KDC that does not answer, DNS SRV records that a VPN adapter has made unresolvable, `rdns` left on so the client builds the wrong service principal.

## What it does not do

TLS is compiled out of the Windows and macOS builds of our C library because neither ships an OpenSSL you can link against. That does not affect the JDBC driver, which uses Java's own TLS, but it is worth knowing across the family. Certificate verification now exists in the JDBC driver — `sslVerify=ca` with `sslRootCert=<pem>` pinning the appliance certificate — and in none of the others yet, so treat their transport as encrypted but unauthenticated. One appliance detail is worth knowing before you reach for the strictest setting: stock certificates use `CN=dashDB` with no subjectAltName, so hostname checking (`sslVerify=full`) cannot pass against an unmodified appliance. Pinning the certificate with `ca` is the mode that both works and defeats an active man-in-the-middle. The installers are unsigned, which means SmartScreen and Gatekeeper warn on first run and a WDAC or AppLocker estate may refuse them outright. All three are on the roadmap and none of them are done.

## Getting it

`windows-smartwire-jdbc`, `macos-smartwire-jdbc`, `redhat_fedora-smartwire-jdbc`, `ubuntu_debian-smartwire-jdbc`, plus `SHA256SUMS`, are attached to the release. Or take the jar and put it on a classpath, which is the whole installation on any platform with a JVM.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
