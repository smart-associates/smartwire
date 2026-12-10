# Installing SmartWire JDBC Driver

## 1. What you get

A single jar, `smartwirejdbc.jar`, containing a JDBC 4.0 Type-4 driver for
IBM® Netezza®. Any JVM tool that supports JDBC 4.0 service-discovery (DBeaver,
DataGrip, Trino, Spark, Flink, Spring Boot) finds it automatically once it is
on the classpath — no `Class.forName`, no manual driver registration. On
Windows, the package additionally ships an optional SSPI helper
(`smartwire-sso-helper.exe`) for native single sign-on and a Kerberos
auto-configuration step.

## 2. Prerequisites

- A JVM: Java 8 or newer (the driver is pure Java, zero third-party
  dependencies).
- Network access to your Netezza (NPS) appliance's SQL port (default 5480).
- **Linux (rpm/deb)**: `sudo` access to install the package.
- **Windows**: administrator rights to run the MSI (it writes to `Program
  Files` and, optionally, machine-wide environment variables and
  `%WINDIR%\krb5.ini`).

## 3. Install

The file names in the `installers/` folder of the repository start with the
platform: `redhat_fedora-` for rpm, `ubuntu_debian-` for deb, `macos-` for pkg
and `windows-` for msi. In the commands below, `<version>` is the version in
the name of the file that you have. Run `ls installers/` to see it.

### RPM (RHEL/Rocky/AlmaLinux/Fedora)

```bash
sudo rpm -i redhat_fedora-smartwire-jdbc-<version>.rpm
```

**Expected output**: no error lines; the command returns to a prompt with
exit code 0. Verify with:

```bash
rpm -q smartwire-jdbc
```

Expected: `smartwire-jdbc-<version>-<release>.<dist>.x86_64` (some build number
after the second hyphen — not literally `-1` on every release, see the
packaging release checklist).

### DEB (Debian/Ubuntu)

```bash
sudo dpkg -i ubuntu_debian-smartwire-jdbc-<version>.deb
```

**Expected output**: `Setting up smartwire-jdbc (<version>) ...` with no `Errors
were encountered` line. Verify with:

```bash
dpkg -l smartwire-jdbc
```

Expected: a line starting `ii  smartwire-jdbc  <version>`. The leading `ii` (not
`iF` or `rc`) means fully installed and configured.

### macOS (.pkg)

```bash
sudo installer -pkg macos-smartwire-jdbc-<version>.pkg -target /
```

Expected: `installer: The install was successful.`

**Setup scripts on macOS (#903).** The pkg installs its setup scripts in
`/usr/local/share/smartwire-jdbc/setup/`. Before 0.2.10 they were in
`/usr/local/share/smartwire/setup/`, the directory of the C package
(`smartwire`). The postinstall script removes those old copies only when
`pkgutil --pkg-info biz.smartassociates.smartwire` finds no C package
receipt. While the C package is installed, it owns these files and they
stay.

### MSI (Windows)

Double-click `windows-smartwire-jdbc-<version>.msi`, or silently:

```powershell
msiexec /i windows-smartwire-jdbc-<version>.msi /qn /norestart /l*v install.log
```

**Expected output** (silent install): the command returns immediately;
check the exit code with `echo $LASTEXITCODE` in PowerShell. `0` means
success. `3010` means success but Windows Installer deferred at least one
file replacement to the next reboot — usually because another process (most
often DBeaver, if it has this driver's jar already loaded) held a target
file open. **If you see 3010 on an upgrade, reboot before trusting that the
new files are actually in place** — see step 4.

Verify install location:

```powershell
Get-ChildItem "C:\Program Files\Smart Associates\SmartWire\java"
```

Expected: `smartwirejdbc.jar` and, if you selected the optional feature,
`smartwire-sso-helper.exe`.

If DBeaver is running, the installer will show (or, under `/qn`, silently
proceed past) a notice that DBeaver must be restarted before it can register
the driver. Close and reopen DBeaver after installing.

## 4. Verify it worked

**Linux/macOS:**

```bash
sha256sum /usr/local/share/java/smartwirejdbc.jar
```

Compare against the SHA-256 published alongside this release (see
`installers/SHA256SUMS` or your release notes). A mismatch means you have a
stale or corrupted copy — do not proceed to step 5 until it matches.

**Windows** (PowerShell):

```powershell
Get-FileHash "C:\Program Files\Smart Associates\SmartWire\java\smartwirejdbc.jar" -Algorithm SHA256
Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*" | Where-Object { $_.DisplayName -like "*SmartWire JDBC*" } | Select DisplayName, DisplayVersion
```

Expected: a hash matching the release notes, and a `DisplayVersion` that is
the version you just installed (if this is an upgrade and the version shown
is the OLD one, the install did not actually take — re-run step 3, and check
for a locked-file situation as described above).

## 5. First query

Add the jar to your tool's classpath (DBeaver: driver auto-registers itself
during MSI/rpm/deb install via the shared `setup-dbeaver` script; for any
other JVM tool, just add the jar). Then:

```java
Connection c = DriverManager.getConnection(
    "jdbc:smartwire://your-appliance-host:5480/DEVELOPMENT?user=admin&password=yourpassword");

try (Statement st = c.createStatement();
     ResultSet rs = st.executeQuery("SELECT CURRENT_CATALOG, CURRENT_USER")) {
    while (rs.next()) {
        System.out.println(rs.getString(1) + " / " + rs.getString(2));
    }
}
```

**Expected output**: your database name and username printed to stdout,
with no `ClassNotFoundException` or `SQLException`. `ClassNotFoundException`
means the jar isn't actually on the classpath despite step 3/4 passing —
re-check where your JVM tool looks for drivers.

## 6. Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `ClassNotFoundException: biz.smartassociates...Driver` | jar not on classpath | Confirm the jar's install path from step 4 is actually the path your tool's classpath/driver settings point at. |
| DBeaver doesn't list "SmartWire JDBC Driver" after install | DBeaver was open during install, or is a per-user registration that ran as the wrong user | Close DBeaver fully, then run `setup-dbeaver.ps1 -InstallDbeaver` (Windows) or the equivalent `.sh` (Linux/macOS) as the account that actually runs DBeaver. |
| `SQLException: connection refused` | Wrong host/port, or a firewall between you and the appliance | `python3 packaging/smartwire-diagnose.py --probe your-appliance-host:5480` (from this repo, or ask support to run it) confirms whether the port is reachable at all before you debug further up the stack. |
| MSI reports success (`exit 0` or `3010`) but the driver behaves like the OLD version | File replacement was deferred to a pending reboot (see step 3) | Reboot, then re-run step 4's hash check. |
| Kerberos/SSO login fails | `%WINDIR%\krb5.ini` missing or wrong realm | Run `setup-kerberos.ps1 -Check` for a full audit — it never overwrites an existing config and explains exactly what's missing. |
| `no suitable driver found` from `DriverManager.getConnection` | URL scheme typo | The scheme is `jdbc:smartwire://`, not `jdbc:netezza://` or `jdbc:nz://`. |

---

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
