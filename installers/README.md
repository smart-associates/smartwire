# SmartWire driver installers

Prebuilt installers, committed here so anyone on the team can download one
directly from the repo — no build toolchain and no release API needed.

Filenames are `<platform>-<package>-<version>.<ext>`:

| Prefix | Use on | Install with |
|---|---|---|
| `redhat_fedora-` | RHEL, Rocky, Alma, Fedora | `sudo dnf install ./redhat_fedora-…rpm` |
| `ubuntu_debian-` | Ubuntu, Debian | `sudo apt install ./ubuntu_debian-…deb` |
| `windows-` | Windows 11 x64 | double-click, or `msiexec /i …msi` |
| `macos-` | macOS 11+, Apple Silicon and Intel | double-click, or `sudo installer -pkg …pkg -target /` |

> **Rebuild status (2026-12-26): all 14 installers are current.** Build 3589
> rebuilt the 4 `.rpm` and the 4 `.deb` installers for the LICENSE and NOTICE
> of the Python 0.2.16 release (they name the shipped wheels). The rpm
> Release and the deb revision are 3589
> (`packaging/proof/transcripts/installers-build-3589.log`).
> Build 3519 had added the build number to the deb Version
> (`packaging/proof/transcripts/installers-build-3519.log`).
> Build 3517 rebuilt the `smartwire-dotnet` rpm, msi and pkg with the
> .NET assembly from .NET SDK 11.0.101, and the installed rpm ran a query
> on NPS 7.2 and NPS 11.2
> (`packaging/proof/transcripts/installers-build-3517.log`).
> The whole-package gate passed (`verify_installers.py --strict`:
> 14 checked, 0 failures, 0 unverified).
> The other 7 installers are from build 3489 (text below).
> Release 0.2.15: `smartwire` (libsmartwire), `smartwire-php`,
> `smartwire-jdbc` and `smartwire-dotnet` all have version 0.2.15.
> `smartwire-php` 0.2.15 needs `smartwire` (libsmartwire) 0.2.15 or later.
> Each package has its own setup directory, `/usr/local/share/<package>/setup/`,
> on rpm, deb and pkg (#903). The deb and rpm add an ld.so.conf.d entry and run
> ldconfig after install and removal (#782, #908).
> Built on Linux (`.rpm`/`.deb`), the Windows host (`.msi`, WiX 5) and the
> Mac (`.pkg`). The whole-package gate passed (`verify_installers.py --strict`:
> 14 checked, 0 failures, 0 unverified), and every pkg passed
> `verify_artifact.py` on the Mac
> (`packaging/proof/transcripts/installers-build-3489.log`).
> Not done: an install and uninstall test of every package on each platform.

## Download

Use these links to download an installer. They redirect to the file in this folder.

The links go through Scarf, which records download data (country, company, version and platform).
You can also download the files in this folder directly.

Scarf gives the file a short name. Save it under its full name, so `sha256sum -c SHA256SUMS` finds it.

```sh
curl -L -o macos-smartwire-0.2.15.pkg https://smartassociates.gateway.scarf.sh/smartwire/0.2.15/macos/smartwire.pkg
```

| Installer |
|---|
| [`macos-smartwire-0.2.15.pkg`](https://smartassociates.gateway.scarf.sh/smartwire/0.2.15/macos/smartwire.pkg) |
| [`macos-smartwire-dotnet-0.2.15.pkg`](https://smartassociates.gateway.scarf.sh/smartwire/0.2.15/macos/smartwire-dotnet.pkg) |
| [`macos-smartwire-jdbc-0.2.15.pkg`](https://smartassociates.gateway.scarf.sh/smartwire/0.2.15/macos/smartwire-jdbc.pkg) |
| [`macos-smartwire-php-0.2.15.pkg`](https://smartassociates.gateway.scarf.sh/smartwire/0.2.15/macos/smartwire-php.pkg) |
| [`redhat_fedora-smartwire-0.2.15.rpm`](https://smartassociates.gateway.scarf.sh/smartwire/0.2.15/redhat_fedora/smartwire.rpm) |
| [`redhat_fedora-smartwire-dotnet-0.2.15.rpm`](https://smartassociates.gateway.scarf.sh/smartwire/0.2.15/redhat_fedora/smartwire-dotnet.rpm) |
| [`redhat_fedora-smartwire-jdbc-0.2.15.rpm`](https://smartassociates.gateway.scarf.sh/smartwire/0.2.15/redhat_fedora/smartwire-jdbc.rpm) |
| [`redhat_fedora-smartwire-php-0.2.15.rpm`](https://smartassociates.gateway.scarf.sh/smartwire/0.2.15/redhat_fedora/smartwire-php.rpm) |
| [`ubuntu_debian-smartwire-0.2.15.deb`](https://smartassociates.gateway.scarf.sh/smartwire/0.2.15/ubuntu_debian/smartwire.deb) |
| [`ubuntu_debian-smartwire-dotnet-0.2.15.deb`](https://smartassociates.gateway.scarf.sh/smartwire/0.2.15/ubuntu_debian/smartwire-dotnet.deb) |
| [`ubuntu_debian-smartwire-jdbc-0.2.15.deb`](https://smartassociates.gateway.scarf.sh/smartwire/0.2.15/ubuntu_debian/smartwire-jdbc.deb) |
| [`ubuntu_debian-smartwire-php-0.2.15.deb`](https://smartassociates.gateway.scarf.sh/smartwire/0.2.15/ubuntu_debian/smartwire-php.deb) |
| [`windows-smartwire-dotnet-0.2.15.msi`](https://smartassociates.gateway.scarf.sh/smartwire/0.2.15/windows/smartwire-dotnet.msi) |
| [`windows-smartwire-jdbc-0.2.15.msi`](https://smartassociates.gateway.scarf.sh/smartwire/0.2.15/windows/smartwire-jdbc.msi) |

## Which package do I want?

| Package | What it is |
|---|---|
| `smartwire` | The C client library (`libsmartwire`) plus its header. Needed by the PHP binding. |
| `smartwire-jdbc` | Pure-Java JDBC driver. This is the one for DBeaver, and for any JVM tool. |
| `smartwire-dotnet` | .NET managed assembly. |
| `smartwire-php` | PHP FFI binding. **Requires `smartwire` to be installed first.** |

Install order only matters for PHP: install `smartwire` before `smartwire-php`.
The rpm and deb packages enforce that themselves; the macOS package cannot
(flat packages have no dependency mechanism), so it checks and refuses with an
explanation instead.

## Verifying your download

`SHA256SUMS` lists a digest for every file here.

```sh
sha256sum -c SHA256SUMS --ignore-missing
```

On Windows: `Get-FileHash .\windows-smartwire-jdbc-0.2.15.msi -Algorithm SHA256`

## These packages are NOT code-signed

That is a deliberate v1 decision, not an oversight. They install and work, but
each OS will warn you the first time:

- **Windows** — SmartScreen shows *"Windows protected your PC"* on a file
  downloaded through a browser. Choose **More info → Run anyway**. The UAC prompt
  will say *Publisher: Unknown*.
- **macOS** — Gatekeeper blocks the first open. Go to
  **System Settings → Privacy & Security** and choose **Open Anyway**.
- **Linux** — no warning; rpm and deb only care about signatures when installing
  from a repository configured to require them.

Copying a file over a network share usually avoids both warnings, because it is
the *browser* that marks a download as quarantined.

**If your machine enforces WDAC or AppLocker, an unsigned installer may be
refused outright with no override available.** Code signing is tracked in
[issue #10](https://github.com/smart-associates/smartwire/issues/10).

## Known limitations in this build

- **TLS is disabled in the Windows and macOS builds of the C library.** There is
  no system OpenSSL on either platform. The Linux packages have TLS enabled.
  JDBC and .NET are unaffected — they use their own TLS stacks.
- **Certificate verification is opt-in and OFF by default** in every driver
  that implements it (see the per-driver capability matrix in
  [`../smartwire-drivers/README.md`](../smartwire-drivers/README.md) — this
  sentence previously said "not implemented in any driver", which predated
  [issue #3](https://github.com/smart-associates/smartwire/issues/3) landing).
  Until you configure `ssl_verify`/`sslVerify` with the appliance certificate,
  treat the connection as unauthenticated at the transport layer.
- **There is no Windows package for `smartwire` or `smartwire-php`** — the C
  library has no Windows port yet
  ([issue #7](https://github.com/smart-associates/smartwire/issues/7)).

## Kerberos single sign-on: configured automatically

Every installer (MSI/`.pkg`/rpm/deb) tries to set up Kerberos for you during
install, ON by default: it writes a `krb5.conf`/`krb5.ini` if this machine
doesn't already have one — never a hardcoded realm. **If a config already
exists, it is never overwritten** — only the specific settings this driver
needs that are missing get added; anything already there, even if it looks
wrong, is left alone and reported instead.

The realm is discovered from, in priority order (first that validates
wins):

1. an existing config's `default_realm` — nothing to do;
2. an existing Kerberos ticket (its principal names the realm) — the
   route that matters on **macOS**, where most enterprise Macs are managed
   by an MDM (Jamf/Intune) via Apple's Kerberos SSO Extension / Platform SSO
   rather than bound to a domain, and that extension's whole job is
   obtaining exactly this ticket;
3. an MDM-delivered Kerberos SSO Extension / Platform SSO configuration
   profile, if one is installed — also macOS-relevant, and checked even
   before a ticket has been obtained;
4. this machine's DNS search domain, upper-cased and **validated** before
   use (must contain a dot, and its `_kerberos._tcp.<domain>` DNS SRV record
   must actually resolve) — this is the classic domain-membership route,
   correct and primary on domain-joined Windows/Linux hosts, but a search
   domain like `lan` or a Bonjour `.local` domain is rejected rather than
   written, since that is not a Kerberos realm;
5. an explicit `--realm <REALM>` / `-Realm <REALM>` argument — bypasses 1-4
   entirely; the honest answer when nothing above applies (a genuinely
   unbound Mac is expected and supported, not an error state), and the
   right way for an MDM push to hand this script a realm it already knows.

If no source yields a realm: **nothing is written**, every source tried and
what it returned is reported, and the handoff document (below) includes the
exact `--realm` command to complete it by hand.

**Correction, measured live on a real domain member: DNS SRV discovery for
KDCs is NOT reliable enough to trust blindly, so the realm is NOT the only
value we need.** A VPN client (or any adapter with its own DNS servers) can
take resolver precedence over the domain-joined adapter's DNS, making even
`_kerberos._tcp.<realm>` — and sometimes the AD zone itself — unresolvable
from user-space tools, while Windows' own logon still works because the LSA
already knows its domain controller directly and never asks DNS. A client
that trusts `dns_lookup_kdc=true` in that situation doesn't fail fast; it
**hangs for a full timeout on every authentication attempt**. So the
installer additionally verifies a KDC before writing anything: on Windows it
asks Windows' own DC locator (`nltest /dsgetdc:<domain>`) for an address and
confirms it answers on TCP/88 before trusting it; DNS SRV is used only as a
fallback, and only if it too is confirmed reachable on TCP/88. **An address
that hasn't been proven reachable is never written** — an unreachable KDC is
worse than none, since it converts an instant failure into a multi-second
hang. If neither route produces a verified KDC, the audit reports a BLOCKER
and the handoff document asks the IT admin for a domain controller address
explicitly, rather than silently shipping a config that looks complete but
cannot actually locate anything.

If the installer couldn't finish (no admin/root, or no realm determined),
check `~/Desktop/SmartWire-IT-Request/` (or your home directory) for a
plain-English request describing exactly what to do. Run it yourself any
time:

```sh
sudo ./setup/setup-kerberos.sh --configure                       # Linux/macOS; --check to audit only, --dry-run to preview
sudo ./setup/setup-kerberos.sh --configure --realm YOUR.REALM.EXAMPLE  # when no source above applies (common on an unbound Mac)
./setup/setup-kerberos.ps1 -Configure         # Windows, elevated; -DryRun to preview
```

## Windows Defender Credential Guard: why Java SSO can need extra steps and .NET doesn't

Measured live on a domain-joined Windows 11 host: `klist` showed 7 healthy
AES-256 Kerberos tickets, yet the JDBC driver still failed with *"No
Kerberos ticket found ... Unable to obtain Principal Name for
authentication"*. Root cause was **Windows Defender Credential Guard**
(`SecurityServicesRunning` includes 1, `VirtualizationBasedSecurityStatus=2`,
LSA `RunAsPPL=2`): it moves the LSA into a virtualization-based-security
(VBS) enclave and **never exports the Kerberos TGT session key to user-mode
memory**. That single fact splits the two driver stacks apart:

| Stack | How it does Kerberos crypto | Needs the TGT session key in user mode? | Result under Credential Guard |
|---|---|---|---|
| **.NET** (`NegotiateAuthentication` → SSPI) | the LSA itself does the crypto, inside the enclave, and hands back only opaque tokens | **No** | Works today, with no configuration at all |
| **Java** (JGSS) | does the crypto itself, in user-mode process memory | **Yes** | **Blocked** |

This is true of **every** Java Kerberos client on a Credential Guard estate,
not something specific to this driver — the same constraint applies to any
JDBC/JGSS-based tool, IBM's own driver included. We say this plainly, not to
score a point, but because it changes what "fix" even means on such a
machine:

- The registry value `allowtgtsessionkey` (which some guidance suggests
  setting to let Java read the LSA cache) is **inert** here — there is no
  session key in user-mode memory for it to expose, so setting it changes
  nothing. `setup-kerberos.ps1 -Check` detects Credential Guard and reports
  this directly instead of the misleading "absent" it used to report; the
  MSI's optional "Enable native Windows single sign-on" feature detects the
  same condition and refuses to write the value, logging why.
- **If a customer wants zero-touch Windows SSO with no separate `kinit` step
  today, the .NET driver already provides it** on exactly these machines,
  with no extra configuration. That is a real, practical reason to pick the
  .NET driver for a Credential Guard estate specifically, independent of any
  other feature comparison.
- Working alternatives for the Java/JDBC driver on a Credential Guard
  machine: (1) MIT Kerberos for Windows + `kinit` once (own file-based
  ticket cache, no registry change); (2) a keytab via
  `krb5Keytab`/`krb5Principal`; (3) this driver's optional Windows-native
  SSPI helper (see below), which performs the handshake inside the LSA the
  same way `klist` does, so it works even though pure JGSS cannot.

## Setting up DBeaver

The MSI and `.pkg` installers also register the driver in DBeaver for you
automatically (the account actually running the install on Windows; the
logged-in console user on macOS). rpm/deb installs print the one command to
run yourself instead, since a root-run package scriptlet has no reliable way
to know which account will use DBeaver. To do it by hand on any platform —
no hand-typing a class name or URL template:

```sh
# macOS / Linux
/path/to/setup-dbeaver.sh

# Windows
powershell -ExecutionPolicy Bypass -File setup-dbeaver.ps1

# or, if you have a JVM
java -jar smartwirejdbc.jar --install-dbeaver
```

**Close DBeaver first.** It rewrites its driver configuration when it exits, so
anything written while it is open is silently discarded. The setup tools detect
this and refuse rather than appearing to succeed.

Then leave the **password blank** to authenticate with a Kerberos ticket.

---

IBM® and Netezza® are trademarks or registered trademarks of International
Business Machines Corporation. Smart Associates is not affiliated with, endorsed
by, or sponsored by IBM. These marks are used only to describe compatibility.

---

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.

## Build status (2026-08-11)

**All 18 artifacts** rebuilt from the current `driver-native-packages` source and
payload-verified byte-for-byte (what you install is what was tested):

- **Linux** rpm ×4 + deb ×4 — verified via `packaging/verify_artifact.py`.
- **Windows** msi ×2 (jdbc, dotnet) — compiled on Windows with WiX v5;
  they carry the SAME portable payloads (the .NET DLL, the JDBC jar) the Linux
  and macOS packages carry, so all platforms ship identical bytes.
- **macOS** pkg ×4 — built with `pkgbuild`/`productbuild`; payloads verified via
  `pkgutil --expand-full` and a full `installer -pkg` install/uninstall cycle
  confirmed on macOS 26 (Apple Silicon). The C library is a **universal binary**
  (`lipo -archs` → `x86_64 arm64`), so it runs on both Intel and Apple Silicon.

Packages are unsigned in v1 (issue #10); verify your download against
`SHA256SUMS`. Nothing is published outside this private repo — the programme's
publication gate (counsel checkpoint) is intact.
