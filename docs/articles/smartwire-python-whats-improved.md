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

A value that cannot be decoded is an error that names the column (SQLSTATE 22021), never a silent wrong character. Inside a transaction the error leaves the transaction open: `rollback()`, `commit()` and the next statement all work.

## Safer by default

A bound value with a quote, a `?` or a NUL byte cannot change the statement. Certificate checks can include the host name (`ssl_verify=full`), and a server cannot talk the driver out of verification by answering "no TLS". With `local_data_dir` set, an external-table load cannot read or write outside that folder. The log no longer carries password digests or bound values.

## Cancel without a restart

`nzpy` has no real cancel, and closing the socket during a query makes NPS 7.2 abort and restart, with about five minutes offline. SmartWire Python sends a proper cancel request, reads the answer to the end, and closes the socket only if that fails.

## Current Python

The driver imports and runs on Python 3.14, and our CI checks the packaged wheels on it. Large results arrive in batches (`fetch_size`, 1000 rows by default) and not as one block in memory.

## What we tested

The tests are in [`smartwire-drivers/smartwire-python/test`](../../smartwire-drivers/smartwire-python/test), and you can read every one. CI runs 74 offline test files on each change. They drive the real driver code against a fake server or in-memory streams, so they need no appliance. A further 51 scripts run against live NPS 7.2 and NPS 11.2 appliances. The scripts that read a million rows run on NPS 11.2 only, and the reason is in the stability paragraph below.

**Security.** Bound values: only numbers and booleans go into the SQL text bare, a text value such as `O'Brien` is quoted and escaped, and a negative number cannot form a `--` comment (`prepare_render_test.py`). The differential test described below also binds a text value with a quote and a semicolon on live appliances. TLS: the TLS 1.2 minimum, the cipher list that NPS 7.2 needs, the warning and the refusal for a session without forward secrecy, and the refusal of a "no TLS" answer when you asked for TLS (`tls_floor_179_test.py`, `tls_ciphers_202_test.py`, `forward_secrecy_134_test.py`, `handshake_security_test.py`). Kerberos: the same file checks that the driver insists on the server's proof of identity, and the live logins are recorded in [`python-kerberos.log`](../../packaging/proof/transcripts/python-kerberos.log) and [`kerberos-nps11.log`](../../packaging/proof/transcripts/kerberos-nps11.log). Credentials: no password digest and no bound value reaches the log, and the connection keeps no copy of the password (`auth_digest_log_test.py`, `param_log_343_test.py`, `password_attr_511_test.py`). A broken or hostile server: malformed frames, impossible lengths and an endless file name all end in an error, not in wrong rows or a hang (`hostile_frames_739_test.py`, `security_72_74_test.py`, `exttab_name_cap_123_test.py`).

**Stability and the NPS 7.2 restart.** NPS 7.2 restarts the whole system when a client closes its socket during a query. So the rule we test hardest is that the driver never does that: on an interrupt, a timeout or an early close it sends the cancel request and reads the answer to its end (`cancel_188_test.py`, `cancel_timeout_448_test.py`, with live runs on both appliances). For the same reason our live tests on NPS 7.2 use small tables. Transactions are checked with a second connection that looks at what the server really committed (`transactions_146_live.py`), and a commit whose answer was lost reports "unknown", not "rolled back" (`commit_outcome_242_test.py`).

**Memory and CPU.** Before streaming, a 5.1 million row result took 1.25 GB and 290 s before the first row arrived. After it, a live read of 1,000,000 rows on NPS 11.2 added 3 MB to the process where it had added 247 MB, and the first row came after 0.32 s where it had taken 14.9 s (`stream_408_live.py`, issue #408). The stock read loop also spun at 100% of one core when the server closed the connection during a statement. `closed_connection_test.py` runs the real loops on a closed socket and requires an error at once.

**Data types.** Our differential test sends one set of edge values through the Python, JDBC and Go drivers and compares each value with the SQL literal that created it. It covers BYTEINT, SMALLINT, INTEGER, BIGINT, four NUMERIC shapes up to 38 digits, REAL, DOUBLE PRECISION, BOOLEAN, CHAR, VARCHAR, NCHAR, NVARCHAR, DATE, TIME, TIME WITH TIME ZONE, TIMESTAMP, INTERVAL and VARBINARY, with the integer limits, NULLs, BC dates and all 256 byte values. Driver tests add ST_GEOMETRY as bytes, NCHAR padding, numpy and pandas time values, and the typed result of a query with no `FROM` (`varbinary_bytes_341_test.py`, `nchar_pad_376_live.py`, `numpy_time_613_test.py`, `text_row_types_490_test.py`).

**Encodings.** CHAR and VARCHAR decode as LATIN9 by default, and `char_varchar_encoding` accepts only a name that the driver knows, checked at connect (`option_checks_615_test.py`). A value that cannot be encoded or decoded fails cleanly (`surrogate_612_test.py`, `decode_tx_972_test.py`).

**Load and unload.** External-table loads and unloads run on both appliances. The tests cover the `local_data_dir` limit, including symbolic links and a directory swapped during the check (`local_data_dir_test.py`, `exttab_parent_swap_98_test.py`), an unload that must not replace an existing file, the cleanup after a failed unload, and the error when a load file is bad (`unload_no_overwrite_656_test.py`, `unload_failed_cleanup_862_test.py`, `extab_error_292_test.py`). The bulk `executemany` path has its own offline and live tests (`executemany_bulk_842_test.py`).

**Catalog.** The DB-API has no catalog calls, so there is nothing to test in this driver. Schema reflection belongs to the SQLAlchemy dialect, and its tests are described in [the Go, SQLAlchemy and pyida post](smartwire-go-sqlalchemy-pyida-whats-improved.md).

The overview for all drivers, with the commands to run the tests yourself, is in [What we tested](../what-we-tested.md).

If you run `nzpy` today, the calls stay the same DB-API calls. Test your rollback paths first, because those change most.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
