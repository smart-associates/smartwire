# SmartWire DBeaver plug-in (test package, Issue #1042)

This folder builds an Eclipse update-site archive for DBeaver CE. The archive
adds the driver entry **SmartWire (Netezza)** with the SmartWire icons. DBeaver
downloads the driver jar from Maven Central
(`maven:/biz.smart-associates:smartwire-jdbc:RELEASE`).

The package does not replace the built-in Netezza driver. Existing connections
do not change. The SmartWire installers write a different driver entry
("SmartWire", id `generic:smartwire`). This plug-in uses the id
`smartwire:smartwire_jdbc`, so the two entries do not clash.

| File | Content |
|---|---|
| `bundle/plugin.xml` | The driver entry (extension point `org.jkiss.dbeaver.dataSourceProvider`) |
| `build_dbeaver_plugin.py` | Builds the bundle, the feature and the p2 archive |
| `../tests/test_dbeaver_plugin_1042.py` | Offline checks of the built archive (CI) |

The icons come from `docs/dbeaver/icons/`. The version is the driver version
from `smartwire-drivers/smartwire-jdbc/pom.xml` plus a qualifier.

## Build

The build needs Python 3 only. It needs no Eclipse, no Maven and no network.

1. Run the build:

   ```
   python3 packaging/dbeaver-plugin/build_dbeaver_plugin.py
   ```

2. Find the archive in `packaging/dbeaver-plugin/build/smartwire-dbeaver-<version>.zip`.

3. Run the offline checks:

   ```
   cd packaging && python3 -m pytest -q tests/test_dbeaver_plugin_1042.py
   ```

Two builds from the same commit with the same Python version give the same
archive bytes. Another Python or zlib version can compress to other bytes.
The default qualifier is `v` plus the UTC commit time of HEAD, to the second
(`vYYYYMMDDHHMMSS`). Use `--qualifier` to set it. The build stops if the pom
version is not a release version (for example `0.2.12-SNAPSHOT`).

## Install

Use DBeaver CE 26.3 or later, from the zip (Windows), the tar.gz (Linux) or
the installer. The Microsoft Store version is not tested. See
[Microsoft Store version](#microsoft-store-version).

1. Start DBeaver.
2. Select **Help > Install New Software...**.
3. Click **Add...**.
4. Click **Archive...** and select the file `smartwire-dbeaver-<version>.zip`.
5. Click **Add**. The list shows the category **SmartWire**.
6. Tick **SmartWire**. The item **SmartWire (Netezza)** is ticked too.
7. Click **Next**, then **Next** again.
8. Select **I accept the terms of the license agreement**. Click **Finish**.
9. If the dialog **Trust Authorities** opens, tick the listed site and click **Trust Selected**.
   The site is the DBeaver update site. It shows because the option
   "Contact all update sites during install to find required software" is on.
10. In the dialog **Trust Artifacts**, tick the row **Unsigned** and click **Trust Selected**.
    The package is not signed. The dialog lists the SmartWire feature and bundle.
11. Click **Restart Now**, then **Yes**.

## Connect

1. Select **Database > New Database Connection**.
2. Type `smartwire` in the search field.
3. Select **SmartWire (Netezza)** and click **Next**.
4. Type the host, the database, the user name and the password. The default port is 5480.
5. Click **Test Connection ...**.
6. The first time, the dialog **Download driver files** opens. It shows
   `biz.smart-associates:smartwire-jdbc:RELEASE`, version 0.2.11. Click **Download**.
7. Make sure that the test shows `Connected` and the driver `Smart Associates Netezza JDBC Driver 0.2.11`.
8. Click **OK**, then **Finish**.

For Kerberos, leave the password empty. The driver entry allows an empty
password. Read `smartwire-drivers/smartwire-jdbc/DBEAVER.md` for the ticket
set-up.

For a password login, tick **Save password**, or type the password when
DBeaver asks for it. If you clear **Save password**, DBeaver can connect with
an empty password from the SQL editor, and the server then refuses the login.

## Uninstall

1. Delete the connections that use **SmartWire (Netezza)**. After the uninstall,
   these connections stay in the list, but they have no driver.
2. Select **Help > Installation Information**.
3. On the tab **Installed Software**, select **SmartWire (Netezza)**.
4. Click **Uninstall...**, then **Finish**.
5. Click **Restart Now**, then **Yes**.
6. Make sure that **Database > New Database Connection** shows no
   **SmartWire (Netezza)** entry.

DBeaver keeps the downloaded jar in its driver cache:
`DBeaverData/drivers/maven/maven-central/biz.smart-associates/`. You can delete
this folder.

## Install without the user interface

DBeaver contains the Eclipse p2 director. The director runs inside the
DBeaver install and changes the profile of that install (`DefaultProfile`,
from `configuration/config.ini`). Thus the commands need no `-destination`
and no `-profile`. These are the forms that were tested on DBeaver CE 26.3.0
(Linux tar.gz and Windows zip).

1. Close DBeaver.
2. Open a terminal in the DBeaver folder (the folder that holds `dbeaver` or `dbeaverc.exe`).
3. On Linux, type:

   ```
   ./dbeaver -nosplash -consoleLog -application org.eclipse.equinox.p2.director -repository "jar:file:/path/to/smartwire-dbeaver-<version>.zip!/" -installIU biz.smartassociates.smartwire.dbeaver.feature.group
   ```

   On Windows, type:

   ```
   dbeaverc.exe -nosplash -consoleLog -application org.eclipse.equinox.p2.director -repository "jar:file:/C:/path/to/smartwire-dbeaver-<version>.zip!/" -installIU biz.smartassociates.smartwire.dbeaver.feature.group
   ```

4. Make sure that the output shows `is satisfiable` and `Operation completed`.
5. Make sure that `configuration/org.eclipse.equinox.simpleconfigurator/bundles.info` has a line that starts with `biz.smartassociates.smartwire.dbeaver`.

To remove the plug-in, type the same command with
`-uninstallIU biz.smartassociates.smartwire.dbeaver.feature.group` and no
`-repository`.

## Microsoft Store version

The Microsoft Store version of DBeaver was not tested with this package.
Windows keeps the program folder of a Store app read-only, and the p2
installer writes into the folder `p2` next to the program. The install can
fail there. Use the DBeaver CE zip for this test. It needs no administrator
rights.

The zip version keeps its data in `%APPDATA%\DBeaverData`. A Store app can
read files from that folder. To keep the test data apart from the Store
version, start the zip version with its own data folder:

1. Unzip `dbeaver-ce-<version>-windows-x86_64.zip` into a new folder, for example `C:\DBeaverTest`.
2. Open a command prompt in `C:\DBeaverTest\dbeaver`.
3. Type the commands:

   ```
   set APPDATA=C:\DBeaverTest\data
   start "" dbeaver.exe
   ```

4. Make sure that the folder `C:\DBeaverTest\data\DBeaverData` exists after the start.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
