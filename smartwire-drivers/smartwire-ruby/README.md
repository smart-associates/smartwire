# smartwire.rb - pure-Ruby driver for IBM® Netezza®

Connect Ruby to IBM Netezza (NPS) with **zero gems**: the NPS wire protocol
implemented on the Ruby standard library alone (socket, digest, openssl).
No ODBC, no native client packages, nothing to compile.

Verified live against classic **NPS 7.2** (MD5 auth) and current
**NPS 11.2** (SHA-256 auth) from the same code path.

## Quick start

```ruby
require 'smartwire'

c = SmartWire::Client.connect(host: 'nps-host', database: 'DEVELOPMENT',
                            user: 'admin', password: 'secret')

res = c.query('SELECT id, name FROM customers')
res.rows.each { |row| puts row.inspect }   # Strings; nil = SQL NULL

# injection-safe '?' parameters
c.query_params('SELECT * FROM customers WHERE name = ?', ["O'Brien"])

n = c.do('UPDATE customers SET active = false WHERE id = 42')  # row count
```

## Feature matrix (all live-tested on NPS 7.2 and 11.2)

| Capability | Status |
|---|---|
| Connect + authenticate (MD5 / SHA-256, negotiated) | ✅ |
| Full type decoding incl. real-table scans (dbos tuples) | ✅ |
| Injection-safe `?` parameters | ✅ |
| Affected-row counts | ✅ |
| External tables (bulk load AND unload) + .nzlog/.nzbad | ✅ |
| TLS (`security_level:` 2/3, incl. NPS 7 self-signed certs) | ✅ |
| Multilingual correctness (€, accented, CJK, quotes) | ✅ |

External tables (`REMOTESOURCE 'odbc'`):

```ruby
c.do("CREATE EXTERNAL TABLE '/data/out.dat' " \
     "USING (REMOTESOURCE 'odbc' DELIMITER '|') AS SELECT * FROM t")
```

RubyGems publication coming soon. Until then: add `lib/` to your load path.

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. Part of our native-drivers programme.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
