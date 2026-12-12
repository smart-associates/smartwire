# What we fixed in IBM's open-source Netezza drivers

## nzpy, nzgo, nzalchemy and nzpyida: security holes, bugs and the performance traps we took out

*Draft for internal review before publication. Publication depends on the
programme's legal checkpoint.*

---

IBM has released four Netezza client libraries as open source: **nzpy**, the
Python DB-API driver; **nzgo**, the Go `database/sql` driver; **nzalchemy**,
the SQLAlchemy dialect; and **nzpyida**, the Python interface to in-database
analytics (INZA). They are the only Netezza drivers that IBM publishes as
source. IBM's JDBC driver, `nzjdbc.jar`, is a closed binary behind a support
login, so there was nothing to fork: we wrote our own, and the JDBC section covers it.

We forked the four IBM projects because we needed them to work on both Netezza
generations, NPS 7.2 and NPS 11.2, and they did not. What follows is the list
of what we changed and why. Every item was found by reading the source, by a
security audit or by a live test, and every fix has a regression test. All of
them were live-tested on NPS 7.2.1.11 and NPS 11.2.1.10 appliances, except
where an entry says that a proof is still owed.

| Our fork | IBM upstream | Fork point |
|---|---|---|
| `smartwire` 0.2.12 (before: `smartwire-python` 1.17.6+smart.69) | [IBM/nzpy](https://github.com/IBM/nzpy) | master `76434bb` (v1.17.6) |
| `smartwire-go` 12.0.12+smart.15 | [IBM/nzgo](https://github.com/IBM/nzgo) | master `8c25d58` (v12.0.12) |
| `smartwire-sqlalchemy` 0.2.12 (before: 11.1.1+smart.23) | [IBM/nzalchemy](https://github.com/IBM/nzalchemy) | master `a844fbe` |
| `smartwire-pyida` 0.2.12 (before: 1.2+smart.20) | [IBM/nzpyida](https://github.com/IBM/nzpyida) | `3d889d0` (1.2, the last upstream commit, November 2023) |

We checked the nzgo defects against every IBM release tag from v11.0.0 to
v12.0.12. Each one is present in all of them, except where an entry says
that we checked it only at the fork point.

Two changes matter more than the rest:

- **Transactions are real.** In nzpy, and so in nzalchemy and nzpyida, only
  the first transaction of a connection was real: after the first commit,
  every statement committed at once and `rollback()` undid nothing. In nzpy
  and nzgo, a transaction that failed on the server still read as committed.
  The section on transactions and error handling has the details.
- **Kerberos single sign-on.** nzpy could not log in with Kerberos at all.
  It now can, and so can nzalchemy and nzpyida. Our JDBC driver adds Windows
  single sign-on that works under Credential Guard. The Security section and
  the JDBC section have the details.

## How the article is organised

The article groups every fix by topic, with the groups that matter most first. Each item starts with a tag that names the driver: `Python` is smartwire-python (nzpy), `Go` is smartwire-go (nzgo), `SQLAlchemy` is smartwire-sqlalchemy (nzalchemy) and `pyida` is smartwire-pyida (nzpyida). An item that affects more than one driver carries more than one tag. The JDBC section is separate. It lists only our own fixes and improvements.

| Group | Items |
|---|---|
| Security | 37 |
| Data correctness | 29 |
| Transactions and error handling | 14 |
| Reliability | 14 |
| Performance | 8 |
| Compatibility | 23 |
| JDBC (our own driver) | 61 |

## Security

These are the changes where the stock driver let a value, a server or an on-path attacker do something it should not.

### Kerberos

`Python · SQLAlchemy · pyida` **Kerberos single sign-on (nzpy, nzalchemy and nzpyida).** Many sites allow
only Kerberos logins to the appliance. nzpy gave no answer to the server's
Kerberos request (`AUTH_REQ_KRB5`), so the connection hung. Now
`kerberos=True` logs in from the caller's ticket cache with no password.
nzalchemy and nzpyida pass the option to the driver, so they get it too. The
next item has the security rules for this login.

`Python` We added Kerberos to nzpy. It is opt-in, and when the caller asks for it the
server must prove its identity. A failed AP-REP check, a context without the
mutual flag, or an `AUTH_OK` with no Kerberos exchange at all fails the
connection. A server that answers a Kerberos request with a password request
gets nothing.

### TLS and certificates

The TLS negotiation starts in cleartext: the client asks, and the server
answers `S` or `N`. An on-path attacker can change `S` to `N`.

- `Python · Go` **Both drivers** continued in cleartext on an `N` even when the caller had
  configured certificate verification. The attacker could then ask for the
  password in cleartext. With verification configured, an `N` is now fatal.

- `Go` **nzgo** gave `sslmode=require` no effect on the request. The client sends
  the TLS request from the key `securityLevel` only (`conn.go` line 3397).
  It reads `sslmode` later, and only after the server has answered `S`
  (`conn.go` line 3437, `ssl.go` line 40). With `sslmode=require` and no
  `securityLevel`, the client asked for level 0, "prefer unsecured". The
  appliance answered `N`, and the session ran in cleartext (`conn.go`
  lines 3445-3449) although the caller had written `require`. The driver
  also did not check the values: a misspelled `sslmode` failed only after an
  `S`, and a wrong key was ignored. `doc.go` line 102 documents the key
  `additionalLogPath`, but the code reads only `additionalLogFile`
  (`conn.go` line 733), so the documented key did nothing. Now `sslmode`
  `require`, `verify-ca` and `verify-full` ask for level 2, and an `N`
  answer is an error before any login byte is sent. The driver refuses an
  unknown key, an unknown value and a contradiction, such as `sslmode=disable`
  with `securityLevel=3`, before it opens a socket. The error names the key
  and the allowed values. `additionalLogPath` now works. We tested the TLS
  path live on NPS 7.2 and NPS 11.2: `sslmode=require` with no `securityLevel`
  gives a TLS connection, and `sslmode=disable` stays in cleartext.
  A server without TLS 1.2 now refuses such a DSN, where it connected
  in cleartext before.

- `Python` **nzpy** did not check `securityLevel`. The option goes from `connect()`
  (`__init__.py` line 50, default 0) to `i_pack` without a check
  (`handshake.py` line 262). On our build, which has the same code path, we
  measured on both appliances that `securityLevel=-1` connects in cleartext
  with no error, and `True` means level 1, "only unsecured". The value `4`
  gives "Error in handshake" with no reason, and the string `'2'`, for example
  from a URL query, gives `struct.error`. A caller who computes the level
  can lose TLS with no sign of it. `connect()` now accepts only the integers
  0 to 3 and refuses the rest before any network I/O. The error names the
  option and the valid values.

- `Python` **nzpy** retried in cleartext after a TLS setup error, for example an
  unreadable CA file, even when verification was configured. It now raises.

- `Python` **nzpy** gave `ssl=True` no effect at the default `securityLevel=0`. The
  option `ssl` goes to the handshake (`core.py` line 1519, `handshake.py`
  line 72), but `connect()` still sends the level 0, "prefer unsecured"
  (`__init__.py` line 50). The client reads `ssl_params` only after the server
  has answered `S` (`handshake.py` lines 288-293). The appliance answers `N`
  to a level 0 request, and the code then continues in cleartext
  (`handshake.py` lines 321-325), with no error and no log line. A caller who
  passed `ssl=True`, or a CA file with no `securityLevel`, believed that the
  session was encrypted. On our build, which has the same code path, we
  measured on both appliances that `ssl=True` at level 0 gives a plain
  socket, and that a CA file at level 0 fails with a text that blames an
  attacker. Now a TLS option at level 0 asks for TLS as level 2 does. At
  level 1, which allows only cleartext, the driver refuses before any
  network I/O, and the error says that the two options conflict. A live
  run on both appliances gave TLS at levels 0, 2 and 3, and the clear error
  at level 1. `ssl_verify=full` is covered by an offline test only.

- `Python` **nzpy** never checked the server's host name: `check_hostname` was off on
  every path. With a CA bundle as the trust anchor, a certificate that the
  same CA issued for any other name was accepted. In a loopback test the stock
  driver completed TLS with a certificate for `other.invalid` while it
  connected to `127.0.0.1`. Our build has `ssl_verify=none|ca|full`, and `full`
  checks the name.

- `Python` An unrelated nzpy bug pointed the other way. The downgrade guard also refused
  the `N` that the server sends *inside* TLS once the upgrade is done, so
  `securityLevel=3` could never connect to a TLS-enabled server.

- `Python · Go` **No forward secrecy, and no sign of it (nzpy and nzgo).** NPS 7.2 picks
  static-RSA key exchange even when the client offers ECDHE. We measured
  `AES256-SHA256` with nzpy, which never looks at the negotiated cipher
  (`handshake.py` lines 294-299), and `TLS_RSA_WITH_AES_128_CBC_SHA256` with
  nzgo, whose cipher list offers the RSA suites (`ssl.go` lines 30-39). Anyone who
  records such a session and later obtains the server's RSA private key can
  decrypt it. Neither driver told the caller, and neither had a way to refuse
  such a session. Both now log one warning per connection that names the
  protocol and the cipher. The opt-in `require_forward_secrecy` refuses such
  a session, and a cleartext one, before any login byte is sent. NPS 11.2
  negotiates ECDHE and gives no warning.

`Go` **Go: an empty `sslrootcert` turns verification off (nzgo).** In the
`require` mode, the code looks for the file with `os.Stat` and deletes the key
when that fails (`ssl.go` lines 55-60). An empty value therefore reads as "no
root certificate", and the mode keeps `InsecureSkipVerify` on. A DSN built from
a template with an unset variable, with `securityLevel=3` and
`sslrootcert=''`, connected with TLS and no verification on both appliances.
`sslCertificateAuthority` also loads a certificate only when the value is not
empty (line 157). The driver now refuses an empty or blank `sslrootcert` before
any network I/O. The check on NPS 7.2 is still owed.

### SQL injection and bound values

All four libraries build SQL text on the client, so the escaping is the only
thing between a parameter and the statement.

- `Go · Python` **nzgo** interpolated strings with `fmt.Sprintf("'%s'", arg)` and no escaping
  at all. `O'Brien` broke the statement, and a crafted value ran as SQL.
  `nzpy` had the same defect.

- `Go · Python` Both drivers substituted placeholders with a loop that rescanned the text it
  had just inserted. A bound value that contained `?` captured the next
  placeholder, so the next value landed inside the first one's quotes. A `?`
  inside a string literal of the SQL was also treated as a placeholder. The
  substitution is now one quote-aware pass, and a wrong number of arguments
  raises an error.

- `Go · Python` `bytes` and `[]byte` parameters went into `x'...'` raw. A `0x27` byte closed
  the literal. They are now hex-encoded.

- `Python` `nzpy` rendered any parameter type it did not recognise with `str()` and no
  quotes. Only `int`, `float`, `Decimal` and `bool` render bare now. Anything
  else raises.

- `Python · Go` A negative number that follows a minus sign became a line comment. `nzpy`
  renders `int` and `float` parameters bare with `str(arg)` (`core.py`, line 1794),
  and `nzgo` does the same with `fmt.Sprintf("%d", ...)` and `"%f"` (`conn.go`,
  lines 3883 to 3890). `SELECT 5-?` with the value `-1` became `SELECT 5--1`, and
  NPS reads `--1` as a comment. The query returned 5 instead of 6, with no error.
  Every number now renders with a leading space, so the text is `5- -1`.

- `Python` In **nzpy**, a parameter that contained a NUL byte truncated the statement on
  the wire, because the simple-query frame is NUL-terminated. A trailing `AND`
  clause simply disappeared. Such values now raise.

`pyida` nzpyida is an analytics library, so table and column names come from the
catalog and from the analyst's DataFrame. In the live tests on NPS 7.2:

- a filter on the value `nobody') OR ('1'='1` returned every row of the table;
- an `id` passed to `train_test_split` ended the parameter literal of the NZA
  procedure call and dropped a table;
- a column name with a double quote, read from the catalog, left its
  identifier and ran as SQL with the analyst's privileges.

Every value between single quotes now goes through one quoting function, and
every identifier through another. A lint test fails the build if anyone
concatenates a raw quote again. A second layer covers the INZA parameter
string itself (`key=value,key=value`), where a comma in a model, user or
privilege name added a parameter to the procedure call. One shared check now
covers every place that builds that string.

### Credentials and logs

- `Go` **nzgo** wrote the password in cleartext at DEBUG level. At its default
  level, INFO, it wrote every SQL statement to a file in the process working
  directory. Logging is now off by default and never writes the password, the
  salt or the digests.

- `Python` **nzpy** wrote the salt and the MD5 or SHA-256 password digest at DEBUG.
  Those lines are gone.

- `SQLAlchemy` **nzalchemy** called `logging.basicConfig(filename='nzalchemy.log')` at
  import. That wrote a log into the working directory of every application
  that imported it, took over the host application's root logger, and made
  two processes fight over one file lock (IBM issue #14). Logging is now
  opt-in.

- `Python` **nzpy** set its logger to DEBUG by default. `connect()` has
  `logLevel=0` (`nzpy/__init__.py` line 52), and 0 maps to `logging.DEBUG`
  (`nzpy/core.py` lines 1159-1160 and 1172). An application at WARNING still
  got about 88 lines for each connect and the SQL text of each statement.
  The default now leaves the logger level to the application.

- `pyida` **nzpyida** passed the same `logLevel=0` to nzpy by default
  (`nzpyida/base.py` line 240). It no longer forces DEBUG.

- `Python` **nzpy** kept the plaintext password in `Connection.password` after the
  login and after `close()` (`nzpy/core.py` lines 1196-1199). The driver now
  gives the password to the login only and does not keep it.

- `Go` **nzgo** put the password into connection errors. `ParseURL` returns the
  error of `url.Parse` as is (`url.go` line 33), and that error contains the
  whole URL. A connection string without `=` gave `missing "=" after ...`
  with the text of the key (`conn.go` line 689). The errors no longer contain
  the password.

`pyida` On the JDBC path, nzpyida appended the user name and the password to the
JDBC URL as `;user=...;password=...` (`base.py` lines 354, 371 and 378). A
`;` in a password therefore added URL options of its own, and the password
became part of the stored connection string. On Netezza the credentials now
go to the JDBC driver as connection properties.

`pyida` nzpyida's upstream example notebooks also contain a real Watson Studio project
id and access token. We replaced them with placeholders. We cannot revoke the
token, and it remains in the public upstream history.

`Python` **Bound values in the DEBUG log (nzpy).** At log level DEBUG, nzpy writes the
whole buffer that it sends to the server (`nzpy/core.py` line 1833). The
driver puts the bound parameters into the SQL text on the client, so a
password or a card number in a parameter went to the log. It also logs every
result value (for example lines 2094-2107). The driver now logs no bound
value.

`Python` **Result values in the DEBUG log (nzpy).** Besides the bound values, nzpy
writes each result value at level DEBUG: the `field=%d, datatype=..., value=%s`
lines (`nzpy/core.py` line 2087 and the lines after it) and the whole server
message (`Actual message is`, line 2016). A result row can hold personal data
or a secret. The driver now logs only the type and the length of each value,
and the record size.

### Files the server can name

In an external-table load or unload, the server names the client-side file.

`Python · Go` In an external-table load or unload, the server names the client-side file.
With the stock drivers, a server (or anyone who can impersonate one) can read
or write any file the client process can reach. Both drivers now take a
`local_data_dir` option. Inside it, a path that leaves the directory is
refused, a symbolic link at the final component is refused, and a file with a
second hard link is refused. The refusal sends the server a fixed message, so
the error cannot be used to probe which files exist.

`Python · Go` The stock drivers also replace or extend a file that exists. For an unload,
nzpy opens the named file with `open(fname, "wb+")`, which truncates it
(`nzpy/core.py` lines 1916-1918). nzgo opens it with `O_APPEND`
(`conn.go` line 989), so it adds the new rows to the old content. For a load
log, bad-row or statistics file, nzpy truncates in the same way
(`core.py` lines 2459-2467) and nzgo appends (`conn.go` lines 1156-1162).
A repeated unload therefore destroyed the earlier export or duplicated its
rows without a sign, and a server could name any file that the process may
write. Now an unload to a client file that exists fails, and the driver does
not touch the file. The error names the file and the option. The new option
`unload_overwrite=True` (nzpy) replaces the file, and still never through a
symbolic link. A log, bad-row or statistics file goes to the first free
name, such as `T.nzlog.2`, so no log is lost and no old log is appended to. This is a change of behaviour.

`Python · Go` **A failed unload leaves a file behind (nzpy and nzgo).** In an
external-table unload, the server names the client file in the `u` message,
before any data. nzpy opens it at once with `open(fname, "wb+")`
(`nzpy/core.py` lines 1916-1918), and nzgo with `os.OpenFile(...,
O_WRONLY|O_CREATE|O_APPEND, 0644)` (`conn.go` line 989). Neither driver
removes the file when the statement then fails: nzgo has no `os.Remove` call
anywhere in the package, and nzpy has none on this path. A row that the
server refuses, for example a text value that contains the delimiter ("found
delim '|' in a data field"), therefore leaves a file with 0 bytes, or a
partial file, that looks like a result. Now each driver removes the file that
the failed statement created. It removes the file only when the name still
points at the file that it opened (device and inode), and only for an
exclusive create. A file that existed before, a FIFO and an overwrite mode
keep their behaviour. An error of a later statement never removes the file of
an earlier good unload. We ran it on NPS 7.2 and NPS 11.2: the failed unload
leaves no file, and the same unload with good data then writes the file.

### Hostile or broken server

A client driver must survive the server it talks to, and an attacker in the
middle can impersonate that server.

- `Go` **nzgo** panicked on a message length below 4, and allocated whatever a
  length up to 2 GiB asked for. It now refuses lengths outside 4 bytes to
  256 MiB.

- `Python` **nzpy** allocated the full server-chosen length before any byte arrived:
  a 5-byte header could make the client reserve 2 GiB. It now refuses lengths
  above 1 GiB and reads large bodies in 1 MiB pieces, so memory grows only
  with the bytes that actually arrive.

- `Python` In **nzpy**, the decoder for table-scan rows walked a varying-field index
  that the server chooses. A zero-length field did not move the walk forward,
  so one crafted row with the index at 2,147,483,647 kept a CPU core busy for
  minutes. In our sandbox test the stock decoder was still running after
  60 seconds on an 8-byte row. The decoder now bounds the index and requires
  each step to move forward.

- `Go` **nzgo** turned malformed rows, descriptors and load block sizes into
  runtime panics, large allocations or hangs. Each of them is now an error
  that marks the connection bad.

`Python` **Malformed server frames read as good data (nzpy).** `handle_DATA_ROW` reads
each value length from the row and uses it with no check against the row body
(`nzpy/core.py` lines 2538-2563). A length word of 0 moves the read position
back by 4 bytes. A length that is larger than the body gives a short value. A
row with extra values loses them in silence, and a row with too few values
raises a raw `struct.error`. `handle_messages` looks up each message type in a
table (lines 2569-2575), so an unknown type raises a raw `KeyError`. It stops at
the first `Z`, so a second `Z` stays in the stream, and the next query reads
the answer of the query before it. The parser abort `x` only logs a warning
(lines 1933-1935), so a failed external-table load returned with no error. We
ran these frames against a fake server on our build before the fix. The driver
now closes the connection with `ConnectionClosedError` for each frame whose
read position is unknown. A parser abort raises `OperationalError` after the
`Z`.

## Data correctness


Wrong data is worse than an error, because nothing tells you about it.

`Python · Go` **Multi-statement SQL merges or loses result sets (nzpy and nzgo).** NPS
answers `SELECT 1 AS x; SELECT 'a' AS p, 'b' AS q` with two result sets.
nzpy has no `nextset()`. It appended the rows of every statement to one list
and kept only the last row description (`core.py` lines 1883 and 2567). So
`fetchall()` returned `[1]` and `['a', 'b']`, rows of different widths, under
the two columns of the second statement, and nothing marked where one result
ended. nzgo returned only the first result set, and `NextResultSet` found no
more (checked at the fork point only). Now each statement has its own result
set: `Cursor.nextset()` in Python, `Rows.NextResultSet()` in Go. Live-tested
on both generations.

`Python · Go` **Character corruption on every read (nzpy and nzgo).** Netezza stores CHAR
and VARCHAR as LATIN9 (ISO 8859-15), and it sends those bytes even when the
session asks for UTF-8. nzpy decoded them as LATIN1, and nzgo did no decoding
at all. So `€`, `Š`, `ž`, `œ` and `Ÿ` came back wrong in Python and as invalid
UTF-8 in Go. Both now decode LATIN9. We checked fourteen scripts byte for byte
on both generations, including CJK, right-to-left text and emoji in NVARCHAR.

`Go` **nzgo decode errors.**
- NUMERIC values with scale 0 came back with a trailing NUL byte (`"123\x00"`).
- Timestamp fractions below 0.1 s were printed in nanoseconds with `%02d`, so
  `12:00:00.000123` became `.123000`, a thousand times too large.
- NCHAR was padded in bytes, not characters: an `NCHAR(5)` holding `"ab"` came
  back with 18 trailing spaces.
- The whole statement was lowercased before execution, so any parameterised
  query that touched a double-quoted identifier failed with "relation does not
  exist".
- In a container with an arbitrary UID and no passwd entry, every connection
  panicked on a nil pointer. nzpy had the same defect, as a `KeyError`
  (IBM issue #67).

`Python` **nzpy decode errors.** `abstime` timestamps reused the previous field's value
or raised `UnboundLocalError` (IBM issue #61). TIMETZ values west of UTC
rendered as `12:00+-5:30`.

`SQLAlchemy` **nzalchemy typed results.** Every typed fetch of a DateTime, Date, Time or
float Numeric column raised `AttributeError`, because the result processors
were defined but never exported. Once that was fixed, a second bug appeared:
fractions were read as digits, not microseconds, so `12:00:00.5` became
5 µs instead of 500,000 µs.

- `pyida` `mad()` measured the deviation from `abs(mean)`. For a column with a negative
  mean the result was wrong: 7.75 instead of 2.125 in the live test.

- `pyida` An upload stored each backslash as an apostrophe, so `C:\temp` became
  `C:'temp`.

`Python` **Dates before the year 100, and BC dates, read wrong (nzpy).** For a query on
a table, nzpy builds the date text with `"{0:02d}-{1:02d}-{2:02d}"`
(`nzpy/core.py` line 2151) and the timestamp text in the same way (lines
2205-2214). The year has two digits at least, and a BC year is negative. So
`0044-03-15 BC` came back as `-43-03-15`, and `0001-01-01 BC` as `00-01-01`,
which every parser reads as the year 2000. For a query without a table, the
function `date_in` (lines 1322-1327) reads the first 10 characters and drops
the ` BC` suffix. So `'0044-03-15 BC'::DATE` gave the date 44 AD, with no
error. For a table, the driver now returns a four-digit year and keeps the
` BC` marker. For a query with no table, a BC date raises `DataError`, and
the years 1 to 99 come back as real dates. We saw the same result on
NPS 7.2 and NPS 11.2.

`Python` **VARBINARY returns text, not bytes (nzpy).** The result reader puts
VARBINARY in the same branch as VARCHAR and decodes it with the character
encoding (`nzpy/core.py` lines 2097-2103). The code points of the encoding
change 8 byte values, so the original bytes cannot be recovered. VARBINARY
and ST_GEOMETRY now return `bytes`.

`Go` **Go: values that read wrong without an error (nzgo).** The result reader
formats DOUBLE PRECISION with `%.15g` (`conn.go` line 3016). A DOUBLE has 17
significant digits, so `123456789012345.6` came back as `123456789012346`. It
formats TIME with seconds only (lines 3041-3050), so `23:59:59.999999` came
back as `23:59:59`. It returns VARBINARY as a Go `string` (lines 2974-2989),
so the byte `0xff` was damaged. The driver now reads DOUBLE with full
precision, keeps the microseconds of TIME, and returns `[]byte` for
VARBINARY.

`SQLAlchemy` **SQLAlchemy: a NULL in a NUMERIC column fails the query (nzalchemy).** For
the type OID 1700, the result processor returns the bare class
`decimal.Decimal` (`nzalchemy/nzpy.py` lines 12-13). SQLAlchemy calls the
processor for every value, so one NULL raised `TypeError: conversion from
NoneType to Decimal is not supported` and the whole query failed. The
processor now passes `None` through.

`Python` **Result types depend on the query path, and `cursor.description` is not PEP 249
(nzpy).** For a query on a table, nzpy returns NUMERIC as a string
(`nzpy/core.py` lines 2250-2251) and DATE and TIMESTAMP as strings (lines
2147-2155 and 2195-2214). The same values from a query without a table come
back as `Decimal`, `date` and `datetime`. So the type of a value depends on
whether the query reads a table. `cursor.description` gives 2-item tuples
(lines 762-772), but PEP 249 requires 7 items. The driver now returns
`Decimal`, `date`, `time` and `datetime` on both paths, and `description` has
7 items. The option `text_values=True` keeps the old strings.

`Python` **Timezone-aware datetimes lose their offset, and NaT fails (nzpy).** The
function that binds parameters writes `datetime`, `date` and `time` values
with `'{}'.format(arg)` (`nzpy/core.py` lines 1778-1783). A timezone-aware
`datetime` gave the text `2024-01-02 03:04:05+05:00`, and the server dropped
the offset in silence, so the stored instant was wrong by the offset.
`pandas.NaT` is a `datetime` subclass. It went out as the text `NaT`, and the
server refused it. The driver now raises `InterfaceError` for an aware
`datetime` and names the parameter. `NaT` binds as NULL, as `None` does. An
aware `time` keeps its offset for a TIMETZ column.

`Python` **TIMETZ loses its offset (nzpy).** For a query on a table, `EncodeTimeOnly`
writes the offset only when it is not zero (`nzpy/core.py` lines 3131-3170).
So `23:59:59+00` came back as `23:59:59`, and a reader could not tell a time
with a zone from a time without one. The same value from a query without a
table kept its offset. The driver now writes the server text form with the
offset always present, so both paths give the same value.

`Python` **NCHAR loses its trailing blanks (nzpy).** NCHAR shares the NVARCHAR branch of
the result reader (`nzpy/core.py` lines 2068 and 2090). The server sends
NCHAR(n) without its trailing blanks, and the code does not pad it. So an
NCHAR(4) value `'ab'` came back as `'ab'`, and an empty one as `''`, although
the server gives `LENGTH` 4. CHAR keeps its blanks. The driver now pads
NCHAR(n) to n characters on every path.

`Go` **Go: NCHAR pads in bytes, not characters (nzgo).** The result reader pads
NCHAR to the field size with `byteBuf = append(byteBuf, ' ')` (`conn.go` line
2961). The loop counts bytes, so a value with multi-byte characters stayed
short, and the padding was right only for ASCII. The server sends NCHAR(n)
without its blanks and gives n characters as the field size. The driver now
pads to n characters.

`Python` **A negative INTERVAL from a table loses its sign (nzpy).** `interval2tm` splits
the months with `int(interval_month / 12)` and `interval_month % 12`
(`nzpy/core.py` lines 2933-2934). Python `%` rounds toward minus infinity, so
`-3 mons` came back as `9 mons`, and `-00:00:01` came back as
`-1 day +23:59:59`. The server prints `-3 mons` and `-00:00:01`. The driver now
rounds toward zero, as the server does.

`Go` **Go: a table column and an expression give different Go types (nzgo).** For a
column of a table, the result reader writes DATE, TIME, TIMETZ and TIMESTAMP as
formatted strings (`conn.go` lines 3035, 3050, 3079 and 3106). For an expression
the same types are `time.Time`. A `rows.Scan` into a `time.Time` worked for one
path and failed for the other. The driver now returns `time.Time` for both
paths. A BC year uses the astronomical year, so 1 BC is year 0.

`pyida` **pyida: `describe()` fails on a small table (nzpyida).** `_get_percentiles`
reads the percentile rows with `list(df)` and then indexes that list by row
number (`nzpyida/statistics.py` lines 164, 167 and 171). The list holds each row
number once. So when two percentile windows share a row, as on any small table,
the index is wrong and the call raises `IndexError`. The query has no `ORDER BY`
on the row number. `describe()` then builds the frame from `itertuples()`
(line 599), which gives namedtuple cells. The driver now looks up the rows by
row number, orders them, and returns NaN with no query for a column that has no
value. A one-column `describe()` has float cells.

`pyida` **pyida: `min()` and `max()` give NaN for a text column (nzpyida).** `ida_min`
and `ida_max` replace the result with NaN when the column has a NULL and the
value is not a number (`nzpyida/statistics.py` lines 978 and 997). A VARCHAR
column with one NULL therefore had no minimum and no maximum. The driver now
keeps the non-NULL extreme, and it works for a single text column.

`Python` **A dict parameter is sent as its repr (nzpy).** `execute` quotes `str(arg)`
for a `dict` (`nzpy/core.py` line 1781). So `{'a': 1}` was stored as the text
`{'a': 1}`, which is not JSON. The driver now refuses a dict parameter.

`Python` **timedelta and the exported wrapper types make invalid SQL (nzpy).** A
`datetime.timedelta`, an `Interval` or a `PGJson` went into the SQL text as
`str(arg)` with no quotes (`nzpy/core.py` lines 1793-1794). `5 days, 0:00:00`
is not valid SQL, so the statement failed. These types now bind as quoted,
typed values.

`Python` **BYTEINT and VARBINARY with no table return text (nzpy).** For a query with
no table, every type code that is not in the reader table falls back to text
(`nzpy/core.py` lines 1336-1337). `SELECT 1::BYTEINT` gave `'1'`, and a
VARBINARY gave the text `X'..'`. These now return `int` and `bytes`.

`Python` **`SET DATESTYLE` turns dates into strings (nzpy).** `date_in` reads the
date as ISO text and returns the raw string when it cannot
(`nzpy/core.py` lines 1322-1327). After a SQL `SET DATESTYLE`, each date with
no table came back as a `str`, with no error. The driver now refuses
`SET DATESTYLE` with `NotSupportedError`.

`Go` **Go: a multi-statement Exec counts only the last statement (nzgo).**
`simpleExec` keeps the result of each command-complete message over the one
before (`conn.go` line 920). So `RowsAffected` gave the count of the last
statement only. It now gives the total of the INSERT, UPDATE and DELETE
statements.

`SQLAlchemy` **SQLAlchemy: TIMETZ reflects as TIMESTAMP (nzalchemy).** The type table maps
the TIMETZ code 1266 to `TIMESTAMP` (`nzalchemy/base.py` line 744). It now
maps to a time type with a time zone.

`Python` **A float parameter with a large exponent cannot be bound (nzpy).** `execute`
renders each parameter that is not a string, bytes, `None` or a date type with
`str(arg)` and no cast (`nzpy/core.py` line 1794). A `float` such as
`1.2345678901234567e+38` therefore reaches NPS as a bare number. NPS reads it as
a NUMERIC constant first and refuses it with `make_const: numeric value out of
range`. A short value such as `1e+300` is stored, so the defect depends on the
digits and the exponent together. We measured the error on NPS 7.2 and
NPS 11.2 with our build, which sent the same text. The driver now sends every
float as `CAST('<repr>' AS DOUBLE PRECISION)`. The stored value reads back bit
for bit.

`SQLAlchemy` **SQLAlchemy: a `Decimal` loses digits on INSERT (nzalchemy).** `NetezzaDialect`
does not set `supports_native_decimal` (`nzalchemy/base.py` lines 753-775), and
the SQLAlchemy default is false. SQLAlchemy then binds a `Decimal` as a Python
`float`. A `NUMERIC(18,0)` key such as `123456789012345678` or a
`NUMERIC(38,10)` amount with more than 15 to 17 digits reached NPS rounded,
with no error and no warning. The same values written through the driver
directly were exact. The dialect now keeps the `Decimal`. We read the values
back as text on NPS 7.2 and NPS 11.2.

`SQLAlchemy` **SQLAlchemy: an Interval column returns text (nzalchemy).** The dialect
defines `INTERVAL` as a plain type with no result processor
(`nzalchemy/base.py` lines 297-298 and 317). A write of a `timedelta` worked,
but the read returned a string such as `'3 days 04:00:00'`. The dialect now
returns a `timedelta`, including negative parts and fractions. An interval with
a year or a month has no fixed length, so that read raises `ValueError` and does
not guess.

## Transactions and error handling

These changes cover the transaction state, the error classes and the SQLSTATE codes. The stock drivers lost work or hid the cause of a failure.

### Transactions

`Python · Go · SQLAlchemy · pyida` **Transactions that were not real (all four drivers).** NPS ends each answer
with a ReadyForQuery message that has an empty body: it carries no
transaction status. nzpy read the empty body as "in a transaction", so after
the first commit it never sent BEGIN again. Every later statement committed at
once, and `rollback()` undid nothing. nzalchemy and nzpyida run on nzpy and
had the same defect. nzalchemy also sent BEGIN on every pool checkout and
dropped the AUTOCOMMIT setting. NPS has a second trap: after an error inside a
transaction, it ignores every later statement and answers COMMIT with
"COMMIT" while it rolls back. nzpy and nzgo reported that COMMIT as a
success, so lost work read as committed. nzpy sends `commit` and checks
nothing (`core.py` line 1659). nzgo checks only the command tag
(`conn.go` lines 811-820), and that tag reads COMMIT. The server also sends
the notice "transaction is aborted, COMMIT ignored; now accepting queries".
Both drivers now read that notice, for `commit()` and for COMMIT, COMMIT
WORK and END sent as SQL text. We tested this live on NPS 7.2 and NPS 11.2:
the failure is hidden from the driver, the COMMIT reaches the server, and
the driver raises SQLSTATE 40000. All four drivers now follow the
transaction from the command tags. After an error, later statements raise
SQLSTATE 25P02, and a commit rolls back and raises SQLSTATE 40000.

- `pyida` After `reconnect()`, autocommit went back to the driver default. An INSERT
  then committed at once, and `rollback()` undid nothing.

- `pyida` `add_column()` and `train_test_split()` committed the caller's open
  transaction. `add_column` calls `self.commit()` before and after the
  `ALTER TABLE` (`base.py` lines 1378 and 1390) and once more at the end
  (line 1412). `train_test_split` calls `idadf.commit()` in every mode
  (`statistics.py` line 825). On a connection in manual-commit mode, the
  earlier work was committed against the caller's wish, and a later
  `rollback()` undid nothing. NPS refuses `ALTER TABLE ... ADD COLUMN` inside a
  transaction block ("Add column may not be called in a transaction block",
  live on NPS 7.2 and NPS 11.2), so `add_column` now raises a clear error on a
  manual-commit connection before it sends or commits anything. An
  autocommit connection works as before, and `train_test_split` commits only
  an autocommit connection. In the live test on both appliances, a manual
  connection kept its open INSERT uncommitted after the refusal, and
  `rollback()` removed it. The same function also set the random column with
  `RAND()` (`base.py` line 1397), a Db2 function that NPS does not have, so it
  failed on NPS. It now uses `RANDOM()`.

- `pyida` On an ODBC connection, `ida_query(..., autocommit=True)` of a statement
  with no result set called `idadb.commit()` in every mode (`sql.py`
  line 122). A manual connection was committed against its caller's wish:
  `DELETE`, then an `INSERT` with `autocommit=True`, then `rollback()` left
  the `DELETE` in place. A failed ODBC statement also did not mark the
  transaction, so a later `commit()` read as a success. The ODBC path now
  follows the mode of its own connection, and a failed statement marks a
  manual transaction as failed. We have an offline proof only, with a
  recording `pyodbc` stand-in. Our lab has only a 32-bit Netezza ODBC driver,
  so a live ODBC run is still owed.

- `pyida` Each `IdaDataBase` wrote its `autocommit` argument to the process-wide
  environment variable `AUTOCOMMIT` (`base.py` line 529), and the commit
  decisions read that variable. So the last connection opened decided for
  every connection in the process: a manual connection committed after an
  autocommit connection opened, and its `rollback()` undid nothing. The mode
  now belongs to each connection.

`Go` **Go: a read-only transaction is not read-only (nzgo).** `BeginTx` adds
`READ ONLY` to a mode string (`conn_go18.go` line 65) and passes it to
`begin`. `begin` ignores the mode and sends only `BEGIN` (`conn.go` lines 758
and 765). So `sql.TxOptions{ReadOnly: true}` gave a writable transaction, with
no error. NPS has no `BEGIN READ ONLY`. The driver now sends
`SET TRANSACTION READ ONLY` after `BEGIN`. If the server refuses it, `BeginTx`
rolls back and returns an error, so a writable transaction never stands in for
a read-only one.

### Errors and SQLSTATE

- `pyida` Any error while `ida_query` fetched the first row read as "this statement
  returns no rows": a bare `except` returned None (`sql.py` lines 187-190).
  A failed fetch now raises.

`Go` **nzgo statement errors.**
- `Exec` of a statement that returns rows, such as `SELECT 1;`, failed with
  "Unknown response for simple exec: 'P'" and marked the connection bad
  (`conn.go` lines 1002-1004). The next call got `driver: bad connection`.
  The rows are now read and dropped.
- A statement that holds only a comment made `QueryContext` panic with a nil
  pointer. The reader returned no rows and no error (`conn.go` line 1227),
  and `conn_go18.go` line 27 used the missing result. It now returns an
  empty result.

`Python` **Every server error is a ProgrammingError (nzpy).** The reader keeps the
error frame as one string (`nzpy/core.py` line 1878), and the string ends with
a NUL byte. `execute` then raises `ProgrammingError` for all of them (line
1840). The code that maps a SQLSTATE knows only two codes, `28000` and
`23505` (lines 1552-1555). So a NOT NULL violation, a divide by zero and an
SQL syntax error all raised the same class, and the caller could not tell
them apart. NPS sends no SQLSTATE, so the driver now maps the server text to a SQLSTATE
and a PEP 249 class with a table of rules (`DataError`, `IntegrityError`,
`OperationalError`). A text that matches no rule stays `ProgrammingError`
with `sqlstate` set to `None`. The NUL byte is gone from the message.

`Python` **File errors in an unload or a load log (nzpy).** In an unload, the close of
the export file is wrapped in `except Exception: pass` (`nzpy/core.py` lines
2353-2358). A disk-full error on the final flush read as success, and the
file was short. A write error is re-raised as a raw `OSError` (line 2329) in
the middle of the exchange, so the socket closed before the server finished
the statement. The load-log file is opened with no guard (lines 2459-2467),
so an unwritable directory raised the same raw error after the commit. The
driver now raises a DB-API error after the server has finished, and it
reports a failed close.

`Python` **Bad option values fail after the statement ran (nzpy).** nzpy stores
`char_varchar_encoding` with no check (`nzpy/core.py` line 1146) and uses it
first when it decodes a row (line 2085). A wrong name raised a raw
`LookupError` after the server had run the statement. The driver now checks
the value in `connect()`.

`Python` **Errors outside the PEP 249 classes (nzpy).** `connect()` raised
`FileNotFoundError` for a missing CA file (`nzpy/handshake.py` line 294), and
`TypeError` for `database=None` (`nzpy/core.py` line 1171). An
authentication failure logged a warning and lost the server reason
(`nzpy/handshake.py` line 516). A missing CA file now raises
`InterfaceError`, `database=None` sends an empty name, and a failed login
keeps the server text.

`Go` **Go: login and DSN errors mislead (nzgo).** A server that asks for an
authentication method that the driver does not use gave
`Unknown authentication response: 2` (`conn.go` line 3326), with no hint of
the cause. A negative `connect_timeout` was accepted (line 576), and a bad
port reached the dial (line 620). These now give clear errors before the
connect.

`Go` **Go: a server error has no SQLSTATE (nzgo).** The `E` frame of a server error
becomes `errors.New(errorString)` (`conn.go` lines 931 and 1270, and four more
places). The library defines `Error` with a `Code` field (`error.go` lines
25-27), but no read of a server frame fills it. So `errors.As(err, &pe)` never
matches a server error, and a caller must parse the English message to tell a
missing table from a unique violation. NPS sends no SQLSTATE. The driver now
returns `*Error`, and it maps the server text to a SQLSTATE with the same
table of rules as the Python driver. A text that matches no rule gives an empty
code. The message text is unchanged. We read `42P01` and `22012` on NPS 7.2
and NPS 11.2.

## Reliability

These changes stop hangs, spins, leaks and crashes, and they let a caller cancel a query or find a dead connection.

`Python · Go` **Sessions nobody can kill (nzpy and nzgo).** The drivers announced client type
13 (Python) and 12 (Go). NPS 7 does not know either type. It lists the session
as `unknown`, and `DROP SESSION` and `nzsession abort` refuse it with `invalid
client type`. A hung Python or Go session could not be ended by an
administrator. Our builds announce ODBC, which both generations understand.
The old behaviour is one environment variable away for anyone who filters
sessions by type.

`Python · Go` **No way to stop a running query (nzpy and nzgo).** NPS stops a query when
the client sends a cancel request that carries the session's process id and
secret key. The server sends that key once, at login. nzgo read the key and
threw it away (`conn.go` lines 3177-3184; `processBackendKeyData`, the
function that stores it, at line 4200, is never called). Its cancel request
therefore carried two zeros (`conn_go18.go` lines 137-139), and the server
never stopped the query. nzpy has no cancel at all. It never keeps the key,
and its `timeout` option is only a socket timeout (`core.py` line 1220).
After a timeout, Python refuses every further read on that socket, so the
only way out is to close the connection while the query still runs. On
NPS 7.2 that is dangerous: the appliance logs showed that a client that
closes its socket during a query makes the backend abort, and the whole
system restarts, with about five minutes offline. Both drivers now send a
real cancel request, read the server's answer to the end within a deadline,
and close the socket only if that fails. Both were live-tested on NPS 7.2
and NPS 11.2 with a query that runs a few seconds, and the next statement on
the same connection got its own answer.

`Python · Go` **Closing a connection during a query can restart NPS 7.2 (nzpy and nzgo).**
`close()` in nzpy (`core.py` line 1670) sends Terminate and closes the socket
at once. It sends no cancel request and waits for nothing. `__exit__` (line
1122) and `__del__` (line 1128) call it, so a `with` block that ends on an
error and a garbage-collected connection do the same. `Close` in nzgo
(`conn.go` lines 1515-1529) does the same: it sends `X` and closes the socket
in a deferred call. A query can be running at that moment, for example after a
socket timeout, after Ctrl-C during `execute`, when another thread closes the
connection, or when the process exits. On NPS 7.2 a client that closes its
socket during a query makes the backend abort (status 134). The whole system
then restarts and stays offline for about five minutes. We measured this in
the appliance logs. It is a defect of the server. A driver can avoid it: it
sends the NPS cancel request first and reads to ReadyForQuery before it closes.
Our drivers now do this with a bounded wait, and close the socket at once only
if the wait fails. We did not run the stock IBM drivers against NPS 7.2 for
this item, because the test would restart the appliance. The evidence is the
upstream code at the fork points and the appliance logs. The cancel request
itself is in the previous item.

`Go` A malformed connection string as the first use of the driver crashed the
process with a nil pointer panic. `parseOpts` (`conn.go` line 660) reports
its errors through `elog.Fatalf` before the logger has started. The driver
now returns an error.

- `Go` **nzgo** looped forever when the server closed the connection during
  authentication, and a load from a client file that did not open hung the
  statement until the socket timed out. Both now fail at once.

`Python` **Connection handling (nzpy).** A closed connection was never detected. The
response loop read zero bytes, matched no message type and read again, so one
dead connection held a CPU core at 100% until the process ended. `close()`
left the TLS socket open after an upgrade. A refused login on NPS 11.2.1.14
was reported as "server closed the connection", so a wrong password looked
like a dead server.

`Python` **A dead peer is found after hours (nzpy).** NPS sends no signal when a
connection dies, for example behind a firewall that drops idle flows. nzpy
sets only `SO_KEEPALIVE` (`core.py` lines 1228-1230) and no timing, so the
operating system decides. On Linux the first probe goes out after 7200 s
of idle time. A pool or a long gap between statements finds the loss only at
the next statement, and a blocking read can wait for a long time. The driver
now sets the idle time (60 s), the interval (15 s) and the probe count (4)
through the options `tcp_keepalive_idle`, `tcp_keepalive_interval` and
`tcp_keepalive_count`, so a dead peer is found in about two minutes. On
older Windows the count cannot be set, and the driver logs a warning. We
read the socket options back on NPS 7.2 and NPS 11.2, with and without TLS.
We did not cut a live link to watch the probes act, so the detection time
is the arithmetic of the settings.

`Python` **A failed unload hangs (nzpy).** In an external-table unload, the server
names the client-side file and waits for the client's status before it sends
the data. When the file did not open, nzpy logged a warning and sent nothing
(`core.py` lines 1924-1925), so the statement hung until a timeout or a
cancel. The file handle also stayed unset, and the data message that follows
passed it on unbound (line 1928). In our live test on NPS 11.2 the unload to
a missing directory hung for the whole 30-second test timeout. Now the
driver answers the server, reads the data into a discard sink, and raises an
error that names the file and the operating-system error. Live-tested on
both generations, with no hang.

`SQLAlchemy` **Dead connections stay in the pool (nzalchemy).** The nzpy dialect defines
no `is_disconnect` (`nzpy.py` line 48, `base.py` line 753), so SQLAlchemy's
default answers "not a disconnect" for every error. When a session died, for
example after `DROP SESSION`, SQLAlchemy kept the dead connection in its
pool and gave it out again. We measured that on both appliances. The dialect
now reports a lost socket as a disconnect, so the pool discards the
connection. A failed transaction is not a disconnect, and that connection
stays in the pool.

`Python` **A lone surrogate stops the connection (nzpy).** When a statement is still
open, `execute` first reads 4 bytes of the earlier answer (`nzpy/core.py`
line 1814), and only then encodes the SQL text as UTF-8 (line 1828). A
parameter with a lone surrogate, such as `'\ud800'`, failed that encode with
a raw `UnicodeEncodeError`. The 4 bytes were gone, so the next `execute` on
the connection waited for ever. The driver now encodes the text before it
reads or sends, and raises `InterfaceError`.

`Python` **Each connect adds one more log file handler (nzpy).** With
`LogOptions.Logfile`, each connect adds a `RotatingFileHandler` for
`nzpy.log` to the logger (`nzpy/core.py` lines 1174-1182), and `close()`
never removes it. Each connection kept one open file, and each record went
to the file once for each earlier connection. The handler now belongs to the
connection, and `close()` removes it.

`Python` **`tcp_keepalive='no'` turns keepalive on (nzpy).** The option is tested for
truth (`nzpy/core.py` line 1228), so every non-empty string turns keepalive
on. The driver now accepts a bool or true, false, yes, no, on, off, 1 and 0,
and refuses other values.

`Go` **Go: every connection rewrites the process-wide logger (nzgo).** `parseOpts`
calls `elog.Initialize` for each new connection (`conn.go` line 733).
`Initialize` writes the global fields and re-points the global `Debug`, `Info`
and `Fatal` loggers (`logger.go` lines 27, 49-52 and 102-113). Each log call
also sets the prefix of the shared logger (lines 135-179). With 16 goroutines on
one pool, the race detector reported 25 races. A second pool with default
settings switched off the file log of the first pool. In the other direction, a
pool that asked for no log wrote its SQL text to a file as soon as another pool
asked for INFO. The driver now guards the logger with a lock, puts the prefix
into the line, keeps the first explicit setting and refuses a later different
one with an error. A live run with two pools is still
owed.

`pyida` **`with IdaDataBase(...)` raises `TypeError` (nzpyida).** `__exit__` is
defined as `def __exit__(self):` (`nzpyida/base.py` line 1779). Python calls
`__exit__` with the exception type, value and traceback, so every `with`
block failed on exit with `TypeError`. The connection was not closed, and
when the block had raised its own error, the `TypeError` hid that error. The
method now takes the three arguments, closes the connection, and returns
`False` so that the error of the block propagates. If the close also fails, the
driver logs it at WARNING and keeps the error of the block. A test covers a
clean block and a block that raises. The live check of a `with` block on both
appliances is still owed.

## Performance

We did not set out to make these drivers faster. The wire protocol and the
appliance set the pace, and 200 parameterised queries cost the same few
seconds over our lab WAN before and after. What we removed are the cases where
a driver burns resources for no reason:

`Python` **The whole result sits in memory (nzpy).** The result reader puts every row
into the cursor before `execute()` returns: `cursor._cached_rows.append(row)`
(`nzpy/core.py` lines 2264 and 2567). A query that returns many rows needs
memory for all of them before the first `fetchone()`, and `fetchone()` gives no
saving. The driver now returns after the first batch (`cursor.fetch_size`,
default 1000) and reads the next batch from the socket at each fetch. A close
with an open result cancels the query and reads to the end of the answer, so
the session stays clean. `fetch_size = 0` gives the old behaviour.

`Python` **A failed `executemany` hides the sets that ran, and it is slow (nzpy).**
`executemany` calls `execute` once for each parameter set, and it sets
`rowcount` only after the loop (`nzpy/core.py` lines 818-836). Under
autocommit, `execute` sends no BEGIN (line 805), so the server commits each
set on its own: one statement and one commit for each row. When set 3 fails,
the exception leaves `rowcount` at -1, sets 1 and 2 are already committed, and
the caller cannot learn how many rows landed. A retry of the whole batch then
inserts duplicates. The same loop is slow. We measured an INSERT batch before
the fix: 1000 rows took 52.7 s on NPS 11.2, and 100 rows took 9.2 s on
NPS 7.2. Under autocommit, a batch of two or more INSERT, UPDATE or DELETE sets
now runs in one transaction: BEGIN, the sets, and one COMMIT. The same
1000 rows took 13.1 s on NPS 11.2, and 100 rows took 4.7 s on NPS 7.2. This is
a change of behaviour. A failure at set k rolls back all the sets, so none is
committed. The error text names the sets that ran, and `rowcount` is 0. One round trip for each set remains.

For a plain `INSERT INTO t VALUES (?, ...)` of 20 sets or more, the driver
now goes further, under autocommit. It writes the sets to a private temporary
file and loads them with one `INSERT ... SELECT` from an external table, in
the same batch transaction. The batch is still all or nothing, and the
error names each bad set with its column. A batch that does not pair with the
column types, for example bytes or non-ASCII text, keeps the per-set path. We
measured 1000 rows on NPS 11.2: 0.09 to 0.73 s, against 12.0 s for the
per-set path. For 10,000 rows it was 0.36 to 0.61 s, against 112 to 146 s.
On NPS 7.2, 100 rows took 0.09 to 0.64 s, against 4.8 to 10.7 s. The option
`executemany_bulk_rows` sets the threshold, and 0 turns the path off.

- `Python` **CPU spin on a dead connection (nzpy).** One closed socket meant one core
  at 100%, forever. It now raises `ConnectionClosedError` at once.

- `Python` **A memory leak per NUMERIC value (nzpy).** The NUMERIC decoder appended four
  entries to a module-global list for every value it decoded, for the life of
  the process. It is now built once.

- `Go` **Quadratic padding (nzgo).** CHAR and NCHAR padding appended one space at a
  time to a string, which is quadratic in the field width. It is now one
  `strings.Repeat`, and the field width is capped at 64 KiB.

- `Python · Go` **Up-front allocations (nzpy and nzgo).** Both drivers sized buffers from the
  server's length before data arrived. They now grow with the data.

- `Go · SQLAlchemy` **Logging I/O (nzgo and nzalchemy).** nzgo wrote every statement to disk at
  its default level, and nzalchemy opened a log file at import. Both are now
  off unless you ask for them.

- `Python · Go` **No extra round trips.** The NPS version probe runs at most once per
  connection, only when an external-table statement needs it, and in the ODBC
  mode it does not run at all.

The SQLAlchemy statement cache, multi-row `INSERT ... VALUES` and cached
reflection were already correct in nzalchemy, and we left them alone. For
real bulk loads, external tables through the driver are still faster than
row inserts by orders of magnitude, and they now work on NPS 7 too.

## Compatibility

Some fixes are not about security or speed. Without them, the drivers simply
do not work on an NPS 7 appliance, which is still most of the installed base
we see.

The other items in this group make the drivers work with NPS 7.2 and NPS 11.2, and with current versions of Python, pandas and SQLAlchemy.

`Python · Go` **Parameterised queries fail on NPS 7 (nzpy and nzgo).** Before it runs a
statement with `?` placeholders, each driver sends `<query> ANALYZE` to fetch
the row description. NPS 7 refuses that from a Python or Go client, so every
parameterised query failed. The driver interpolates the parameters on the
client in any case, so the describe was never necessary. We skip it where the
server refuses it.

`Python · Go` **External tables fail on NPS 7 (nzpy and nzgo).** The `REMOTESOURCE 'python'`
and `REMOTESOURCE 'golang'` literals are compiled into the NPS 11 option parser
and unknown to NPS 7. No single literal works on both generations, and the list
is compiled into the appliance backend, so no catalog setting changes it. The
drivers now rewrite the literal for the connected server, and only inside an
`EXTERNAL` statement, so the same words in a string value or a comment are
left alone.

`Python` **No TLS to NPS 7.2 from current Python (nzpy).** NPS 7.2 offers only
static-RSA key exchange: it negotiates `AES256-SHA256`. nzpy builds its TLS
context with `ssl.create_default_context()` and sets no cipher list
(`handshake.py` line 294). Since Python 3.10, the python.org, Ubuntu,
Windows and macOS builds use a default cipher list with no static-RSA suite,
so the handshake to NPS 7.2 fails with "Error in handshake". We measured
that with the stock Python 3.10+ cipher list: NPS 7.2 failed, and NPS 11.2,
which offers ECDHE, connected. RHEL builds of Python follow the system
crypto policy and still offer the RSA suites, which hides the defect there.
The driver now sets its own list: forward-secret suites first, then the AES
suites that NPS 7.2 needs. A failed handshake now names the cause: no shared
cipher, no shared protocol version, or a certificate that failed
verification. Both appliances connect with either cipher default.

`SQLAlchemy` **nzalchemy does not load on SQLAlchemy 2.0.** Reflection used 1.x-only calls:
bare SQL strings passed to `execute()`, keyword-style bind parameters, and an
`Engine` passed where a connection was needed. `has_table` crashed on the 2.0
inspector's `info_cache` argument, which is also IBM issue #11 ("has_table
returns wrong result": the wrong result was the crash). The pyodbc dialect
imported a module that SQLAlchemy 2.0 removed. All of it now works on 2.0.51
and 1.4.54.

`Go` **nzgo does not build.** Pristine IBM master does not `go build`: `go.mod`
declares no requirements while `conn.go` imports a JWT library, and the
`hstore` subpackage calls unexported functions of the parent package. `go vet`
failed on nine unreachable statements and a broken `Fatalln`, which blocked
`go test` for the whole package. The test file that did run reported about
twenty tests as passing while connected to nothing.

`pyida` **nzpyida breaks under pandas 3.** Column types were chosen by comparing dtypes
by identity, so text and date columns became `DOUBLE` and every upload failed.
`np.array_split` now returns arrays, not DataFrames, so any upload of more than
one chunk failed. One-column statistics read `series[0]`, which pandas 3 treats
as a label. All three are fixed, and the upload test runs under pandas 2 and
pandas 3 in CI.

`SQLAlchemy` **nzalchemy URL options are all strings.** `create_connect_args` copies the
URL query into the driver arguments as it is (`nzpy.py` lines 72-75:
`opts.update(url.query)`). A value such as `?securityLevel=2` therefore
reaches `connect()` as the string `'2'`, and the nzpy handshake raises
`struct.error` (`handshake.py` line 262). We measured that error on our build
before the fix, which has the same code. The URL form of the option never
worked, and the same holds for any other typed option. The dialect now
converts each query value by the type of the option's default in `connect()`,
and a wrong type or a repeated option raises an error with the option
name. We checked it live on NPS 7.2 and NPS 11.2: `?securityLevel=2` gives a TLS
session, and `?securityLevel=1&tcp_keepalive=false` gives a cleartext session
with keepalive off.

- `pyida` The database name came from a system table that a least-privilege account
  cannot read, so those users could not connect at all.

`SQLAlchemy` **SQLAlchemy: reflection fails for a normal user (nzalchemy).**
`get_table_comment` reads the system table `_t_description`
(`nzalchemy/base.py` line 1228), and NPS refuses that table to a user who is
not an administrator. So `Table(..., autoload_with=engine)` failed with
"Permission denied". `get_columns` also returns the raw upper-case column
name (lines 1098-1135) although the dialect sets `requires_name_normalize`
(line 776), so a reflected table did not match the same table that Core code
declared. The dialect now reads the comment from the view `_v_object_data`, which a
normal user may read, and it normalises the column names.

`Python` **The cursor API breaks PEP 249 (nzpy).** `clear()` sets `arraysize` back to 1
at each `execute` (`nzpy/core.py` line 926), so a value that the application
set once was lost. `fetchmany(-1)` passes the number to `islice` (line 870)
and raises a raw `ValueError`. `close()` only sets `self._c = None` (line
892), so a closed cursor still returned the rows of its last result.
`Connection.cursor()` has no check (line 1652), so it returned a cursor on a
closed connection. The driver now sets `arraysize` once, raises a DB-API
error for a negative size, refuses fetches on a closed cursor and refuses a
cursor on a closed connection.

`pyida` **pyida: a user with no right on `_V_OBJECT` cannot connect (nzpyida).** The
ODBC constructor detects Netezza with `select count(*) from _V_OBJECT`
(`nzpyida/base.py` line 324). A normal user has no right on the table below
that view, so the probe failed. The code then tried the Db2 probe and raised `IdaDataBaseError`. The driver now
probes with `select count(*) from _v_dual`. Db2 has no `_v_dual`, so the Db2
probe still runs there.

`Python` **`from nzpy import *` fails, and the type objects match almost nothing
(nzpy).** `__all__` holds the objects, not their names (`nzpy/__init__.py`
line 100), so `import *` raises `TypeError`. The PEP 249 type objects
`STRING`, `NUMBER` and `DATETIME` are single type codes (lines 87-97). So
`description[0][1] == STRING` was false for CHAR, NVARCHAR and the other text
types. The type objects now compare equal to every code of their group.

`SQLAlchemy` **SQLAlchemy: names, keys and foreign keys from reflection (nzalchemy).**
Reflection returned the upper-case names of the catalog without
normalisation, lost the order of a composite primary key, and split a
composite foreign key into one key for each column (`nzalchemy/base.py`
lines 1019, 1139 and 1168). Reflection now gives lower-case names, keeps the
key order and groups each foreign key.

`SQLAlchemy` **SQLAlchemy: DDL that NPS refuses (nzalchemy).** `Float(53)` compiled to a
type that NPS refuses (`visit_FLOAT`, `nzalchemy/base.py` line 570), and
`LargeBinary` compiled to BYTEA (line 657). `Text` had no mapping. So pandas
`to_sql` failed for float and string columns. Each now compiles to an NPS
type.

`SQLAlchemy` **SQLAlchemy: multi-row VALUES (nzalchemy).** The dialect sets
`supports_multivalues_insert = True` (`nzalchemy/base.py` line 773), but NPS
refuses a multi-row VALUES. `to_sql(method='multi')` failed. The flag is now
false.

`SQLAlchemy` **SQLAlchemy: number parameters reach NPS as text (nzalchemy).** The dialect
adds no cast to a bound parameter, and nzpy sends it untyped. So
`sum(case(...))` and `? + ?` failed on the server. On SQLAlchemy 2.0 the
dialect now casts integer and float parameters.

`SQLAlchemy` **SQLAlchemy: no DISTRIBUTE ON, and CREATE TABLE AS loses its parameters
(nzalchemy).** `post_create_table` reads an attribute that a `Table` cannot
get (`nzalchemy/base.py` line 514), so there was no way to set
`DISTRIBUTE ON`. `CreateTableAs` puts `str(select)` into the DDL (line 1293),
so a bound value became the text `:param_1`. The dialect now takes the
table options `nzdbapi_distribute_on` and `nzdbapi_organize_on`, and sends
bound values as parameters.

`pyida` **pyida: `covar` and `corr` need a right on `_V_OBJECT` (nzpyida).** The two
functions first count rows in `_V_OBJECT` (`nzpyida/statistics.py` lines 716
and 839). A normal user cannot read it, so the call failed. Each check now
calls the function with constant arguments, which every user may do.

`Go · Python · SQLAlchemy · pyida` **Go: the default port is 5432 (nzgo).** `connector.go` line 52 sets
`o["port"] = "5432"`, but `doc.go` line 94 says "default is 5480". A caller who
leaves out the port sends the login to whatever listens on 5432, often a
PostgreSQL server. On both appliances the connect failed with "connection
refused". The default is now 5480. Python had the same gap: `connect()` in
`nzpy/__init__.py` line 49 has `port=5432`. It is now 5480, and nzalchemy and
nzpyida follow because they pass no port. The check on
NPS 7.2 is still owed for Go.

`SQLAlchemy` **SQLAlchemy: nine NPS keywords are not quoted (nzalchemy).** The identifier
preparer uses the set `RESERVED_WORDS` (`nzalchemy/base.py` lines 110-214 and
662). The set lacks `dec`, `exclude`, `first`, `last`, `nulls`, `minus`,
`partition`, `rows` and `range`. NPS refuses each of them as a bare column
name. `CREATE TABLE t (id BIGINT, dec VARCHAR(10))` failed with "expecting an
identifier found a keyword", and so did every ORM model, reflected table and
pandas `to_sql` with such a column. We measured the keyword list of NPS 7.2 and
NPS 11.2 with `CREATE TABLE (word INT)`. The dialect now has a data set of 54
extra words, and it quotes them. The check on NPS 7.2 of
the pandas path is still owed.

`SQLAlchemy` **SQLAlchemy: CREATE INDEX fails on NPS (nzalchemy).** NPS has no index. The
dialect knows it: `get_indexes` returns an empty list with the comment "Netezza
doesn't have indexes" (`nzalchemy/base.py` lines 1196-1198). But
`NetezzaDDLCompiler` (line 509) defines only `post_create_table`, so
SQLAlchemy sends its default `CREATE INDEX`. NPS answers "CREATE INDEX not
supported in this release". Pandas `to_sql` with its default `index=True`, and
every model with `Column(index=True)` or `Index(...)`, failed on both
appliances, and the table was not created. The dialect now skips `CREATE INDEX`
and `DROP INDEX`, sends no statement and logs a warning. A UNIQUE index logs a
louder warning, because it is not enforced. UNIQUE constraints in
`CREATE TABLE` stay. The check of the pandas path from an
installed build is still owed.

`SQLAlchemy` **SQLAlchemy: String and Unicode without a length (nzalchemy).** NPS refuses
`VARCHAR` with no size ("A size must be specified for a varying character
attribute"). The dialect has no rule for `String`, so `Column(String)` and
`cast(col, String)` rendered `VARCHAR` with no length, and NPS refused them.
`cast(col, String)` is the usual way to turn a number into text in
SQLAlchemy. `visit_unicode` is `"NVARCHAR(%d)" % type_.length`
(`nzalchemy/base.py` line 642), so `Unicode` with no length raised
`TypeError: %d format: a number is required, not NoneType` before any SQL went
out. String, Unicode, VARCHAR and NVARCHAR with no length now render with the
length of `Text`, 4000. We ran both cases on NPS 7.2 and NPS 11.2.

`SQLAlchemy` **`from nzalchemy import *` fails on a missing comma (nzalchemy).** In
`sqlalchemy-netezza/nzalchemy/__init__.py`, `__all__` (line 93) has
`"UNICODE"` and `"ARRAY"` with no comma between them (lines 138 and 140), so
Python joins them into the one name `"UNICODEARRAY"`. The list also names
`ARRAY`, `dialect`, `HSTORE`, `hstore`, `JSON`, `JSONB`, `Any`, `All`,
`aggregate_order_by`, `insert` and `Insert`. The module never defines these:
the imports for most of them (lines 75-81) sit inside a string literal, so
they never run. A star import raises `AttributeError` for the first name that
is missing. We found it with the same code in our build, where a run
confirmed the error. We did not run the stock package, because its
installation needs a pinned SQLAlchemy, so the upstream part rests on the
source. `__all__` now lists only names that the module defines, and a test
does the star import.

## JDBC: the driver we wrote because there was nothing to fork

For JVM users, the usual routine is to fetch `nzjdbc.jar` from IBM, match its
version to the appliance, copy it to where each tool can see it, and register
it by hand, on every machine and in every container image. We wrote
`smartwire-jdbc` to remove those steps. It is an independent implementation
of the NPS wire protocol, verified against IBM's published nzgo and nzpy
drivers. It contains no code from another driver, and no IBM binary was
decompiled to write it.

IBM's JDBC driver is closed source, so we make no claim about defects in it.
What we know are its limitations in use, mainly Kerberos: on Windows with
Credential Guard a Java Kerberos login cannot work (see below), and the jar
must be installed and registered by hand. The rest of this section lists our
own fixes and features.

### Security

**Windows single sign-on, including under Credential Guard.** On a
domain-joined Windows machine with Defender Credential Guard, every Java
Kerberos client fails. The Kerberos session key stays inside the enclave, and
Java's GSS implementation needs that key to build its token. The usual workaround, the `allowtgtsessionkey` registry
value, changes nothing under Credential Guard, and we watched it change
nothing. Our driver falls back to a 100 KB helper written in C that calls the
Windows SSPI. The LSA builds the token inside the enclave, and only opaque
tokens cross to Java. The session key never leaves the enclave, which is more
than the registry workaround can say. The result: DBeaver connects with the
password field empty, with no MIT Kerberos installed and no `kinit`.

**Built to the same security bar.** The JDBC driver went through the same
three audits as the forks, and got the same fixes:

- An `N` answer to the TLS request is fatal when verification is configured.
- With `kerberos=true`, a server that asks for a password instead gets nothing.
  The server must also prove its identity with a mutual-authentication AP-REP.
- A configured path to the Windows SSO helper must be a local absolute path:
  UNC and device paths are refused, also after symbolic links and junctions
  are resolved.
- `localDataDir` confines the files that the server can name.
- Server-chosen lengths and block sizes are capped before any allocation, and
  the row decoder bounds the varying-field walk.
- The CI build checks that the committed jar matches a clean build of the
  source, entry for entry.

**TLS without forward secrecy is visible.** NPS 7.2 negotiates
`TLS_RSA_WITH_AES_256_CBC_SHA256`, which has no forward secrecy. The driver
logs one warning for each such connection. `requireForwardSecrecy=true`
refuses such a session, and a cleartext one, before any login byte is sent.
Many current JDK builds, Temurin among them, disable the `TLS_RSA_*` suites
for the whole JVM, and then the JVM cannot open TLS to NPS 7.x. The driver's
error now names that cause and the documented fix, where before it said only
`handshake_failure`.

- *Unknown connection keys were ignored.* The property keys were
  case-sensitive, and a key that the driver did not know was dropped with no
  message. So `sslverify=full` or `securitylevel=3` gave a cleartext session.
  The driver now matches keys without case, refuses an unknown or duplicate
  key, and lists its properties in `getPropertyInfo`.

- *TLS without `securityLevel`.* `sslVerify=ca` or `sslRootCert` alone now asks
  for TLS. A missing certificate file gives its own error.

- *Password in URL errors.* A malformed URL no longer puts the password in
  the exception message.

- *Unload.* A relative file name resolves against `localDataDir`. An unload
  never appends to an old file, because a repeated export would duplicate the
  rows. It also does not replace a file in silence: it refuses an existing
  file, or a link, with a clear error and keeps the file, and the session
  stays usable. The property `unloadOverwrite=true` replaces the file, and
  `unloadTimestamp=true` writes to a new name with a time stamp. The load
  log, bad-row and statistics files go to the first free name, such as
  `NAME.2`. When an unload fails, the driver removes the file that this
  statement created, so a retry is not blocked by an empty file.

- *Hostile server answers gave wrong rows.* A row with more values than its
  descriptor lost the extra value. A second row descriptor before the end of
  the first result replaced it, and the first rows vanished. A duplicate `Z`
  stayed in the stream, so every later query got the answer of the query
  before it. Each of the three cases now throws SQLSTATE 08006 and closes the
  connection. An offline test with a fake server proves it. A live run to show
  that NPS never sends bytes after a `Z` is still owed.

- *A bad Kerberos keytab said "run kinit".* With a `krb5Keytab` that was
  unreadable, or a `krb5Principal` that was not in the ticket cache, the error
  said "No Kerberos ticket found - run kinit" although a valid ticket
  existed. The user ran `kinit` and followed the advice in vain. The text now
  names the keytab or the principal, and the JGSS error stays as the cause.
  The login is still refused, with no fallback to a password. We ran a junk
  keytab and a wrong principal on both appliances, and the control login
  connected.

### Data correctness

**Extreme floating-point values.** On NPS 11.2 we measured that a bare number
with more than 38 digits in its plain form fails with "make_const: numeric
value out of range", and that `Float.MAX_VALUE` as `3.4028235E38` is above the
limit for REAL. A `double` or `float` of that size now goes as
`CAST('<text>' AS DOUBLE PRECISION)`. A value that fits keeps the bare form.
One limit remains: NPS refuses a REAL denormal (`Float.MIN_VALUE`) in every
form, with "underflow". A DOUBLE PRECISION column keeps it exactly.

**Metadata and result types.** `getColumns` reports TIMESTAMP as type 93 and
sets COLUMN_SIZE and DECIMAL_DIGITS for the types that have no `(n)`. The
three key methods, `getImportedKeys`, `getExportedKeys` and
`getCrossReference`, read `_v_relation_keydata` and give the update and
delete rules, the key names and the deferrability. The database version
numbers come from `version()`, and the driver version comes from the pom, so
DBeaver shows the version of the jar. The driver maps the type OIDs that NPS
7.2 and NPS 11.2 send (measured live) for TIMESTAMP, BYTEINT, TIMETZ and
INTERVAL, and `getObject` returns the class that `getColumnClassName` names.
`getBoolean` accepts `t`, `true`, `1`, `y`, `yes` and `on` and their
opposites, and throws SQLSTATE 22018 for other text. These ran live on both
appliances (15 of 15 and 16 of 16 checks). A check in DBeaver itself is still
owed.

**Precision and scale in result metadata.** `ResultSetMetaData` now reports
precision, scale and display size for NUMERIC, CHAR, VARCHAR, NCHAR, NVARCHAR
and VARBINARY columns, and for the fixed-size types. The driver keeps the type
modifier of the row description. The modifier has a server header: 16 bytes on
NPS 11.2 and 12 bytes on NPS 7.2, as we measured. The driver measures the
header at login. When it cannot, it reports 0, "not known". The values equal
`getColumns` COLUMN_SIZE (122 checks on both appliances).

- *Metadata mixed two tables.* On NPS a quoted lower-case table and its
  upper-case namesake are two tables. `getTables`, `getColumns` and
  `getPrimaryKeys` matched the names without case, so DBeaver showed the
  columns and the key of the other table. The metadata now matches names as
  NPS stores them.

- *The row decoder returned wrong values.* A negative INTERVAL lost its sign,
  a BC date read as a wrong year, and an NCHAR value lost its padding. The
  decoder now returns the stored value. A BC date prints with its era, and
  `getDate` throws SQLSTATE 22007 instead of returning an AD date.

- *Timestamps with nanoseconds were rounded by the server.* The driver now
  rounds to microseconds, half to even, as NPS does, and the README documents
  the rule.

- *Binary values.* ST_GEOMETRY reads as bytes, not as text.
  `getBinaryStream` gives the bytes of `getBytes`. `setBytes` refuses more
  than 64000 bytes before the send.

- *Computed FLOAT4.* A computed `nan`, `inf` or `-inf` reads as a value, not
  an error.

- *Locale.* Every `String.format` and every case conversion uses
  `Locale.ROOT`. `setTime` with milliseconds failed under an ar-SA or th-TH
  default locale.

- *`SET DATESTYLE`.* A SQL `SET DATESTYLE` to a style that the driver cannot
  read is refused. Before, it broke every DATE and TIMESTAMP read.

- *`{fn LOCATE(?, ?)}`* keeps the order of the bound values. It swapped them.

- *Large update counts.* A count above 2,147,483,647 rows is read as a long.
  Before, it was 0. The int forms give `Integer.MAX_VALUE`.

- *Multi-statement update count.* `executeUpdate` of a text with several
  statements returns the total of its INSERT, UPDATE and DELETE statements.

- *A NOT NULL column read as nullable.* The catalog sends `ATTNOTNULL` as a
  boolean, and our own earlier change made its text `true`. Two places still
  compared with `t`. `isNullable` and the NULLABLE and IS_NULLABLE columns of
  `getColumns` therefore said "nullable" for a NOT NULL column. They now accept
  both forms. We checked this live on both appliances.

- *Geometry came back as text, and a DST gap threw.* `getObject` of an
  ST_GEOMETRY column returned a String with one character per byte. It now
  returns `byte[]`, the same bytes as `getBytes`, and the metadata names the
  column type. A TIMESTAMP inside a daylight-saving gap of the JVM zone, for
  example `2024-03-31 02:30:00` in `Europe/Paris`, made `getTimestamp` and
  `getObject` throw. It now moves forward by the gap, as `Timestamp.valueOf`
  does. An invalid date such as 2024-02-30 still throws SQLSTATE 22007. We read
  both live on NPS 7.2 and NPS 11.2.

### Transactions and error handling

**Real transactions.** `setAutoCommit(false)` used to be accepted while
`commit()` and `rollback()` did nothing, so a rollback undid nothing. Now the
driver sends BEGIN before the first statement and COMMIT or ROLLBACK when
you call them. NPS has a trap here: after an error inside a transaction, it
ignores every later statement and answers COMMIT with "COMMIT" while it
rolls back. The driver therefore marks the transaction failed at the first
error. Later statements throw SQLSTATE 25P02, and `commit()` rolls back and
throws SQLSTATE 40000, so lost work never reads as committed. NPS runs every
transaction as SERIALIZABLE, whatever level you set (measured on 7.2 and
11.2), and `getTransactionIsolation()` now says so.

**Smaller fixes.** A PreparedStatement parameter that was never set throws
SQLSTATE 07001; it is not sent as NULL. Block comments nest, as they do in
NPS. `DatabaseMetaData` reads the catalog of the database that you name, so
a connection to SYSTEM can browse the tables of every other database. With
`kerberos=true` and no user, the driver takes the user from the Kerberos
principal. Without Kerberos, a missing user is a clear error before any
network I/O.

**Commit outcome after a lost connection.** When the connection breaks
during COMMIT, the driver cannot know whether the server committed. `commit()`
and `setAutoCommit(true)` now throw SQLSTATE 08007, "commit outcome unknown",
and send no ROLLBACK on the dead socket. An error answer from the server is
still 40000, because then the outcome is known. A COMMIT that the server
answers with the tag ROLLBACK, or with the notice "COMMIT ignored", throws
40000. This covers COMMIT, COMMIT WORK and END sent as SQL text too. NPS
answers a COMMIT of a failed transaction with the tag COMMIT and the notice,
so the notice path ran live on NPS 7.2 and NPS 11.2 (13 of 13 checks). A fake
server proves the ROLLBACK-tag path and the lost connection, because a live
run cannot safely cut the link in the middle of a COMMIT.

- *A good load threw an error.* With `localDataDir` set, the server sends its
  load log to a path outside that folder. The driver refused the log after the
  load had committed, so the call threw and a retry loaded the rows twice. A
  log file outside the folder no longer fails a committed load.

- *Timeout errors.* On NPS 11.2 a query timeout or `cancel()` throws
  `SQLTimeoutException` with SQLSTATE 57014, not "Transaction rolled back by
  client".

- *Usage errors had no SQLSTATE.* A call on a closed connection gave
  SQLSTATE null, and so did a call on a closed statement or result set, an
  invalid column or an unknown label, and a read with no current row. A
  connection pool reads the state to decide whether to evict a connection, so
  after a lost connection only the first call was classified. The states are
  now 08003 for a closed connection, 24000 for no current row or a closed
  result set, 07009 for a column or parameter index out of range, 42703 for
  an unknown column label, HY010 for a closed statement, 07001 for too few
  parameters and 22021 for a NUL byte in a parameter. The texts did not
  change. We checked the states live on both appliances.

- *A local-file error of an external table had no SQLSTATE, and a false
  suffix.* An unload to a directory that did not exist, a refused existing
  file or a path outside `localDataDir` gave SQLSTATE null. The text also
  ended with "statement 2 of the SQL text failed; the 1 statement(s) before
  it ran and are committed", for a text of one statement. Nothing had run, and
  nothing was committed. The error now has SQLSTATE HY000, and the suffix
  counts only statements that really ran.

- *`batchExternalTable` changed the SQLSTATE of a long value.* With the
  property on, a value that was too long for a CHAR or VARCHAR column gave
  SQLSTATE HY000. The default loop gives 22001. Code that branched on 22001
  broke when the property was turned on. The batch load now gives 22001 too.
  Numeric overflow stays HY000 on both paths.

### Reliability

**Cancel and timeouts that keep NPS 7.2 running.** `cancel()` and
`setQueryTimeout` send the NPS cancel request, wait until the server has
received it, and read the answer to the end within 10 s. The driver closes
the socket only if that fails, because a socket closed during a query makes
NPS 7.2 restart. A late cancel cannot reach the next statement. A cancel
that hits COMMIT rolls back and says that the outcome is not known. In the
live tests on both generations, NPS 7.2 stayed online.

**A failed local-file load keeps the session.** When a client file for an
external table cannot be opened, or fails to read, the driver sends the
server an error frame. Earlier builds sent the status, a message and the file
name. We measured on NPS 11.2 with a raw wire capture that the server reads
exactly 12 bytes after the status and treats the rest as a new command, so
it ended the session. The driver now sends a fixed 12-byte frame with no path
and no operating-system text, reads the server's answer to the end, and keeps
the connection. The error that the caller sees names the local reason, the
file and the server's text. A watchdog sends a cancel at 5 s and again at
10 s before it closes the socket, in the order that keeps NPS 7.2 safe. We
tested a missing file, a refused path, a read error after one 8 MiB block and a
failed load in a transaction on NPS 11.2, and a missing file on NPS 7.2. The
same session ran the next query. The watchdog against a server that never
ends the load is proven only against a fake server.

**TCP keepalive.** Keepalive is on by default with an idle time of 60 s, an
interval of 15 s and 4 probes (`tcpKeepAliveIdle`, `tcpKeepAliveInterval`,
`tcpKeepAliveCount`). `tcpKeepAlive=false` turns it off. The driver sets the
values through `jdk.net.ExtendedSocketOptions` where the JDK and the platform
allow it. Otherwise keepalive stays on with the operating-system values, and
the driver logs one warning. A bad value gives SQLSTATE HY024 before a socket
opens. We read the options back from the real socket on both appliances, with
and without TLS (42 checks). A real dead peer found by keepalive is not tested.

- *Login timeout.* `DriverManager.setLoginTimeout` bounds the connect to a
  dead host or a silent port.

- *Out of memory in a result.* An `OutOfMemoryError` while a result arrives
  cancels the query and reads the answer to the end before any close, which
  keeps NPS 7.2 running.

### Performance

**Batches.** `addBatch` and `executeBatch` run each statement in order and
return its update count. The first failure throws `BatchUpdateException`
with the counts of the statements before it. In auto-commit mode each
statement commits on its own; turn auto-commit off for all or nothing.
With the connection property `batchExternalTable=true`, a batch of a plain
`INSERT ... VALUES (?, ...)` loads all its rows through one external table.
On 10,000 rows in one transaction this took 0.22 s instead of 83.5 s on
NPS 11.2, and 0.24 s instead of 274.9 s on NPS 7.2. One bad row loads
nothing and throws `BatchUpdateException` with the server's reason. Every
value type that we proved equal to the plain loop on both appliances takes
this path; anything else falls back to the loop. The property is off by
default.

**Large results.** `setMaxRows(n)` limits the result on the server. For a
single SELECT with no LIMIT, the driver appends `LIMIT n`, and for any
statement it never stores rows beyond n. DBeaver sets 200 rows for each
editor query. On a table of about a billion rows, that query returns 200
rows in 166 ms with 5 MB of heap, where it ran out of memory before. A
getter on a value of another type throws `SQLDataException` (SQLSTATE 22018,
22003 or 22007). A stream that breaks mid-result closes the connection with
SQLSTATE 08006, so a tool never sees an internal error or a half-read
connection.

- *A result was held whole in memory.* A SELECT of 1,000,000 narrow rows ran
  out of memory at a heap of 64 MB, and `setFetchSize` was only a hint. A
  result set now reads its rows from the socket in batches of the fetch size,
  1000 rows by default. An error after some rows comes from `next()` after those
  rows, with its SQLSTATE. A close before the end reads the rest of the answer
  and drops it, and the socket never closes in the middle of an answer. This
  holds for `ResultSet.close`, `Statement.close` and `Connection.close`, with or
  without a transaction. Each drain has a limit for silence, the connection
  property `drainTimeout` (60 seconds by default). After it, the driver closes
  the socket, and `Connection.close` throws SQLSTATE 08006.
  `Statement.cancel()` and the query timeout still send a cancel. A second
  statement on the connection reads the open result into memory first.

### Setup and compatibility

**One jar, found automatically.** It is a pure-Java Type 4 driver: no JNI, no
ODBC and no dependencies. It registers itself through JDBC 4.0 service
discovery, so DBeaver, DataGrip, Spark, Flink, Trino and Spring Boot find it
with no `Class.forName` and no driver class typed into a dialog. The same jar
connects to NPS 7.2, which uses MD5 authentication, and to NPS 11.2, which uses
SHA-256, with no configuration flag.

**DBeaver set up in one command.** `java -jar smartwirejdbc.jar
--install-dbeaver`, or one setup script per platform for a machine with no
Java on its PATH, writes the DBeaver driver entry. That includes the class
name, the URL template, the jar path, and the setting nobody guesses: *Allow
Empty Password*, without which DBeaver never tries a Kerberos connection. It
configures the current user only. It refuses to run while DBeaver is open,
because DBeaver rewrites its configuration from memory on exit and would
silently discard the change. It writes the XML without a byte-order mark,
because one stray BOM makes DBeaver drop its entire driver configuration.

**The Kerberos plumbing comes with the installer.** Java cannot learn the
realm from the domain join the way Windows `klist` does, so a machine with no
`krb5.ini` gives the unhelpful error *"Unable to obtain Principal Name for
authentication"*. The rpm, deb, msi and pkg installers write that
configuration when it is missing. They take the realm from the machine's own
domain membership. On Windows they ask the domain-controller locator for a
KDC and check that it answers on TCP port 88 before they write it down. They
merge only missing keys into a file that already exists.

**Features.** Prepared statements with
injection-safe binding. External tables in both directions, with `.nzlog` and
`.nzbad` retrieval. TLS at `securityLevel` 2 and 3, including the old
self-signed appliance certificates. `DatabaseMetaData` browsing, and LATIN9
decoding for CHAR and VARCHAR. All of it is live-tested on both generations.

**Stored procedures.** `prepareCall("{? = call p(?, ?)}")` runs an NZPLSQL
procedure with NPS `CALL` and returns the procedure's RETURN value as
parameter 1. A REFTABLE procedure returns its rows as the result set.
`getProcedures` and `getProcedureColumns` read `_v_procedure` of the
database you name. NPS procedures have no OUT arguments, so
`registerOutParameter` on an argument throws.

**Scripts, notices and empty statements.** `execute()` of a script gives
every result set and update count in order, through `getMoreResults()` and
`getUpdateCount()`. NPS answers EXPLAIN, SHOW and GROOM with a notice, not
with rows. The driver gives each notice to the caller as an `SQLWarning`, so
the query plan reaches the caller. An empty or blank statement returns an
empty result, and the next statement gets its own answer.

- *The java.time and Calendar calls did not work.* `getObject(col, Class)`
  threw for every class, the `Calendar` forms of `getDate`, `getTime`,
  `getTimestamp`, `setDate`, `setTime` and `setTimestamp` threw, and
  `setObject` sent a `LocalDateTime` or an `Instant` as ISO text that the
  server refused. The driver now returns the `java.time` types, uses the zone
  of the `Calendar`, and sends an instant as a TIMESTAMP literal. A BC value
  now returns as a BC value, not as an error.

- *The Large methods threw a runtime exception.* The driver reports JDBC 4.2,
  but `executeLargeUpdate`, `executeLargeBatch` and `setLargeMaxRows` threw
  `UnsupportedOperationException`. A `catch (SQLException)` in Spring or in a
  pool did not catch it. The driver now implements them, and a value that is
  out of range throws `SQLException`.

- *The object contract had four gaps.* `isLast()` returned true for an empty
  result, a connection left its statements open, and a PreparedStatement ran
  other SQL text. The driver now follows the JDBC contract in each case, and it
  refuses a negative fetch size.

- *Tools saw no key on a table with a primary key.* `getIndexInfo` returned no
  rows, because NPS has no indexes. It now reads the primary key and the unique
  constraints, and the metadata calls that NPS cannot answer return empty
  result sets, not errors.

- *Escape syntax was not translated.* The driver sent `{fn}`, `{d}`, `{ts}`,
  `{oj}` and `{escape}` to NPS as typed, and NPS refused them. The driver now
  translates these escapes, and `nativeSQL` returns the translated text.

**The driver wrote to stdout and stderr.** This is a defect of
our own driver. A connect printed the lines `negotiated CP_VERSION` and
`auth=...` to stdout. The unverified-TLS warning, the Kerberos no-AP-REP
warning and the authentication trace went to stderr. An application that owns
its console, or a tool that reads stdout, got noise from the driver. All of
this output now goes to `java.util.logging`. The connect lines and the
Kerberos principal are at level FINE. The command-line tool keeps its console
output. The build also has the Maven Central metadata (licence, developer
and SCM data, module name) and a release profile that builds the sources jar
and the javadoc jar and signs them with GPG.

- *Pool and tool contract.* `isValid` now obeys its timeout, and
  `setNetworkTimeout` throws instead of doing nothing. Server errors carry an
  SQLSTATE, `NO_GENERATED_KEYS` no longer throws, and `setReadOnly`,
  `setCatalog` and `setSchema` reach the server.

- *Stream and LOB methods.* `getCharacterStream`, `getBinaryStream`,
  `getClob`, `getBlob`, `setCharacterStream`, `setBinaryStream` and
  `createClob` work. They threw `SQLFeatureNotSupportedException`.

- *`setNString`, `setNCharacterStream` and `setNClob`* bind as text. They
  threw.

- *Privileges.* `getTablePrivileges` reads the grants. An empty set made tools
  show "no grants".

- *Catalog metadata.* `getTables` and `getColumns` give REMARKS and
  COLUMN_DEF from the catalog. TYPE_NAME has no size, `getTypeInfo` is
  complete, `getTables` shows external tables, the metadata columns have
  their JDBC types, and the NULL sort order is right.

- *Result metadata.* `ResultSetMetaData` gives the table, schema and catalog,
  the writability and the nullability, and the same type names as
  `getColumns`. A literal or NULL column reports VARCHAR, not `Types.OTHER`
  with size 0, so Spark accepts the query.

- *URL parsing.* IPv6 hosts work, `%xx` values are decoded, and a bad port or
  a missing database gives a clear error, not a `NullPointerException`.

- *Holdability.* `setHoldability(HOLD_CURSORS_OVER_COMMIT)` now leaves an
  `SQLWarning`, and an invalid value gives SQLSTATE HY024.

- *Module path.* On the Java module path the keepalive warning names the
  cause, and `getParentLogger` returns the driver logger.

**What it does not do yet.** Scrollable cursors and updatable result sets.
Each missing method throws an exception that names it, so you never get a
silent wrong answer. `ResultSetMetaData.isNullable` still reports "unknown",
because the row description has no nullability flag.

## How we found them

The functional bugs came from running the drivers against real appliances on
both generations: external tables, parameters, character sets, Kerberos and
TLS. The security issues came from three source audits. Each finding was
reproduced in a sandbox or against a fake server, fixed, and given a test that
fails on the old code. The fixes are in public pull requests in the
[SmartWire repository](https://github.com/smart-associates/smartwire), and the
changelog of each fork lists every change with its issue number.

This article lists defects. The other half of the work, what we tested and where the tests and the live transcripts are, is in [What we tested](../what-we-tested.md).

Some of these defects are now IBM issues that have stayed open for years.
nzpyida has had no upstream commit since November 2023. If you run any of
these four libraries against a Netezza appliance in production, check your
version against this list.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
