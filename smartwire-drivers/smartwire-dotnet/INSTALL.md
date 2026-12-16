# Installing SmartWire for .NET (package: `smartwire-dotnet`)

## 1. What you get

`SmartAssociates.SmartWire.dll` — a pure ADO.NET provider for IBM® Netezza®
(NPS). Zero native dependencies: it talks the NPS wire protocol directly over
`TcpClient`/`SslStream`. Targets .NET 8, .NET 10 and .NET 11. The installers carry the .NET 8 build, which also runs on .NET 10 and 11.

## 2. Prerequisites

- .NET 8, 10 or 11 runtime (or SDK) on the target machine.
- Network access to your Netezza appliance's SQL port (default 5480).
- Linux/macOS: `sudo`/admin rights to install the package.
- Windows: administrator rights to run the MSI.

## 3. Install

The file names in the `installers/` folder of the repository start with the
platform: `redhat_fedora-` for rpm, `ubuntu_debian-` for deb, `macos-` for pkg
and `windows-` for msi. In the commands below, `<version>` is the version in
the name of the file that you have. Run `ls installers/` to see it.

### RPM

```bash
sudo rpm -i redhat_fedora-smartwire-dotnet-<version>.rpm
```

Expected: exit code 0, no error lines. Verify: `rpm -ql smartwire-dotnet`
should list `/usr/local/lib/smartwire/SmartAssociates.SmartWire.dll`, the two
setup scripts in `/usr/local/share/smartwire-dotnet/setup/` and the licence files.

### DEB

```bash
sudo dpkg -i ubuntu_debian-smartwire-dotnet-<version>.deb
```

Expected: `Setting up smartwire-dotnet (<version>) ...`. Verify with
`dpkg -L smartwire-dotnet`.

### macOS (.pkg)

```bash
sudo installer -pkg macos-smartwire-dotnet-<version>.pkg -target /
```

Expected: `installer: The install was successful.`

**Setup scripts on macOS (#903).** The pkg installs its setup scripts in
`/usr/local/share/smartwire-dotnet/setup/`. Before 0.2.10 they were in
`/usr/local/share/smartwire/setup/`, the directory of the C package
(`smartwire`). The postinstall script removes those old copies only when
`pkgutil --pkg-info biz.smartassociates.smartwire` finds no C package
receipt. While the C package is installed, it owns these files and they
stay.

### MSI (Windows)

```powershell
msiexec /i windows-smartwire-dotnet-<version>.msi /qn /norestart /l*v install.log
```

Expected exit code `0` (or `3010` — reboot required to finish a deferred
file replacement; see the JDBC driver's INSTALL.md step 3 for why that
happens and how to confirm the new files actually landed).

## 4. Verify it worked

**Linux/macOS:**

```bash
ls -la /usr/local/lib/smartwire/SmartAssociates.SmartWire.dll
```

**Windows:**

```powershell
Get-Item "C:\Program Files\Smart Associates\SmartWire\lib\SmartAssociates.SmartWire.dll"
[Environment]::GetEnvironmentVariable("SMARTWIRE_HOME", "Machine")
```

Expected: the DLL exists with today's/release date, and `SMARTWIRE_HOME`
points at the install directory (`C:\Program Files\Smart Associates\
SmartWire`). If `SMARTWIRE_HOME` is empty, open a NEW terminal — machine
environment variable changes don't apply to already-open shells.

## 5. First query

Reference the DLL from your project with a `<Reference>` item in your `.csproj`.
Do not use `dotnet add reference`: that command takes a project file, and it
fails with "Project '...dll' is invalid" for a DLL. On Linux the path is
`/usr/local/lib/smartwire/SmartAssociates.SmartWire.dll`. On Windows it is
`C:\Program Files\Smart Associates\SmartWire\lib\SmartAssociates.SmartWire.dll`.

```xml
<ItemGroup>
  <Reference Include="SmartAssociates.SmartWire">
    <HintPath>/usr/local/lib/smartwire/SmartAssociates.SmartWire.dll</HintPath>
  </Reference>
</ItemGroup>
```

Then:

```csharp
using SmartAssociates.SmartWire;

using var conn = new SmartWireConnection(
    "Host=your-appliance-host;Database=DEVELOPMENT;Username=admin;Password=yourpassword");
conn.Open();

using var cmd = conn.CreateCommand();
cmd.CommandText = "SELECT CURRENT_CATALOG, CURRENT_USER";
using var rdr = cmd.ExecuteReader();
while (rdr.Read())
    Console.WriteLine($"{rdr.GetString(0)} / {rdr.GetString(1)}");
```

Expected output: your database name and username, no unhandled exception.

## 6. Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `FileNotFoundException` for the DLL at runtime | reference path wrong, or DLL not actually where step 4 expects | Re-run step 4's check; confirm your `.csproj`'s `<Reference>`/`<HintPath>` matches. |
| `SocketException: Connection refused/timed out` | wrong host/port, or firewall | `python3 packaging/smartwire-diagnose.py --probe your-appliance-host:5480` from a machine on the same network segment. |
| Works from a terminal opened before install, not after | `SMARTWIRE_HOME`/env vars only refresh in NEW processes | Open a new terminal/IDE session. |
| MSI shows exit `3010` | a locked file deferred replacement to reboot | Reboot, then re-check the DLL's timestamp/hash against the release notes. |

---

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
