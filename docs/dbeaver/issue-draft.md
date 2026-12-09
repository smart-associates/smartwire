# Draft DBeaver issue (open it in dbeaver/dbeaver after the first Central release)

Title: Add a SmartWire driver for IBM Netezza (pure Java, no ODBC)

Body:

**Is your feature request related to a problem?**
The existing Netezza driver in DBeaver needs the IBM `nzjdbc` jar. IBM does
not publish that jar on Maven Central. Users must download it by hand.

**Describe the solution you would like**
Add a second driver entry, "SmartWire (Netezza)", that downloads the open
source SmartWire JDBC driver from Maven Central:

- Coordinates: `biz.smart-associates:smartwire-jdbc` (version `RELEASE`)
- Driver class: `biz.smartassociates.smartwire.jdbc.SmartWireDriver`
- URL template: `jdbc:smartwire://{host}:{port}/{database}`, default port 5480
- Licence: MIT. Source: https://github.com/smart-associates/smartwire
- Pure Java (Type 4). It supports password login, Kerberos and TLS.
- It was tested with DBeaver on NPS 7.2 and NPS 11.2.

**Describe alternatives you have considered**
Users can add the jar by hand as a custom driver. This works, but each user must do it.

**Additional context**
The contribution follows CONTRIBUTING.md. I will send a pull request that
adds the `dataSourceType` and the driver entry to the generic plugin and
the icons. AI-use disclosure: Claude Code helped to write the draft and the
plugin.xml fragment. A human reviewed and tested it.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
