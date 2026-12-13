# Using the Smart Associates SmartWire JDBC driver in DBeaver

`dist/smartwirejdbc.jar` is a single, self-contained, pure-Java JDBC driver
for IBM® Netezza® (NPS). It needs **no IBM `nzjdbc.jar`**, no ODBC layer, and no
native libraries — just a Java runtime, which DBeaver already bundles.

Because the jar ships the JDBC 4.0 service descriptor
(`META-INF/services/java.sql.Driver`), DBeaver auto-discovers the driver class
once the jar is on the classpath.

Tested against NPS 7.2 and NPS 11.2.

---

## One-click setup (recommended)

Registering the driver by hand (below) works, but it is easy to mistype the
class name or URL template — and DBeaver's auth dropdown gives no hint that
Kerberos is even possible with this driver. Use one of these instead; all
three do the exact same thing (add/update a `custom="true"` driver entry
named **SmartWire**, never touching DBeaver's own bundled `netezza` entry)
and are safe to re-run.

**Scope**: every option below configures DBeaver for the **current
operating-system user only**. None of them write to another user's profile,
touch anything machine-wide, or need administrator/root privileges.

**DBeaver must be closed first.** DBeaver rewrites its `drivers.xml` from its
in-memory registry every time it exits — an edit made while DBeaver is still
running is silently discarded a few seconds later.

### Option A: the jar itself (any OS with a Java runtime on PATH)

```
java -jar smartwirejdbc.jar --install-dbeaver
java -jar smartwirejdbc.jar --uninstall-dbeaver     # to remove it again
java -jar smartwirejdbc.jar --help
```

If there is no system Java (common on a Mac where only DBeaver's own
bundled JRE is present — `/usr/bin/java` there is just Apple's stub, and
prints "Unable to locate a Java Runtime"), use DBeaver's own JRE instead:

```
/Applications/DBeaver.app/Contents/Eclipse/jre/Contents/Home/bin/java \
  -jar smartwirejdbc.jar --install-dbeaver
```

### Option B: setup scripts (no Java required at all)

**macOS / Linux** (`setup/setup-dbeaver.sh`, POSIX `sh`, uses `python3` if
present, falling back to `perl`):

```
setup/setup-dbeaver.sh --install-dbeaver
setup/setup-dbeaver.sh --uninstall-dbeaver
```

**Windows** (`setup/setup-dbeaver.ps1`, Windows PowerShell 5.1+ — does
**not** require PowerShell 7 / `pwsh`):

```
.\setup\setup-dbeaver.ps1 -InstallDbeaver
.\setup\setup-dbeaver.ps1 -UninstallDbeaver
```

All three implementations locate `drivers.xml` the same way: the Windows
Store/MSIX layout, the standalone Windows layout, `~/Library/DBeaverData`
on macOS, or `~/.local/share/DBeaverData` on Linux, in that order. Pass
`--dbeaver-config <path>` (`-DbeaverConfig` on Windows) to point at a
specific file instead.

### After installing: Kerberos, no password needed

DBeaver's auth dropdown never shows a "Kerberos"/"SSO" option for this
driver — and it doesn't need one. Kerberos is triggered by the **server**
offering `AUTH_REQ_KRB5`, not by a client-side setting. Once installed:

1. Run `kinit` (or otherwise obtain a ticket) before connecting.
2. Create a connection using the **SmartWire** driver, fill in host/port/
   database, and **leave the Password field empty**.
3. Connect. An empty password + a valid ticket authenticates via Kerberos
   automatically; a non-empty password authenticates as a local user
   instead, unchanged.

On Windows, two routes give the JVM a usable ticket cache:
- the `allowtgtsessionkey=1` registry opt-in for the built-in Windows LSA
  cache, or
- installing **MIT Kerberos for Windows** (needs no registry change) and
  running `kinit` from it.

**Neither route works if this machine runs Windows Defender Credential
Guard.** Measured live: a domain-joined Windows 11 host with 7 healthy
`klist` tickets still failed with "No Kerberos ticket found", because
Credential Guard moves the LSA into a virtualization-based-security
enclave and never exports the TGT session key to user-mode memory at
all — so `allowtgtsessionkey` has nothing to expose, and setting it is a
no-op (`setup-kerberos.ps1 -Check` will say so explicitly, and the MSI's
Windows-SSO feature detects the same thing and declines to write it). This
is a Java-wide limitation (JGSS does its Kerberos crypto in user-mode
process memory), not specific to this driver — every JGSS-based Java tool
has it, IBM's own driver included. On such a machine your options are: (1)
MIT Kerberos for Windows + `kinit` (own file-based ticket cache, unaffected
by Credential Guard); (2) a keytab via `krb5Keytab`/`krb5Principal`; (3) if
this driver ships one, its Windows-native SSPI helper, which performs the
handshake inside the LSA the same way `klist` already does. **If your
priority is zero-touch Windows SSO with no separate step at all, the
.NET driver already provides this today** on exactly these Credential-Guard
machines, because .NET's `NegotiateAuthentication` calls into SSPI and the
LSA does the crypto itself, returning only opaque tokens that never need to
leave the enclave.

### Requiring Kerberos: the `kerberos` property

Set `kerberos=true` (URL or connection property) to require Kerberos. The
driver then fails the connection unless the appliance completes a mutually
authenticated Kerberos exchange. A bare "authentication OK" from the server
with no exchange is refused. `krb5Keytab`, `krb5Principal` and
`winSsoHelper=true` imply the same requirement. Without any of these, a
ticket-cache-only user is not protected from a rogue server that skips
Kerberos, so set `kerberos=true` for Kerberos logins.

### The installer configures Kerberos and DBeaver automatically

The MSI (Windows), the `.pkg` (macOS) and the rpm/deb packages (Linux) each
ship two additional, visible, optional installer features/steps, ON by
default because both are safe no-ops in every risky case:

- **Kerberos auto-config** writes a `krb5.conf`/`krb5.ini` if this machine
  doesn't have one -- never a hardcoded realm or KDC address. The realm is
  taken from, in order: an existing config's own `default_realm`; an
  existing Kerberos ticket's principal; an MDM-delivered Kerberos SSO
  Extension / Platform SSO profile; this machine's DNS search domain
  (validated -- rejects a bare label like `lan` or a Bonjour `.local`
  domain, and requires its `_kerberos._tcp` DNS SRV record to actually
  resolve); or an explicit `--realm`/`-Realm` argument. Domain membership
  (the DNS-search-domain route) is correct and usually wins on Windows/
  Linux; on **macOS an unbound machine is the common case, not an edge
  case** -- most enterprise Macs are MDM-managed via Jamf/Intune rather than
  AD-joined, so the ticket-principal and SSO-profile routes are what
  actually resolve the realm there, and an unbound Mac with none of those
  falls through cleanly to `--realm` with no error. If a config
  **already exists**, it is never overwritten: only the specific
  settings this driver needs that are **missing** get added (each tagged
  `# added by the SmartWire installer`); anything already present, even if
  it differs from our recommendation, is left completely alone and reported
  instead. Run it by hand any time:
  ```sh
  sudo ./setup/setup-kerberos.sh --configure                            # Linux/macOS
  sudo ./setup/setup-kerberos.sh --configure --realm YOUR.REALM.EXAMPLE # when no source above applies
  ./setup/setup-kerberos.ps1 -Configure                                 # Windows, elevated
  ```
  Add `--check` / `-DryRun` to audit or preview without changing anything.
  **Undo**: delete `/etc/krb5.conf` (Linux/macOS) or `%WINDIR%\krb5.ini` and
  `C:\ProgramData\MIT\Kerberos5\krb5.ini` (Windows) -- only if the installer
  actually created them (a backup timestamped `.bak` file next to the
  original is kept whenever an existing file was merged into).
- **DBeaver auto-registration** runs the same `setup-dbeaver.{sh,ps1}` this
  doc describes above as the "one-click setup", automatically, for the
  account performing the install (Windows MSI: the installing user, via
  `Impersonate="yes"`; macOS: the actual logged-in console user, via
  `stat -f%Su /dev/console`). It never touches a saved connection, host,
  database or credential -- only the driver definition. On Linux (rpm/deb),
  where the installer runs as root with no reliable way to identify which
  account will actually use DBeaver, this step is **not** attempted
  automatically; the package prints the one command to run yourself
  afterward, as your own user.

If either step could not complete (no admin/root, or the right per-user
account couldn't be identified), a plain-English request is written to
`~/Desktop/SmartWire-IT-Request/` (or your home directory if there's no
Desktop) describing exactly what an admin would need to do instead --
check there before assuming nothing happened.

---

## Manual registration (optional -- only if you prefer not to use the setup tools above)

1. **Download the jar**: grab `dist/smartwirejdbc.jar` from this repository and
   save it somewhere stable (for example `~/.dbeaver/drivers/smartwirejdbc.jar`).

2. Open DBeaver and go to **Database → Driver Manager → New**.

3. Fill in the driver settings:

   | Field | Value |
   |---|---|
   | **Driver Name** | `SmartWire (Smart Associates)` |
   | **Class Name** | `biz.smartassociates.smartwire.jdbc.SmartWireDriver` |
   | **URL Template** | `jdbc:smartwire://{host}:{port}/{database}` |
   | **Default Port** | `5480` |

4. On the **Libraries** tab, click **Add File** and select the
   `smartwirejdbc.jar` you saved. (Tip: instead of typing the class name, click
   **Find Class** after adding the jar and DBeaver will detect
   `biz.smartassociates.smartwire.jdbc.SmartWireDriver` automatically.)

5. Click **OK** to save the driver.

---

## Each connection

1. **Database → New Database Connection**, choose
   **SmartWire (Smart Associates)**, click **Next**.

2. Enter:
   - **Host**: your NPS host or IP (e.g. `nzhost.smart.lab`)
   - **Port**: `5480`
   - **Database**: e.g. `DEVELOPMENT`
   - **Username** / **Password**

3. (Optional) On the **Driver properties** tab you can set:
   - `securityLevel` — `0` prefer unsecured (default), `1` only unsecured,
     `2` prefer secured (TLS), `3` only secured (TLS). Levels 2/3 encrypt
     the connection; the appliance's self-signed certificate is accepted
     without chain verification (the standard Netezza client behaviour).

4. Click **Test Connection**. You should see the NPS server version. Click
   **Finish**.

You can now browse the full database tree (databases → schemas → tables →
columns, with types, sizes and primary keys) and run SQL in the editor.
`SELECT`, typed result grids, parameterised queries, and external-table
load/unload all work.

---

## JDBC URL reference

```
jdbc:smartwire://<host>[:<port>]/<database>[?user=<u>&password=<p>&securityLevel=0]
```

- Port defaults to `5480` if omitted.
- `user`/`password` may be given in the URL or in DBeaver's credential fields.
- `securityLevel=0` (prefer unsecured) is the only mode today.

Example:

```
jdbc:smartwire://nzhost.smart.lab:5480/DEVELOPMENT?user=admin&password=secret&securityLevel=0
```

---

## Using it from your own JVM code

The same jar works anywhere on a classpath. No `Class.forName` is needed —
JDBC 4.0 service discovery finds the driver.

```java
// javac -cp smartwirejdbc.jar MyApp.java
// java  -cp .:smartwirejdbc.jar MyApp
import java.sql.*;

String url = "jdbc:smartwire://nzhost.smart.lab:5480/DEVELOPMENT"
           + "?user=admin&password=secret&securityLevel=0";
try (Connection c = DriverManager.getConnection(url);
     PreparedStatement ps = c.prepareStatement("SELECT name FROM t WHERE id = ?")) {
    ps.setInt(1, 42);
    try (ResultSet rs = ps.executeQuery()) {
        while (rs.next()) System.out.println(rs.getString("name"));
    }
}
```

---

## What works today / what is coming

**Works, verified live on NPS 7.2 and NPS 11.2:**
- Connect + authenticate (MD5 on NPS 7, SHA256 on NPS 11), from one jar.
- TLS-encrypted connections (`securityLevel=2` or `3`), both generations —
  including the weak self-signed certificates old NPS 7 racks ship.
- `Statement` and `PreparedStatement` (injection-safe parameter binding),
  with real affected-row counts from `executeUpdate`.
- Fully typed `ResultSet` + `ResultSetMetaData` for BOTH result formats the
  appliance uses (frontend-computed rows and real table scans): INT1/2/4/8,
  REAL/DOUBLE, NUMERIC to 38 digits, BOOLEAN, DATE/TIME/TIMESTAMP/INTERVAL/
  TIMETZ, CHAR/VARCHAR (LATIN9 decoded), NCHAR/NVARCHAR/JSON (UTF-8).
- `DatabaseMetaData` catalogue reflection: databases, schemas, tables,
  views, columns (with JDBC types, sizes, nullability), primary keys, and
  type info — this is what powers DBeaver's tree browser.
- External-table high-speed load AND unload (`REMOTESOURCE 'jdbc'`),
  including `.nzlog`/`.nzbad` log-file retrieval.

**Batch inserts:** DBeaver data transfer and Spark write through
`addBatch`/`executeBatch`. A batch of 1000 rows or more loads through one
external table by default (property `batchLoad`, `batchLoadThreshold`). Set `batchLoad=false` to keep per-row commit and per-row update counts.

**On the roadmap (throws a clear "not supported yet" until then):**
- Scrollable/updatable result sets.
- CallableStatement (stored procedures).
- Maven Central publication (coming soon — for now the jar ships from this
  repository and with Smart Associates platforms).

If a tool calls an unimplemented method it gets an explicit
`SQLFeatureNotSupportedException` naming the method — never a silent wrong
answer.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
