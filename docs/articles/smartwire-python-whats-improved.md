# SmartWire Python: what is greatly improved over IBM's nzpy

IBM's `nzpy` is the open-source Python driver for Netezza. We started from it, ran it against NPS 7.2 and NPS 11.2 appliances, and changed what did not hold up. These are the changes that matter most to a team that runs Python against Netezza every day.

## Your rollback works

In `nzpy`, only the first transaction on a connection is a real one. The appliance does not report transaction state in its replies, and `nzpy` read that silence as "still inside a transaction". After the first commit it never sent `BEGIN` again. Every later statement committed at once, and `rollback()` undid nothing.

There is a second trap. When a statement fails inside a transaction, Netezza ignores the rest and answers `COMMIT` with the word "COMMIT" while it rolls everything back. `nzpy` reported success. SmartWire Python follows the transaction from the command tags and reads the server notice. After a failure, later statements raise SQLSTATE 25P02, and a commit rolls back and raises 40000. Lost work no longer looks like saved work. We tested this on both appliances.

## One driver for NPS 7.2 and NPS 11.2

Three things that work on 11.2 failed on 7.2 with the stock driver. Queries with `?` placeholders failed, because the driver asks for a row description that NPS 7 refuses. External tables failed, because NPS 7 does not know the `REMOTESOURCE` option name that NPS 11 expects. And TLS failed from current Python: NPS 7.2 offers only RSA key exchange, and since Python 3.10 the python.org, Ubuntu, Windows and macOS builds no longer offer it. SmartWire Python skips the refused step, writes the right option name for the server it meets, and sets its own cipher list. A failed handshake now names its cause. A session without forward secrecy logs a warning, and `require_forward_secrecy` refuses it.

## Kerberos single sign-on

`nzpy` has no answer for the server's Kerberos request, so the connection hangs. With `kerberos=True`, SmartWire Python logs in from your ticket cache with no password. The server must prove its identity too. If it asks for a password instead, the driver sends nothing.

## Bulk inserts in under a second

`executemany` in `nzpy` sends one statement and one commit per row. On NPS 11.2, 1,000 rows took 52.7 s in our test. Now a batch of INSERT, UPDATE or DELETE sets runs in one transaction, and the same 1,000 rows took 13.1 s. For plain `INSERT ... VALUES` batches of 20 rows or more, the driver loads through an external table. On NPS 11.2, 1,000 rows took 0.09 to 0.73 s, where the per-row path took 12.0 s. For 10,000 rows the bulk path took 0.36 to 0.61 s against 112 to 146 s. On NPS 7.2, 100 rows took 0.09 to 0.64 s against 4.8 to 10.7 s.

The batch is all or nothing. If set 5 is bad, the error names set 5 and nothing is committed, so a retry does not insert duplicates. This changes behaviour: with `nzpy`, the sets before the failure stayed committed. `executemany_bulk_rows=0` turns the bulk path off.

## Data comes back as stored

Netezza stores CHAR and VARCHAR as LATIN9 (ISO 8859-15). `nzpy` decodes those bytes as LATIN1, so `€`, `Š` and `ž` come back wrong. We decode LATIN9, and we compared fourteen scripts byte for byte on both appliances. BC dates keep their era, `VARBINARY` returns `bytes`, and a negative `INTERVAL` keeps its sign.

## Safer by default

A bound value with a quote, a `?` or a NUL byte cannot change the statement. Certificate checks can include the host name (`ssl_verify=full`), and a server cannot talk the driver out of verification by answering "no TLS". With `local_data_dir` set, an external-table load cannot read or write outside that folder. The log no longer carries password digests or bound values.

## Cancel without a restart

`nzpy` has no real cancel, and closing the socket during a query makes NPS 7.2 abort and restart, with about five minutes offline. SmartWire Python sends a proper cancel request, reads the answer to the end, and closes the socket only if that fails.

## Current Python

The driver imports and runs on Python 3.14, and our CI checks the packaged wheels on it. Large results arrive in batches (`fetch_size`, 1000 rows by default) and not as one block in memory.

If you run `nzpy` today, the calls stay the same DB-API calls. Test your rollback paths first, because those change most.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
