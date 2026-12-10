# smartwire.rb - pure-Ruby driver for IBM® Netezza®

Connect Ruby to IBM Netezza (NPS) with **zero gems**: the NPS wire protocol
implemented on the Ruby standard library alone (socket, digest, openssl).
No ODBC, no native client packages, nothing to compile.

Verified live against classic **NPS 7.2** (MD5 auth) and current
**NPS 11.2** (SHA-256 auth) from the same code path.

## Install

There is no gem. Put the `lib` folder of this driver on the Ruby load path.
Without it, `require 'smartwire'` fails with `cannot load such file -- smartwire`.

```bash
ruby -I /path/to/smartwire-drivers/smartwire-ruby/lib your_script.rb
# or, for every Ruby command in the shell:
export RUBYLIB=/path/to/smartwire-drivers/smartwire-ruby/lib
```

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

## Large results: stream the rows (#816)

`c.query(sql)` reads the WHOLE result into memory before it returns. For a
large result, use `c.each_row(sql)`. It reads each row from the socket when
your block asks for it, so memory stays flat (1,000,000 rows: see the PR).

```ruby
n = c.each_row('SELECT id, name FROM big', timeout: 60) { |row| out << row }
c.stream_columns                  # the columns of the row set
s = c.each_row('SELECT ...')      # no block: a SmartWire::RowStream (Enumerable)
s.next; s.first(10); s.close
```

- `timeout:` counts only the time that the driver waits for the server. The
  time that your block uses does not count. When the time is used, the
  driver cancels the statement, reads the answer to the end and raises
  `SmartWire::QueryTimeoutError` (`sqlstate` 57014).
- Early end (`break`, an exception in the block, `RowStream#close`): the
  driver never sends a cancel, in or out of a transaction. It reads the rest
  of the rows and drops them, and never closes the socket in the middle of
  an answer (NPS 7.2 restarts). The connection stays usable. When the server
  sends nothing for `drain_seconds` (a `connect` option, default 60 s; the
  limit restarts at each message), the driver closes the
  connection. To stop a long statement, use `c.cancel` or `timeout:`.
- Inside the `each_row` block, every other statement on the connection
  raises `SmartWire::Error` ("busy") and sends nothing.
- A `RowStream` that you stop reading (or drop) stays open until the next
  statement on the connection. That statement first reads the rest of the
  stream and drops it (no cancel). A later `next` on the stream raises
  `SmartWire::Error` ("a later statement ... ended this row stream").
  Call `RowStream#close` when you stop early. Any thread may call it.
- `c.close` drains an open `RowStream` first, from any thread. A later
  `next` on it raises `SmartWire::ConnectionLostError` ("the connection was
  closed before the end of the stream"), never `StopIteration`.
- When the rest of a stream does not arrive (no data for `drain_seconds`),
  the early end (`break`, `RowStream#close`) raises
  `SmartWire::ConnectionLostError`. The driver closed the connection. The
  server may still run the statement, and it rolls back an open transaction.
  `SmartWire::Client.drain_seconds` (class setting, default 10) is a
  different limit: the drain after a cancel.
- A network fault in the stream raises `SmartWire::ConnectionLostError` and
  marks the connection closed.
- A SQL text that gives two row sets raises `SmartWire::Error` at the second
  one. Use `query_multi`.

## SQLSTATE of a server error (#817)

NPS sends no SQLSTATE. `SmartWire::Error#sqlstate` comes from the first
active row, in `rule_order`, of `lib/smartwire/error-rules.json` (a copy of
the table of the sync Python driver) whose `match` text is in the server
message (any case). No match gives `nil`. `Error#sqlstate_rule` names the
row. The message stays the server text. Example: "relation does not exist"
gives `42P01`, "Query was cancelled" gives `57014`.

## BOOLEAN and VARBINARY with no FROM (#665)

A query with no FROM clause gives the same value as the table path: BOOLEAN
is `"true"` or `"false"`, VARBINARY is a binary String of the raw bytes. A
VARBINARY text that is not `X'<hex>'` raises `SmartWire::Error`.

## Feature matrix (all live-tested on NPS 7.2 and 11.2)

| Capability | Status |
|---|---|
| Connect + authenticate (MD5 / SHA-256, negotiated) | ✅ |
| Full type decoding incl. real-table scans (dbos tuples) | ✅ |
| Injection-safe `?` parameters | ✅ |
| Affected-row counts | ✅ |
| External tables (bulk load AND unload) + .nzlog/.nzbad | ✅ |
| TLS (`security_level:` 2/3, incl. NPS 7 self-signed certs) | ✅ |
| Forward-secrecy check (`require_forward_secrecy:`, #134) | ✅ |
| Multilingual correctness (€, accented, CJK, quotes) | ✅ |

Connect errors (#238): `security_level:` must be an Integer from 0 to 3. Any
other value raises `SmartWire::Error` before any network I/O. A failed login
gives the server reason, for example `Database "X" does not exist.`. `connect_timeout:` (#271, default 30 s, `nil`
for none) bounds the whole handshake: a server that stops in the middle of
the login fails the connect and does not block it for ever.

A failed local-file load (#292, `REMOTESOURCE`; a file that cannot be opened,
or a path that `local_data_dir` refuses) raises `SmartWire::Error` with the
local reason and the server text. The connection stays open for the next
statement. The driver sends the fixed 12-byte EXTAB_ERROR frame, because NPS
reads exactly 12 bytes and takes a longer frame as a new command. A server
that does not end the statement gets two cancels (half and full of
`SmartWire::Client.drain_seconds`), then the close.

TCP keepalive (#257): NPS sends no signal when a connection dies, and the
Linux default waits 2 hours before the first probe. The driver turns keepalive
on by default, so a dead server of an idle connection is found in about 2
minutes.

| Option | Default | Meaning |
|---|---|---|
| `tcp_keepalive:` | `true` | `false` leaves the socket at the OS defaults. |
| `tcp_keepalive_idle:` | `60` | Seconds of idle time before the first probe (1 to 32767). |
| `tcp_keepalive_interval:` | `15` | Seconds between probes (1 to 32767). |
| `tcp_keepalive_count:` | `4` | Probes without an answer before the OS drops the link (1 to 127). |

Ruby sets `TCP_KEEPIDLE` (`TCP_KEEPALIVE` on macOS), `TCP_KEEPINTVL` and
`TCP_KEEPCNT` where the platform has them. An option that the platform lacks
gives one WARNING, and the OS default stays (older Windows cannot set the
count). A link that keepalive finds dead is a lost connection: the statement
raises, and a COMMIT in flight raises `CommitOutcomeUnknownError`.

Transactions, empty SQL and multi-statement SQL (#237): NPS sends no
transaction status, and after an error inside a transaction it ignores every
later statement without an error. The driver follows the transaction itself.
After a statement fails inside a transaction, every statement except
`ROLLBACK` raises `SmartWire::TransactionAbortedError` (`sqlstate` 25P02) and
is not sent. `COMMIT` then sends `ROLLBACK` in its place and raises
`SmartWire::TransactionRolledBackError` (`sqlstate` 40000). A timeout or a
cancel inside a transaction leaves it failed when the server answers the
cancel with an error. If the statement finished before the cancel arrived,
the transaction stays open and the statement is part of it: call `ROLLBACK`
after a timeout when you do not want it. Empty or blank SQL raises
`SmartWire::Error` and sends nothing. `c.query` gives the one row set of the
text. When two or more statements return rows, `c.query` raises
`SmartWire::Error` (#487): the server ran every statement, and
`error.results` holds all the results. `c.do` gives the TOTAL row count of the INSERT, UPDATE and DELETE
statements of the text (`insert 3 rows; update 2 rows; select 1` gives 5); a
text with none of them gives the count of the last statement (#635). Before
#635 it was always the count of the last statement. `c.query_multi(sql)` gives one `Result` per
statement, in order, each with `tag` and `update_count`. If a statement fails,
the call raises its error, and `error.results` holds the results of the
statements before it.

COMMIT outcome (#252): a `COMMIT` that the server answers with `ROLLBACK`
raises `SmartWire::TransactionRolledBackError` (`sqlstate` 40000), also as a
later statement of a multi-statement text. When the connection is lost after
the `COMMIT` went out and before its answer arrived, the driver raises
`SmartWire::CommitOutcomeUnknownError` (`sqlstate` 08007): the server may have
committed, so read the data again before you retry. A `COMMIT` tag that
arrived before the loss means committed. A `COMMIT` answered with the NOTICE
"transaction is aborted, COMMIT ignored" (#282) was rolled back by the server:
it raises `SmartWire::TransactionRolledBackError` (`sqlstate` 40000) with the
notice text.

```ruby
first, second = c.query_multi('SELECT 1 AS a; SELECT 2 AS b')
```

Cancel and timeout (#188): `c.cancel` (safe from another thread) asks the
server to stop the running statement, which then fails with
`Query was cancelled.`. A `Timeout.timeout`, `Interrupt` or `Thread#raise`
during a statement does not close the socket, because NPS 7.2 restarts when
a client closes mid-query. The driver sends the NPS cancel request on a new
connection (in plaintext, as NPS requires; it carries only the session key),
reads the answer to its end within 10 s, rolls back a transaction that a
cancelled `BEGIN` or `COMMIT` left open, and then raises the original
exception. Only if that fails does it close the connection. If the
statement has not ended after 5 s, the driver sends the cancel request once
more, because a first cancel can be lost. The cancel request goes to the
connected peer address, not to a new DNS lookup. `c.close` while a statement
runs in another thread cancels and drains that statement first.

Forward secrecy (#134): NPS 7.2 negotiates TLS 1.2 with RSA key exchange
(`AES256-SHA256`). A recorded session of that kind can be decrypted later with
the server's RSA key. The driver writes one warning per such connection to
`$stderr`. Pass `require_forward_secrecy: true` to refuse the session: the
driver closes the socket before any authentication byte and raises
`SmartWire::Error` with the protocol and cipher. The option also needs a TLS session. With it, `security_level:` 0 asks
for TLS as level 2 does, level 1 is refused before any network I/O, and a
server that declines TLS is refused before any authentication byte.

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

After a Timeout or an Interrupt (Ctrl-C) during COMMIT, `client.last_commit_outcome` is `:rolled_back`, `:unknown` or `:committed`. A Timeout also raises 40000 or 08007; an Interrupt stays an Interrupt (#298).
