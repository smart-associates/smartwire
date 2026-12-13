# Smart::Wire::Client + DBD::SmartWire - pure-Perl driver for IBM® Netezza®

Connect Perl to IBM Netezza (NPS) with no ODBC, no XS, no compiler: the NPS
wire protocol implemented in pure Perl over a socket, plus a thin DBI
adapter so existing DBI code works unchanged.

Verified live against classic **NPS 7.2** (MD5 auth) and current
**NPS 11.2** (SHA-256 auth) from the same code path.

## Install

There is no CPAN package and no `Makefile.PL`. Put the `lib` folder of this
driver on the Perl include path. The DBI adapter also needs the `DBI` module
from CPAN. The direct client needs no module.

```bash
perl -I /path/to/smartwire-drivers/smartwire-perl/lib your_script.pl
# or, for every Perl command in the shell:
export PERL5LIB=/path/to/smartwire-drivers/smartwire-perl/lib
```

## DBI (recommended)

```perl
use DBI;
my $dbh = DBI->connect('dbi:SmartWire:host=nps-host;database=DEVELOPMENT',
                       'admin', 'secret', { RaiseError => 1 });

my $sth = $dbh->prepare('SELECT id, name FROM customers WHERE name = ?');
$sth->execute("O'Brien");                    # injection-safe binding
while (my @row = $sth->fetchrow_array) { print "@row\n" }

my $n = $dbh->do('UPDATE customers SET active = false WHERE id = 42');
```

The DSN also accepts `ssl_verify` (`none` default, `ca`, `full`),
`ssl_root_cert`, `local_data_dir`, `require_forward_secrecy` and the four
`tcp_keepalive*` keys. These keys
and `security_level` can also come from the connect attributes with the `sw_`
prefix. An unknown DSN key fails the connect.

TCP keepalive (#257): NPS sends no signal when a connection dies, so the driver
turns on TCP keepalive by default. The first probe goes after 60 s idle, then
one every 15 s, and the connection counts as dead after 4 missed probes (about
2 minutes). The options are named as in the Python driver: `tcp_keepalive`
(`0` turns it off), `tcp_keepalive_idle`, `tcp_keepalive_interval` and
`tcp_keepalive_count`. They go to `Smart::Wire::Client->connect`, the DSN or the
`sw_` connect attributes. Linux and macOS set all three values. Windows: Perl
has no socket option for them, so only SO_KEEPALIVE is set, the Windows
default applies (2 h idle) and the driver warns.

Forward secrecy (#134): NPS 7.2 negotiates TLS 1.2 with RSA key exchange
(`AES256-SHA256`). A recorded session of that kind can be decrypted later with
the server's RSA key. The driver gives one `warn` per such connection. Set
`require_forward_secrecy=1` to refuse the session: the driver closes the
socket before any authentication byte and the connect fails with the protocol
and cipher. The key also needs a TLS session. With it, `security_level` 0 asks
for TLS as level 2 does, level 1 is refused before any network I/O, and a
server that declines TLS is refused before any authentication byte.
`Smart::Wire::Client->connect` takes the same option.

```perl
my $dbh = DBI->connect('dbi:SmartWire:host=nps-host;database=DEVELOPMENT;'
    . 'security_level=3;ssl_verify=full;ssl_root_cert=/etc/nz/ca.pem',
    'admin', 'secret', { RaiseError => 1, sw_local_data_dir => '/srv/nzdata' });
```

Cancel and timeout (#188): `$sth->cancel` (DBI) and `$client->cancel` ask
the server to stop the running statement, which then fails with
`Query was cancelled.`. Call them from an alarm handler that does not die.
The usual timeout, `local $SIG{ALRM} = sub { die "timeout\n" }; alarm N`,
also works: a die during a statement does not close the socket, because
NPS 7.2 restarts when a client closes mid-query. The driver sends the NPS
cancel request on a new connection (in plaintext, as NPS requires; it
carries only the session key), reads the answer to its end within 10 s,
rolls back a transaction that a cancelled `BEGIN` or `COMMIT` left open,
and then dies with the original error. Only if that fails does it close the
connection. If the statement has not ended after 5 s, the driver sends the
cancel request once more, because a first cancel can be lost. The cancel
request goes to the connected peer address, not to a new DNS lookup. The
driver has no other thread. `disconnect` from an alarm handler while a
statement runs sends the cancel request, and the connection closes when the
statement has ended.

No cancel after the complete answer (#1066): a cancel request that reaches
NPS after the end of the statement aborts an open transaction. So the
driver sends the request at once only when it waits for the server. When
bytes of the answer are already received, the driver holds the request and
reads these bytes first. This applies to `cancel`, to a `die` from an alarm
handler and to `disconnect`.

- The driver sends the held request when a read finds no byte for 5 ms,
  after 8 MiB or 1 s of reading with no end of the answer, or 30 s after
  the cancel moment.
- When the driver reads the end of the answer first, it sends nothing. The
  statement ends as normal, and the transaction stays usable. After a `die`
  the caller still gets its own error.
- `cancel` returns 1 when the request went out or is held.
- If a request still crosses the end of the answer inside a transaction,
  NPS 11.2 aborts the transaction and sends a late error. The driver waits
  0.5 s for it, marks the transaction failed and raises: SQLSTATE `57014`
  after `cancel`, or the caller's own error after a `die`. The connection
  stays open. The next statement fails with `25P02` until `rollback`, and
  `commit` fails with `40000`. A late error that comes later is read
  before the next statement, with a WARNING.
- A timeout or an interrupt that hits `COMMIT` before its answer gives an
  error with SQLSTATE `08007` (commit outcome unknown) in front of the
  caller's error text. A `COMMIT` that the server answers with `ROLLBACK`
  or with the notice `COMMIT ignored` during the drain gives `40000`.
- `$sth->cancel` acts only on the statement of that handle. While another
  handle of the connection streams a result, it does nothing and returns 0.
- Limit of Perl: a `die` from an alarm handler while the driver sends the
  file of a load (`load_rows`, `load_csv`, an external table) cannot end the
  upload cleanly. The `die` can stop a write in the middle of a data frame,
  and the driver cannot know which bytes went out, so an error frame could
  corrupt the stream. The driver cannot drain to `Z` there: it sends the
  cancel, closes the connection, and writes a WARNING ("interrupted where
  the stream position is not known"). The server rolls back the load. Open a
  new connection after such a timeout. A timeout during the answer of the
  load (after the upload) drains to `Z` and keeps the connection.
- Limit of Perl: the driver has no thread and no timer of its own, because
  the alarm belongs to the caller. So the driver checks the 30 s bound each
  time it runs: at each message that it reads, at each fetch, at `finish`,
  `disconnect` and `ping`, and at the next statement (which fails with
  "busy" while a stream is open). A program that pauses a streamed fetch
  for a long time after `cancel` can call `$client->check_held_cancel`. It
  sends a request that is held for 30 s or more, and returns 1 while a
  request is still held. While the program does not call the driver, a held
  request stays held.

Streamed results (#816): DBI `fetchrow_*` reads each row from the socket
when you ask for it, so memory stays flat for any row count (measured live:
1,000,000 one-column rows on NPS 11.2). This applies to a SQL text of ONE statement. A
text of more statements reads its whole answer first, as before.
`fetchall_*` and `selectall_*` still work and keep all rows in memory, as
they must. For a streamed SELECT, `execute` returns -1 (the row count is not
known yet). `$sth->rows` gives the rows fetched so far, and the full
count only after the last row. The native API has the
same form: `my $st = $client->query_stream($sql); while (my $row =
$st->next_row) { ... }`. `$client->query` still reads the whole answer.

- An early end (`$sth->finish`, the handle going out of scope, a `die` in
  the fetch loop) never closes the socket mid-answer, because NPS 7.2
  restarts when a client does that (#188). It also sends no cancel: it
  reads and discards the rest of the rows. In a live test, NPS 7.2
  restarted at an early end that sent a cancel to a backend that waited to
  send rows. So an
  early end of a big result takes the time to read its rest. Put a
  `LIMIT` in the SQL when you need only the first rows.
- If the server sends nothing for `drain_timeout` seconds during an early
  end, the driver closes the connection and `finish` fails. The error says
  that the server may still run the statement and rolls back an open
  transaction. It sends no cancel, also in this case. `drain_timeout` is a
  connection option: a DSN key (`drain_timeout=120`), a connect attribute
  (`sw_drain_timeout`) or a `Smart::Wire::Client->connect` option. The
  default is 60 s. The limit restarts at each message, so a slow server
  that sends rows with short gaps drains to the end, however long it takes. Only
  `$sth->cancel` (or `$client->cancel`) and the query timeout send a cancel.
- One connection carries one answer at a time. A second statement on the
  connection while a stream is open (also `commit`, `rollback` and `ping`)
  fails with "busy: a streamed result is open on this connection" and
  sends nothing. The stream stays open and usable. Fetch it to the end or
  call `$sth->finish` first, or run the second statement on a second
  connection. For `while (fetch) { $dbh->do(...) }` use a second `$dbh`.
  The driver never buffers the rest of a stream, so memory stays flat.
- A lost link during a fetch fails the fetch with the driver error, and
  the connection is closed. A `disconnect` while a stream is open ends the
  stream by the rules above, and the next fetch fails with "the connection
  was closed before the end of the stream".
- An alarm timeout around a fetch counts only that fetch: the time between
  your fetches is your own.

SQLSTATE (#817): NPS sends a server error as text only. The driver maps the
text to a SQLSTATE in `$h->state` and `$DBI::state` (for example 42P01 for
"relation does not exist"). The error text stays unchanged. The map is the
rows of the sync Python driver's `error-rules.json` (a byte copy is in
`Smart::Wire::ErrorRules`; a test checks it): the first active row in
`rule_order` whose text is in the error wins. With no match, DBI gives its
default S1000. This is a DBI limit: DBI reports S1000 for every error with
no state, so the driver cannot give undef there. The driver
maps only server error text, never its own error text.

The native API gives the same code. A server error from
`Smart::Wire::Client` is an object: `$@->sqlstate` is the code, or undef
when no rule matches. As a string, `$@` is the same text as before, so
`warn $@` and `$@ =~ /.../` still work.

Transactions (#237): the channel is auto-commit. Open a transaction with
`$dbh->do('BEGIN')`; `$dbh->commit` and `$dbh->rollback` then end it (with no
open transaction they warn "commit ineffective with AutoCommit enabled", as
DBI drivers do, and return true). NPS reports no
transaction status, so the driver keeps it from the statements. After an
error in a transaction the server ignores every later statement. The driver
then refuses each statement except `ROLLBACK` before it is sent ("the
transaction is aborted ... (SQLSTATE 25P02)"). A `COMMIT` of a failed
transaction is sent as `ROLLBACK` and fails with "the transaction was rolled
back, not committed ... (SQLSTATE 40000)". `$client->transaction_status`
gives `idle`, `active` or `failed`. An empty or blank SQL text fails before
anything is sent.

The outcome of a COMMIT (#256, #282), for `$dbh->commit` and for `COMMIT`
in SQL text (also later in a multi-statement text):
- The server rolled back: SQLSTATE 40000, "the transaction was rolled back,
  not committed". NPS answers the COMMIT of a transaction that it aborted
  with the tag `COMMIT` and the notice "transaction is aborted, COMMIT
  ignored". The driver reads that notice. It also reads the tag `ROLLBACK`.
- The connection failed before the answer: SQLSTATE 08007, "commit outcome
  unknown". The transaction can be committed or rolled back. The driver
  closes the connection and sends nothing more.
- DBI puts the SQLSTATE in `$dbh->state`.

## Direct client

```perl
use Smart::Wire::Client;
my $c = Smart::Wire::Client->connect(host => 'nps-host',
    database => 'DEVELOPMENT', user => 'admin', password => 'secret');
my $res = $c->query('SELECT id, name FROM customers');
# $res->{columns} = [{name=>...,oid=>...},...]; $res->{rows} = [[...],...]

# A text with several statements: one result per statement, in order (#237).
my $all = $c->query_multi('SELECT 1 AS a; SELECT 2 AS b');
# $all->[0]{rows}[0][0] == 1; $all->[1]{rows}[0][0] == 2
```

`query` of a text with several statements gives only the last result that
has columns. DBI `execute` gives every result set (#984): the first set with
columns is current, and `$sth->more_results` moves to the next one:

```perl
my $sth = $dbh->prepare('SELECT 1 AS a; INSERT INTO t VALUES (1); SELECT 2 AS b, 3 AS c');
$sth->execute;
do {
    while (my $row = $sth->fetchrow_arrayref) { print "@$row\n" }
} while ($sth->more_results);
```

Before #984, DBI `execute` gave only the last set. `more_results` returns
false when no set follows, and the handle is then no longer active. A text
of one statement has one set. The row count of such a
text (`do`, `last_update_count`, DBI `do` and `rows`) is the TOTAL of its
INSERT, UPDATE and DELETE statements: `insert 3 rows; update 2 rows; select 1`
gives 5. A text with none of them keeps the count of the last statement
(#635). Before #635 `last_update_count` was the count of the last statement
that had one. Use `query_multi` to get
every result. The server stops at the first failed statement, and
`query_multi` then fails with "statement K of the text failed: ...". The
statements before it ran, and outside a transaction they are committed.

## Notices (#984)

The server sends a NOTICE for `RAISE NOTICE` in a procedure and for some
statements. The driver keeps the notices of each SQL text: at most the last
100, and at most 1 MiB in all (the oldest go first). The text has no
`NOTICE:` prefix.

```perl
$sth->execute;               # CALL my_procedure()
my $n = $sth->{sw_notices};  # the notices of this execute: ['step 1 done', ...]
my $m = $dbh->{sw_notices};  # the notices of the last statement of the connection
my $k = $c->notices;         # Smart::Wire::Client: the notices of the last text
```

## Column types (#984)

After `execute`, `$sth->{TYPE}` has the DBI SQL type of each column (for
example `SQL_INTEGER`, `SQL_NUMERIC`, `SQL_WVARCHAR`, `SQL_TYPE_TIMESTAMP`),
and `$sth->{PRECISION}` and `$sth->{SCALE}` have the declared size
(`NUMERIC(12,3)` gives 12 and 3, `VARCHAR(20)` gives 20). An unknown size is
`undef`. `$sth->{NULLABLE}` is 2 (not known), because the server does not
send it. `$dbh->type_info($sql_type)` gives the NPS type for a DBI type.

NPS adds a header to the size in its row descriptor: 12 on NPS 7.2, 16 on
NPS 11.2. The driver measures it at connect, in the same round trip as `SET
DateStyle` (a `VARCHAR(1)` probe), and never guesses it. When the probe
fails, the driver warns and the sizes from the declaration are `undef`.

## BOOLEAN, VARBINARY and ST_GEOMETRY with no FROM (#666)

A query with no FROM clause gives the same value as the table path: BOOLEAN
is `true` or `false`, VARBINARY and ST_GEOMETRY are a byte string of the raw
bytes. A VARBINARY or ST_GEOMETRY text that is not `X'<hex>'` dies. Before,
an ST_GEOMETRY value with no FROM came back as the text `X'<hex>'`.

## CHAR and VARCHAR encoding (#951)

NPS stores CHAR, VARCHAR and VARFIXEDCHAR in one byte per character. A table row carries these bytes unchanged. The connection option `char_varchar_encoding` tells the driver how to decode them. NCHAR and NVARCHAR are always UTF-8. JSON, JSONB and JSONPATH have their own rule: see [JSON encoding](#json-jsonb-and-jsonpath-encoding-1063).

| Value | Accepted spellings (case is ignored) | Use |
|---|---|---|
| `latin9` (default) | `latin9`, `latin-9`, `iso-8859-15` | The normal NPS database encoding. The byte `0xA4` is `€`. |
| `latin1` | `latin1`, `latin`, `iso-8859-1` | A database that holds ISO 8859-1 text. The byte `0xA4` is `¤`. |
| `utf8` | `utf8`, `utf-8` | A database where applications store raw UTF-8 bytes in CHAR and VARCHAR. |

```perl
my $dbh = DBI->connect('dbi:SmartWire:host=nps-host;database=DEVELOPMENT;'
    . 'char_varchar_encoding=utf8', 'admin', 'secret', { RaiseError => 1 });
my $c = Smart::Wire::Client->connect(host => 'nps-host', database => 'DEVELOPMENT',
    user => 'admin', password => 'secret', char_varchar_encoding => 'latin1');
```

- An unknown or empty value fails the connect before any network I/O. The driver never falls back to `latin9` in silence.
- Every value gives Perl character strings.
- Under `utf8`, bytes that are not valid UTF-8 fail the statement. The error names the column, the byte and its offset, and has SQLSTATE `22021` (`$dbh->state`, or `$@->sqlstate` from the client). The value never becomes NULL, an empty string or a replacement character. The driver reads the rest of the answer first and sends no cancel, so the connection stays usable. A streamed result gives the rows before the bad row, then the error.
- A query with no FROM (for example `SELECT 'abc'`) returns text in the session encoding, UTF-8. The option does not apply there.
- (#1001) NCHAR, NVARCHAR and every value of a text row (a query with no FROM), except JSON, JSONB and JSONPATH, must be valid UTF-8 in every mode. Invalid bytes fail the statement with SQLSTATE `22021`, and the error names the column, the byte and its offset. The driver reads the rest of the answer first and sends no cancel.
- A decode error (`22021`) does not mark a transaction failed: the next statement and `COMMIT` work. When the server also sends an error in the same answer, the server error wins and the transaction is failed. Rows that the caller never fetches (an early `finish`) never raise a decode error.

## JSON, JSONB and JSONPATH encoding (#1063)

NPS 11.2 has no fixed wire encoding for JSON, JSONB and JSONPATH values. Measured on NPS 11.2 in a LATIN9 database: when every character of a value exists in LATIN9, the server sends LATIN9 bytes (`é` is `e9`, `€` is `a4`). When one character does not exist in LATIN9, the server sends the UTF-8 bytes of the whole value. A table row and a row of a query with no FROM are the same. NPS 7.2 has no JSON types.

The connection option `json_encoding` selects the decode:

| Value | Accepted spellings (case is ignored) | Decode |
|---|---|---|
| `auto` (default) | `auto` | UTF-8. If the bytes are not valid UTF-8, LATIN9. It never raises `22021`. |
| `utf8` | `utf8`, `utf-8` | UTF-8 only. Invalid bytes fail the statement with SQLSTATE `22021`, under the same rules as `char_varchar_encoding=utf8`. |
| `latin9` | `latin9`, `latin-9`, `iso-8859-15` | LATIN9 only, for a site that stores only LATIN9 text. |

```perl
my $dbh = DBI->connect('dbi:SmartWire:host=nps-host;database=DEVELOPMENT;'
    . 'json_encoding=latin9', 'admin', 'secret', { RaiseError => 1 });
my $c = Smart::Wire::Client->connect(host => 'nps-host', database => 'DEVELOPMENT',
    user => 'admin', password => 'secret', json_encoding => 'utf8');
```

- An unknown or empty value fails the connect before any network I/O.
- Limit of the server: a LATIN9 value whose bytes are also valid UTF-8 reads as the UTF-8 text under `auto`. Example: the two characters `Ã©` have the bytes `c3 a9`, and `auto` reads them as `é`. The bytes cannot show this case. Use `json_encoding=latin9` when the database holds only LATIN9 text.

## Catalog and DDL (#1020)

`Smart::Wire::Catalog` lists the objects of a database and gives the DDL of
one object. Each catalog query and each DDL rule is a row of the file
`catalog-queries.json`, which the driver ships next to the module. The
driver reads the NPS version once for each connection and uses the first
active row whose version range holds it. The same file drives each
smartwire driver, so each driver gives the same answer.

```perl
use Smart::Wire::Catalog;
my $c = Smart::Wire::Client->connect(host => 'nps', database => 'DEV',
    user => 'admin', password => 'secret');

my $tables = Smart::Wire::Catalog::tables($c, schema_pattern => 'ADMIN', pattern => 'ORD%');
print "$_->{schema}.$_->{tablename} ($_->{objtype})\n" for @$tables;

my $cols = Smart::Wire::Catalog::columns($c, 'ORDERS', schema => 'ADMIN');
my $keys = Smart::Wire::Catalog::keys($c, 'ORDERS', schema => 'ADMIN');
print Smart::Wire::Catalog::ddl($c, 'table', 'ORDERS', schema => 'ADMIN'), "\n";
```

| Function | Options | Result |
|---|---|---|
| `databases($c)` | `pattern` | List of rows |
| `schemas($c)` | `pattern`, `database`, `include_system` | List of rows |
| `tables($c)` | `pattern`, `schema_pattern`, `objtype_pattern`, `database`, `include_system` | List of rows; `objtype` is `TABLE`, `EXTERNAL TABLE` or `TEMP TABLE` |
| `views($c)` | `pattern`, `schema_pattern`, `database`, `include_system` | List of rows |
| `procedures($c)` | `pattern`, `schema_pattern`, `database` | List of rows; `arguments` is the text that `ddl` needs |
| `synonyms($c)` | `pattern`, `schema_pattern`, `database` | List of rows |
| `sequences($c)` | `pattern`, `schema_pattern`, `database`, `include_system` | List of rows |
| `columns($c, $relation, schema => ..)` | `database` | The columns of a table or a view, in order |
| `keys($c, $table, schema => ..)` | `database` | A hash with the lists `primary_key`, `unique_keys`, `foreign_keys`, `referencing_keys` |
| `ddl($c, $kind, $name, schema => ..)` | `database`; `arguments` for a procedure | The DDL as one text |
| `ddl_statements($c, $kind, $name, schema => ..)` | as `ddl` | The DDL as a list of statements, in run order |
| `table_sizes($c)` | `pattern`, `schema_pattern`, `database`, `include_system` | List of rows with `allocated_bytes`, `used_bytes` and `skew`; `undef` means "no storage", never 0 |
| `sessions($c)` | `user_pattern`, `database_pattern` | The sessions. Without the ADMIN privilege: only your own |
| `running_queries($c)` | none | The queries that run now; an empty list is a valid answer |
| `query_history($c)` | `user_pattern`, `database_pattern` | The recent queries, newest first |
| `users($c)` | `pattern` | The users; without the ADMIN privilege, only your own |
| `groups($c)` | `pattern` | The groups that you may see |
| `group_members($c)` | `group_pattern`, `user_pattern` | `groupname` and `username` pairs |
| `functions($c)` | `pattern`, `schema_pattern`, `database`, `include_system` | One row for each signature of a user-defined function |
| `aggregates($c)` | `pattern`, `schema_pattern`, `database`, `include_system` | One row for each signature of a user-defined aggregate |
| `objects($c)` | `pattern`, `schema_pattern`, `objtype_pattern`, `database`, `include_system` | A search across all object types |
| `plain_views($c)` | `pattern`, `schema_pattern`, `database` | Plain views only (`objtype` `VIEW`) |
| `external_table($c, $relation, schema => ..)` | `database` | One row with `dataobject` and each option of the `USING` clause |
| `export_ddl($c, $schema)` | `database`, `objects` | The DDL of a whole schema as a list of statements, in run order |
| `query($c, $key, %params)` | the parameters of the row | The rows of one query of the file |

- A row is a hash. Its keys are the column names of the file, in lower case. SQL NULL is `undef`.
- A pattern is a `LIKE` pattern. `Smart::Wire::Catalog::escape_like($name)` puts a backslash before each `_`, `%` and backslash, so that the pattern matches only that name.
- **A name is read the way an SQL statement reads it.** A plain name folds to the `identifier_case` of the server (upper case on NPS 7.2 and NPS 11.2): `columns($c, 'orders', schema => 'admin')` finds `ORDERS` in `ADMIN`. A name in double quotes keeps its exact case: `'"MixedCase"'` finds `MixedCase`. Inside the quotes, `""` is one quote, and a single quote is a normal character (`'"O'Brien"'`). A name that starts with a double quote must end with one. This holds for `$relation`, `schema`, `database` and each `LIKE` pattern. The fold works on each character on its own and keeps a character that has no single-character form: `icx_straße` finds `ICX_STRAßE`, as NPS stores it. The rows of the section `identifier_folds` of `catalog-queries.json` hold the rule. The driver reads the `identifier_case` once for each connection, and a call with only quoted names reads nothing. An `identifier_case` that the file does not know is an error. `Smart::Wire::Catalog::fold_name($doc, $case, $name)`, `identifier_case($c)` and `fold_params($c, \%params)` are the public parts of the rule; the bulk load uses them too.
- `query($c, $key, ...)` does not fold: it takes a name as NPS stores it. A tool that lists objects and then asks for the DDL of each one must put each name in double quotes, for example `'"' . ($name =~ s/"/""/gr) . '"'`.
- `$kind` is `table`, `external_table`, `view`, `procedure`, `synonym` or `sequence`. The DDL of a sequence needs `database`.
- `include_system => 1` also lists the system objects.
- Each value goes to the server as a literal through the parameter code of the driver. Each name goes as a quoted identifier. The driver refuses a NUL character and an empty name.
- **Not found is an error.** `columns`, `keys`, `ddl` and `ddl_statements` raise a `Smart::Wire::Catalog::Error` with `->not_found` true and `->sqlstate` `42704` for an object that does not exist. They never give an empty answer for it. The list functions give an empty list when nothing matches.
- **A failed read is an error.** A server error (no permission, no such database) comes through as the `Smart::Wire::Client::Error` of the driver.
- The DDL of a table has the columns, `NOT NULL`, `DEFAULT`, the primary, unique and foreign keys, `DISTRIBUTE ON`, `ORGANIZE ON` and the comments. `ddl($c, 'external_table', $name, schema => ..)` gives `CREATE EXTERNAL TABLE` with the options of the `USING` clause. The driver refuses a fixed-length, compressed or cloud external table, an external table with an option that it cannot render, and a temporary table. The error holds the reason from the file.
- The text of a view is the text that NPS stores. NPS rewrites it at `CREATE VIEW`, so it can differ from the text that you wrote.

### Export the DDL of a schema

```perl
my $statements = Smart::Wire::Catalog::export_ddl($c, 'ADMIN');
my $tables_and_views = Smart::Wire::Catalog::export_ddl($c, 'ADMIN', database => 'DEV', objects => ['table', 'view']);
print "$_\n" for @$statements;
my $one = Smart::Wire::Catalog::external_table($c, 'EXT_ORDERS', schema => 'ADMIN')->[0]{dataobject};
```

- `export_ddl` exports six kinds, in this order: `sequence`, `table`, `external_table`, `view`, `procedure` and `synonym`. The order is a section of `catalog-queries.json`, not code. It does not export functions, aggregates, libraries or materialized views. A schema that holds them is not an error.
- The schema must exist, with the exact name as NPS stores it. No such schema (also a name in the wrong case) raises an error with `->not_found`. A schema with none of the six kinds gives an empty list.
- `objects` limits the kinds. The case does not matter. A plain string, an empty list, a value that is not text, and a kind that the export does not know are errors.
- A rule can refuse an object, for example a fixed-length external table. The error names the object. The call never skips an object and never gives a partial list.
- **Raw catalog text is checked (#944).** A column default, a view definition, a type text and a procedure body are text of the owner of the object. `ddl` and `export_ddl` refuse a fragment with a `;` outside a literal, a quoted name or a comment, a literal, quoted name or block comment that does not end, a `--` comment at the end of the text, a NUL character, or the word `END_PROC` in a procedure body. Only a view definition may end with one `;`. Block comments nest, as on NPS, and the driver counts the depth in every place that reads SQL text.
- **A NULL is an error.** A NULL in a `{field:literal}` or `{field:ident}` place of a DDL rule raises `DDL field 'x' is NULL and cannot be a literal`. It never gives an empty text.
- Tables and views come in creation order, so that a view that reads another view comes after it. A foreign key that `ALTER TABLE` added later can refer to a table with a higher `OBJID`: the export then fails when you run it.

### DBI

The standard DBI catalog methods use the same queries. They take names as NPS stores them, as DBI specifies, and do not fold: `table_info(undef, 'ADMIN', 'ORDERS')` is exact. The `sw_` driver methods below follow the name rule above.

```perl
my $sth = $dbh->table_info(undef, 'ADMIN', 'ORD%', 'TABLE,VIEW');
$sth = $dbh->column_info(undef, 'ADMIN', 'ORDERS', '%');
my @pk = $dbh->primary_key(undef, 'ADMIN', 'ORDERS');
$sth = $dbh->primary_key_info(undef, 'ADMIN', 'ORDERS');
$sth = $dbh->foreign_key_info(undef, 'ADMIN', 'CUSTOMERS', undef, 'ADMIN', 'ORDERS');
```

- `table_info` gives the types `TABLE`, `EXTERNAL TABLE`, `TEMP TABLE`, `VIEW`, `SYNONYM` and `SEQUENCE`. The schema and the table are `LIKE` patterns. The catalog argument is a database name.
- `column_info` takes patterns for the schema, the table and the column.
- `primary_key_info` and `foreign_key_info` take names, not patterns.
- As DBI specifies, these methods give a statement handle with no rows for an object that does not exist. A failed read is a DBI error.

The other functions are driver methods. Call them with `func`:

```perl
my $ddl  = $dbh->func('table', 'ORDERS', schema => 'ADMIN', 'sw_ddl');
my $list = $dbh->func('table', 'ORDERS', schema => 'ADMIN', 'sw_ddl_statements');
my $rows = $dbh->func(schema_pattern => 'ADMIN', 'sw_tables');
my $keys = $dbh->func('ORDERS', schema => 'ADMIN', 'sw_keys');
```

The methods are `sw_databases`, `sw_schemas`, `sw_tables`, `sw_views`, `sw_columns`, `sw_procedures`, `sw_synonyms`, `sw_sequences`, `sw_keys`, `sw_ddl`, `sw_ddl_statements`, `sw_catalog_query`, `sw_table_sizes`, `sw_sessions`, `sw_running_queries`, `sw_query_history`, `sw_users`, `sw_groups`, `sw_group_members`, `sw_functions`, `sw_aggregates`, `sw_objects`, `sw_plain_views`, `sw_external_table` and `sw_export_ddl`. They take the arguments of the function of the same name, with no connection argument. An error, also "not found" with the state `42704`, is a DBI error.

## Transactions, connection setup and the command tag

**A transaction block.** DBI has `begin_work`, `commit` and `rollback`, and no block. The driver adds one for each interface:

```perl
$c->transaction(sub { my ($c) = @_; $c->query('insert ...'); $c->query('update ...') });
$dbh->func(sub { my ($dbh) = @_; $dbh->do('insert ...'); $dbh->do('update ...') }, 'sw_transaction');
```

- The block commits when the code returns, and returns what the code returns.
- When the code dies, the driver rolls back and the same error goes on to the caller. A ROLLBACK that fails then is a warning, and the error of the code still goes on.
- A statement of the block failed and the code caught the error: the end of the block fails with "rolled back, not committed" (SQLSTATE 40000). The transaction is rolled back. For DBI the call returns undef with `$dbh->err` set, or dies with `RaiseError`.
- The block must start with no open transaction. NPS has no savepoints, so a nested block, and a block over an open or failed transaction, are errors and the code does not run.
- Inside the block, `COMMIT`, `ROLLBACK`, `END` and `ABORT` as SQL text fail, and for DBI also `commit`, `rollback` and a change of `AutoCommit`. Only the end of the block ends the transaction.

**`on_connect`.** `Smart::Wire::Client->connect(..., on_connect => sub { my ($c) = @_; $c->query("SET ...") })` runs the code after the login and before `connect` returns. A `die` closes the connection and goes to the caller. A transaction left open is an error. A value that is not code is refused before any I/O. DBI has the standard form for this: `DBI->connect($dsn, $user, $pass, { Callbacks => { connected => sub { ... } } })`, so DBD::SmartWire has no `sw_on_connect`.

**The command tag.** `$c->status_message` gives the tag of the last statement that completed in the last query (`INSERT 0 5`, `SELECT`), or undef. When the first statement fails there is no tag; when a later statement fails, the tag of the last statement that completed stays. For DBI, `$dbh->{sw_statusmessage}` is the tag of the last statement of the connection and `$sth->{sw_statusmessage}` the tag of the last `execute` of the handle. A streamed result gives its tag when the last row is read.

**The row number.** `$sth->{sw_rownumber}` is the 0-based index of the next row of the current result set, or undef when the statement gave no result set.

Not added, because DBI or the language already has them: `callproc` (use `$dbh->prepare('CALL name(?, ?)')` with placeholders) and `pool.stats()` (the driver has no pool; DBI has `connect_cached`).

## Bulk load (batch B2)

`Smart::Wire::Load` loads many rows with one statement. It writes the rows to a private temporary file and sends `INSERT INTO t SELECT * FROM EXTERNAL '<file>' ... USING (REMOTESOURCE 'odbc' ...)`. The driver serves the file from the client, so the load works on NPS 7.2 and NPS 11.2 with no file on the appliance.

Load rows from Perl:

```perl
use Smart::Wire::Load;
my $res = Smart::Wire::Load::load_rows($c, 'orders',
    [[1, 'Widget', 9.5], [2, "Caf\x{e9}", undef]],
    columns => ['id', 'name', 'price']);
printf "%d sent, %d inserted, %d rejected\n", $res->sent, $res->inserted, $res->rejected;
```

Load a CSV file with a header line:

```perl
my $res = Smart::Wire::Load::load_csv($c, 'orders', '/data/orders.csv', max_errors => 10);
for my $bad (@{ $res->bad_rows }) { printf "line %d, column %s: %s\n", @$bad{qw(line column reason)} }
```

`$c` is a `Smart::Wire::Client` connection or a DBI handle of DBD::SmartWire. With DBI you can also use `$dbh->func('orders', \@rows, columns => [...], 'sw_load_rows')` and `$dbh->func('orders', $path, 'sw_load_csv')`. These return the result, or undef with the DBI error set. The error object with its `bad_rows` is then in `$dbh->{sw_load_error}`.

Options:

| Option | Function | Default | Purpose |
|---|---|---|---|
| `columns` | both | the table columns; for a hash row, its sorted keys | The column names, in the order of the values. An item can be `[name, type]` to give the type of a new column. |
| `schema` | both | the current schema | The schema of the table. |
| `create` | both | `if_missing` | `if_missing` creates a missing table. `never` refuses a missing table. |
| `max_errors` | both | `0` | The number of bad rows that the server may leave out. `0` means that one bad row fails the load and nothing is loaded. |
| `header` | `load_csv` | `1` | The first line holds the column names. |
| `delimiter` | `load_csv` | `,` | The field delimiter: one character. |
| `quote` | `load_csv` | `"` | The quote character, or undef for no quotes. |

Rules:

- **Names.** A plain table, schema or column name folds to the `identifier_case` of the server, the same as in SQL and in `Smart::Wire::Catalog`. `'orders'` loads `ORDERS`. A name in double quotes keeps its case. The load refuses an empty quoted name, a plain name with a double quote, a quoted name with no end quote, and a plain name with a dot. Give the schema in `schema`, or quote the name. Two columns with the same name are refused before the file is written.
- **Counts.** `inserted` comes from the command tag of the INSERT. `rejected` is `sent - inserted`. `bad_rows` lists each bad row that the server logged: a hash with `row`, `line` (CSV only), `column`, `type` and `reason`.
- **Bad rows.** With more bad rows than `max_errors`, the load fails with `Smart::Wire::Load::BadRowsError`, and nothing is loaded. With fewer, the result counts and names them, and the driver writes a WARNING. A row is never left out in silence.
- **Transactions.** With no open transaction, the load runs `CREATE TABLE` (for a new table) and the INSERT in one transaction of its own. In an open transaction, in `transaction()`, or with DBI `AutoCommit` off, the load never commits. A table that the load created does not stay after a failed load.
- **New tables.** The column types come from the values (`type_rules` of `bulk-load.json`). Perl gives a kind through the value: a number with no string form is an integer or a float; a string is text; `JSON::PP::true` and `JSON::PP::false` are BOOLEAN; `Math::BigInt` is an integer and `Math::BigFloat` a decimal; `Time::Piece` and `DateTime` are a timestamp. For another kind give a hash: `{ type => 'date', value => '2024-01-02' }`. The kinds are `integer`, `float`, `decimal`, `boolean`, `date`, `time`, `timestamp`, `text` and `bytes` (`value_kinds` of `bulk-load.json`). A new table with no rows and a column of unknown type is an error.
- **A number used as a string.** Perl 5.36 and later keep how a value was made, so a number that was also used as a string (`"$n"`) still loads as a number. An older Perl cannot tell such an integer from a string that was used as a number, so it loads as text. On an older Perl, give `{ type => 'integer', value => $n }` or `0 + $n`. A string that was used as a number always loads as text. A value given with a kind (`{ type => 'float', value => '1,5' }`) is checked as text first, and a bad text is an error that names the row and the column.
- **Values.** The load writes NULL, the empty string, a backslash, the delimiter, CR and LF so that each reads back the same. A VARCHAR or CHAR column gets LATIN9, an NVARCHAR column UTF-8. A character that LATIN9 cannot hold fails the load before any statement. The error names the row and the column.
- **Files.** The temporary directory has mode 0700 and the file mode 0600. They are inside `local_data_dir` when it is set. The load deletes them in every case, and a failed delete is a WARNING. During the load, the driver sends only its own file and keeps the server's `.nzlog` in memory. A request for another file, an unload, or a log file outside the work directory fails the load. In an open transaction such a refusal also fails the transaction, so only a rollback can follow.
- **Same file.** The driver opens the file that the server asks for and compares its device and inode with the file that it wrote. On Windows the inode is the file index: Strawberry Perl 5.42 gives it (tested). A Perl that gives inode 0 cannot prove the same file, so the load fails there; the path compare alone is not enough.
- **Privacy.** Error texts and WARNING lines name the row, the line, the column and the column type, never a field value. The server reason can quote the field, so it is only in `bad_rows`.
- **Rules as data.** Every SQL text, USING option, type rule and CSV rule comes from `lib/Smart/Wire/bulk-load.json`, a copy of `smartwire-drivers/bulk-load.json`. A key that the driver does not know is an error.

## A failed unload (#862)

When an unload fails, the driver removes the file that it created in that
statement by an exclusive create. A retry with the same name then works.
The driver keeps the file in these cases:

- `unload_overwrite` is 1: the driver replaced the file; it did not create it.
- The target is a FIFO, or a log, bad or stats file.
- An earlier statement of the same SQL text wrote the file and ended
  without an error. Only the failed statement loses its file.
- The name no longer points at the file that the driver created. The driver
  gives a WARNING, and the error text says that the file was not removed.

Remaining race: core Perl has no `unlinkat`, so the driver cannot remove
the file relative to a directory handle. It compares the device and inode
of the name by `lstat` immediately before `unlink`. A process that swaps
the name between that `lstat` and the `unlink` can make the driver remove
the new file. Only a process with write access to the directory can do
this. Use a `local_data_dir` that only the driver user can write.

## Changes in this version

- **Behaviour change (#984): DBI `execute` of a text with several statements.** Before, the handle held only the LAST result set that had columns. Now the handle holds the FIRST set that has columns. Call `$sth->more_results` to move to the next set. Code that read the last set of such a text must call `more_results` until it returns false, or must send one statement for each `execute`. A text with one statement is not affected. `NAME`, `TYPE`, `PRECISION`, `SCALE` and `NUM_OF_FIELDS` follow the current set.
- **Behaviour change (#1066): no cancel after the complete answer.** `cancel`, a `die` from an alarm handler and `disconnect` hold the cancel request while bytes of the answer are already received. See "No cancel after the complete answer" above. `$sth->cancel` no longer cancels the stream of another handle.
- **Behaviour change (#1063): JSON, JSONB and JSONPATH decode.** A value with LATIN9 bytes now reads; before, it failed with `22021`. The option `json_encoding` forces one decode.
- **New (#1020): catalog API and DDL.** `Smart::Wire::Catalog` lists databases, schemas, tables, views, columns, keys, procedures, synonyms and sequences, and gives the DDL of an object. DBI has `table_info`, `column_info`, `primary_key_info` and `foreign_key_info`. See "Catalog and DDL" above.
- **New: catalog extension.** `Smart::Wire::Catalog` also has `table_sizes`, `sessions`, `running_queries`, `query_history`, `users`, `groups`, `group_members`, `functions`, `aggregates`, `objects`, `plain_views` and `external_table`. `ddl` now renders an external table. `export_ddl` gives the DDL of a whole schema. DBI has the matching `sw_*` methods. See "Export the DDL of a schema" above.
- **New: names (batch B1).** Every named catalog function (`databases` to `export_ddl`) reads a plain name and a plain `LIKE` pattern the way an SQL statement does: it folds to the `identifier_case` of the server. `export_ddl($c, 'admin')` exports `ADMIN`. A name in double quotes keeps its case. The DBI standard methods and `query()` do not fold. **Behaviour change:** a lower-case or mixed-case name that you passed as the stored name now folds. Put it in double quotes (`'"MixedCase"'`).
- **Fix (#944): raw catalog text in DDL.** A `;`, an open literal or comment, a trailing `--` comment, a NUL, or `END_PROC` in a procedure body now raises an error instead of giving DDL that runs a second statement. A NULL in a literal or identifier place of a DDL rule is an error. Block comments nest in every SQL scanner of the driver (`?` placeholders, `SET DATESTYLE`, the first keyword, the statement heads).
- **New: small API (batch B1).** `transaction` and `sw_transaction`, the `on_connect` option, `status_message`, `sw_statusmessage` and `sw_rownumber`. See "Transactions, connection setup and the command tag".
- **New: bulk load (batch B2).** `Smart::Wire::Load::load_rows` and `load_csv`, and the DBI methods `sw_load_rows` and `sw_load_csv`. See "Bulk load (batch B2)" above.
- **Fix (batch B2): a `--` comment ends at CR.** NPS ends a `--` comment at the first CR or LF. Every SQL scanner of the driver now does the same. Before, a value bound after `--x` and a CR could go into the text as SQL.
- **Fix (batch B2): the parser abort of a load.** When the bad rows of a load reach MAXERRORS, NPS sends a parser abort. The driver now reads the answer to its end, raises the server error and keeps the connection. Before, it cancelled and closed the connection. On NPS 7.2 a close in the middle of a statement can restart the appliance.
- **Fix (batch B2): `SET "DATESTYLE"`.** The refusal of `SET DATESTYLE` also reads a parameter name in double quotes, in any case.
- **Fix (batch B2): "busy: a streamed result is open".** A caller that read the last row of a stream and did not fetch past it got this error on the next statement. The driver now ends a stream whose complete answer is already received.
- **Fix (batch B2): connect on Windows.** With Strawberry Perl 5.42 every connect failed with `setsockopt tcp_keepalive_interval: Invalid argument`. The keepalive options now keep their place, and Windows keeps its keepalive default with one WARNING.
- **Fix (batch B2): white space around a catalog name.** The name fold removes white space at the start and the end of a name, before the quote check.
- **Faster row decode.** `SELECT *` over 1.5 million rows of 10 columns (NUMERIC, DOUBLE, DATE, TIMESTAMP, text) took 252 s before and takes 53 s now (median of 3 runs, with a per-row checksum in the test client); `SELECT id` took 21 s and takes 16 s. NUMERIC up to 18 digits no longer builds a `Math::BigInt` object, and the LATIN9 and UTF-8 text decode has fast paths for text with no special bytes. Values are unchanged.
- **Fix: external-table DDL.** A DDL text with a nested `{name:literal}` part no longer quotes the value twice.
- **ST_GEOMETRY with no FROM** now gives the raw bytes, as a table row does. Before, it gave the text `X'<hex>'`.
- **Session start (#1024).** The first statement after login is `SET CLIENT_VERSION = 'Release 12.0.5.0'`. NPS 11.2 then returns JSON, JSONB and JSONPATH columns as text. Before, `SELECT *` on such a table failed on NPS 11.2.

## API reference

There are two layers. `DBD::SmartWire` is the DBI driver (`lib/DBD/SmartWire.pm`). `Smart::Wire::Client` is the native client (`lib/Smart/Wire/Client.pm`) that the DBI driver uses. The behaviour of each area is in the [DBI](#dbi-recommended) and [Direct client](#direct-client) sections of this README. For Kerberos, see [Kerberos](#kerberos).

### Connection options

The DSN has the form `dbi:SmartWire:key=value;key=value`. Keys are case-insensitive. An unknown DSN key fails the connect. User and password are the second and third argument of `DBI->connect`. The same options go to `Smart::Wire::Client->connect(%opts)` by name.

Each key marked "attribute" can also be given in the DBI connect attribute hash with the prefix `sw_`, for example `{ sw_ssl_verify => 'ca' }`. A DSN value wins over an attribute.

| Key | Attribute | Type | Default | Meaning |
|---|---|---|---|---|
| `host` | no | string | none, required | Appliance host name. |
| `port` | no | integer | `5480` | TCP port, 1 to 65535. Anything else croaks before any I/O. |
| `database`, `db`, `dbname` | no | string | none | Database name. The three keys are aliases. |
| `security_level` | `sw_security_level` | `0` to `3` | `0` | `0` prefer unsecured, `1` only unsecured, `2` prefer TLS, `3` only TLS. |
| `ssl_verify` | `sw_ssl_verify` | `none`, `ca`, `full` | `none` | `none` encrypts and does not verify. `ca` validates the chain against `ssl_root_cert` or the system store. `full` adds a host name check. `ca` and `full` ask for TLS: level 0 becomes 2, and level 1 croaks. |
| `ssl_root_cert` | `sw_ssl_root_cert` | path | unset | PEM file with the appliance certificate or its CA. Setting it asks for TLS in the same way. |
| `local_data_dir` | `sw_local_data_dir` | path | unset (no limit) | The driver refuses an external-table path outside this directory. |
| `unload_overwrite` | `sw_unload_overwrite` | boolean | `0` | `1` lets an unload replace an existing client file. |
| `unload_timestamp` | `sw_unload_timestamp` | boolean | `0` | `1` writes `NAME.YYYYMMDD-HHMMSS` when the name is taken. Overwrite wins. |
| `require_forward_secrecy` | `sw_require_forward_secrecy` | boolean | off | Refuse a TLS session without forward secrecy, before any authentication byte. Accepts `1/0`, `true/false`, `yes/no`, `on/off`. Any other value is refused. |
| `tcp_keepalive` | `sw_tcp_keepalive` | boolean | on | `0` turns TCP keepalive off. An empty value is refused. |
| `tcp_keepalive_idle` | `sw_tcp_keepalive_idle` | integer | `60` | Idle seconds before the first probe. 1 to 32767. |
| `tcp_keepalive_interval` | `sw_tcp_keepalive_interval` | integer | `15` | Seconds between probes. 1 to 32767. |
| `tcp_keepalive_count` | `sw_tcp_keepalive_count` | integer | `4` | Unanswered probes before the OS drops the link. 1 to 127. |
| `drain_timeout` | `sw_drain_timeout` | seconds, above 0 | `60` | No-data limit while a stream ends early. |
| `char_varchar_encoding` | `sw_char_varchar_encoding` | `latin9`, `latin1`, `utf8` | `latin9` | Decode of CHAR, VARCHAR and VARFIXEDCHAR table columns. See [CHAR and VARCHAR encoding](#char-and-varchar-encoding-951). |
| `json_encoding` | `sw_json_encoding` | `auto`, `utf8`, `latin9` | `auto` | Decode of JSON, JSONB and JSONPATH values. See [JSON encoding](#json-jsonb-and-jsonpath-encoding-1063). |
| `kerberos` | `sw_kerberos` | boolean | off | Log in with the Kerberos ticket of the caller. Needs the Perl module GSSAPI. See [Kerberos](#kerberos). |
| `krb_host` | `sw_krb_host` | string | the `host` value | The host part of the service principal `netezza/<host>`, when `host` is an address. |

`Smart::Wire::Client->connect` also takes `on_connect`, a code reference that runs after the login (see [Transactions, connection setup and the command tag](#transactions-connection-setup-and-the-command-tag)). DBI has `Callbacks => { connected => ... }` for the same purpose.

`Smart::Wire::Client->connect` takes every key above as a hash key, and also `user` and `password`. `DBD::SmartWire` passes the DBI user name and password to them.

```perl
my $dbh = DBI->connect('dbi:SmartWire:host=nps-host;database=DEVELOPMENT;'
    . 'security_level=3;ssl_verify=ca;ssl_root_cert=/etc/nz/ca.pem',
    'admin', 'secret', { RaiseError => 1 });
```

### DBI driver methods

`DBI->connect` returns a database handle, or sets `$DBI::errstr`. `DBD::SmartWire->data_sources` returns `('dbi:SmartWire:')`. The driver implements these methods. Every other DBI method keeps the behaviour that DBI gives it.

| Method | Returns | Purpose |
|---|---|---|
| `$dbh->prepare($sql)` | statement handle | Prepare a statement. `?` placeholders in string literals, quoted identifiers and comments do not count. |
| `$dbh->do($sql, \%attr, @bind)` | rows affected | DBI default. For a text with several statements: the total of the INSERT, UPDATE and DELETE counts. |
| `$dbh->commit` / `$dbh->rollback` | true, or undef on error | End the open transaction. With no open transaction, `commit` warns `commit ineffective with AutoCommit enabled` and returns true. A closed connection is an error. |
| `$dbh->ping` | `1` or `0` | `SELECT 1`. In a failed transaction or with an open stream it sends nothing and reports whether the socket is open. |
| `$dbh->disconnect` | `1` | Close the connection. |
| `$dbh->{AutoCommit}` | `1` or `0` | Default `1`. Set `0` and the driver sends `BEGIN` before the first statement of each unit of work. `commit` or `rollback` ends it. |
| `$sth->bind_param($index, $value, $type)` | `1` | Bind a value. A numeric DBI type binds a bare number. Any other type binds quoted text. With no type, the Perl value decides. |
| `$sth->execute(@bind)` | rows affected, `'0E0'` for none, `-1` for a streamed `SELECT` | Run the statement. A one-statement text streams. A new `execute` ends the open stream first. |
| `$sth->execute_for_fetch($fetch, $status)` | tuples and rows | Also `execute_array`. It stops at the first failed set and names it in the error. |
| `$sth->fetchrow_arrayref` | array reference, or undef at the end | The base of every `fetch*` method. A streamed result reads each row from the socket. |
| `$sth->rows` | integer | Rows affected, or the rows of the result. For a stream, the rows fetched so far. |
| `$sth->finish` | `1` | End the statement. An open stream is read to its end and dropped. It sends no cancel. |
| `$sth->cancel` | `1`, `0` | Ask the server to stop the running statement. Call it from an alarm handler. The statement fails with `Query was cancelled.`. On Windows, Perl delivers an alarm only after a blocking read returns, so an alarm handler cannot stop a running statement there. |
| `$sth->{NAME}` | array reference | Column names after `execute`. |
| `$sth->{TYPE}`, `{PRECISION}`, `{SCALE}`, `{NULLABLE}` | array reference | DBI SQL type, declared size and scale (`undef` when not known), and 2 (not known) for each column. See [Column types](#column-types-984). |
| `$sth->more_results` | `1` or `''` | Move to the next result set of a text with several statements. |
| `$sth->{sw_notices}` / `$dbh->{sw_notices}` | array reference | The NOTICE texts of the last execute of the handle, or of the last statement of the connection. |
| `$dbh->func($table, \@rows, %opt, 'sw_load_rows')` / `$dbh->func($table, $path, %opt, 'sw_load_csv')` | `Smart::Wire::Load::Result`, or undef on error | Bulk load. See [Bulk load](#bulk-load-batch-b2). The error object is in `$dbh->{sw_load_error}`. |
| `$dbh->func($code, 'sw_transaction')` | what the code returns | Run the code in one transaction: commit at the end, rollback and the same error on a `die`. See [Transactions](#transactions-connection-setup-and-the-command-tag). |
| `$dbh->{sw_statusmessage}` / `$sth->{sw_statusmessage}` | text or `undef` | The command tag (`INSERT 0 5`) of the last statement of the connection, or of the last `execute` of the handle. |
| `$sth->{sw_rownumber}` | integer or `undef` | The 0-based index of the next row of the current result set. |
| `$dbh->type_info($sql_type)` | list of hashes | The NPS type for a DBI SQL type (DBI `type_info_all`). |

Errors: `$h->err`, `$h->errstr` and `$h->state`. The state is the SQLSTATE that the driver maps from the server text. DBI gives `S1000` when no rule matches. See the SQLSTATE paragraph of [DBI](#dbi-recommended).

```perl
my $sth = $dbh->prepare('SELECT id, name FROM customers WHERE name = ?');
$sth->execute("O'Brien");
while (my @row = $sth->fetchrow_array) { print "@row\n" }

$dbh->do('BEGIN');
$dbh->do('INSERT INTO t VALUES (1)');
$dbh->commit;
```

### Smart::Wire::Client methods

Create the client with `Smart::Wire::Client->connect(%opts)`. It croaks when the connect fails or an option is invalid. The package variable `$Smart::Wire::Client::VERSION` holds the version.

| Method | Returns | Purpose |
|---|---|---|
| `query($sql)` | `{ columns => [{name, oid, typmod}, ...], rows => [[...], ...], tag, update_count }`, or `undef` | Run SQL. For a text with several statements: the last result that has columns. `undef` when none has. A server error dies with a `Smart::Wire::Client::Error`. |
| `query_multi($sql)` | array reference, one result per statement | Every result, in order. A row-returning statement gives `{ columns, rows, tag, update_count }`. Any other gives `{ tag, update_count }`. When statement K fails: `statement K of the text failed: ...`. |
| `query_params($sql, @params)` | as `query()` | Run SQL with `?` placeholders. A `{ value => $v, type => 'text' }` or `type => 'number'` hash forces the binding. `undef` is SQL NULL. Croaks when the count of parameters differs from the count of placeholders. |
| `query_stream($sql)` | `Smart::Wire::Client::Stream` | Stream the rows of ONE statement with flat memory. Croaks for a text of more than one statement. |
| `do($sql)` | integer | Run DDL or DML. Returns the affected rows, `0` when the tag has none. |
| `last_update_count` | integer | Affected rows of the last call, `-1` when none. |
| `transaction($code)` | what the code returns | Run the code in one transaction: `BEGIN`, the code, `COMMIT`. A `die` rolls back and goes on. See the section "Transactions, connection setup and the command tag". |
| `status_message` | text or `undef` | The command tag of the last statement that completed in the last query, for example `INSERT 0 5`. |
| `transaction_status` | `'idle'`, `'active'` or `'failed'` | Transaction state, kept from command tags and errors. |
| `notices` | array reference | The NOTICE texts of the last SQL text, also of an open stream. |
| `typmod_header` | integer or `undef` | The size header of the row descriptor of this server (12 or 16), measured at connect. |
| `closed_in_transaction` | `1` or `0` | `1` when the connection closed while a transaction was open. The server rolled it back. |
| `cancel` | `1` or `0` | Ask the server to stop the running statement. `1` when the request went out or is held (#1066), `0` when no statement runs or the send failed. Call it from a signal handler. |
| `check_held_cancel` | `1` or `0` | Apply the 30 s bound of a held cancel request now. `1` while a request is still held. |
| `unload_overwrite([$on])` | `1` or `0` | Get or set the unload overwrite policy. |
| `unload_timestamp([$on])` | `1` or `0` | Get or set the unload timestamp option. |
| `disconnect` | `1` | Close the connection. While a statement runs, it sends the cancel request and the connection closes when the statement has ended. |

`Smart::Wire::Client::render_params($sql, @params)` is a plain function that gives the SQL text with the parameters bound. It does not send anything.

```perl
my $c = Smart::Wire::Client->connect(host => 'nps-host', database => 'DEVELOPMENT',
    user => 'admin', password => 'secret');
my $res = $c->query_params('SELECT id FROM customers WHERE name = ?', "O'Brien");
my $all = $c->query_multi('SELECT 1 AS a; SELECT 2 AS b');
my $st  = $c->query_stream('SELECT id FROM big_table');
while (my $row = $st->next_row) { print "$row->[0]\n" }
```

### Smart::Wire::Client::Stream

Returned by `query_stream`. One connection carries one answer at a time: while a stream is open, another statement on the connection fails with `busy: a streamed result is open on this connection`.

| Method | Returns | Purpose |
|---|---|---|
| `columns` | array reference of `{ name, oid }`, or `undef` | The columns. `undef` when the statement gives no rows. |
| `next_row` | array reference, or `undef` at the end | The next row. An `undef` value in the row is SQL NULL. A server error or a lost link dies. |
| `finish` | `1` | End the stream early. It reads and drops the rest and sends no cancel. Going out of scope does the same. |

### Smart::Wire::Client::Error

A server error from the client is an object. As a string, it is the unchanged error text. It is always true in boolean context.

| Method | Returns | Purpose |
|---|---|---|
| `sqlstate` | 5-character code, or `undef` | The SQLSTATE. A `(SQLSTATE xxxxx)` in the text wins. Otherwise the driver maps the server text with `Smart::Wire::ErrorRules`. `undef` when no rule matches. |
| `message` | string | The error text. |

```perl
eval { $c->query('SELECT * FROM no_such_table'); 1 }
    or warn $@->sqlstate // 'none', ' ', $@->message;   # 42P01 ...
```

## Feature matrix (all live-tested on NPS 7.2 and 11.2)

| Capability | Status |
|---|---|
| Connect + authenticate (MD5 / SHA-256, negotiated) | ✅ |
| Full type decoding incl. real-table scans (dbos tuples) | ✅ |
| Injection-safe `?` parameters | ✅ |
| Affected-row counts | ✅ |
| External tables (bulk load AND unload) + .nzlog/.nzbad | ✅ |
| TLS (`security_level` 2/3, incl. NPS 7 self-signed certs) | ✅ |
| Multilingual correctness (€, accented, CJK, quotes) | ✅ |
| Catalog lists and DDL of tables, views, procedures, synonyms and sequences (#1020) | ✅ |
| Catalog extension: sizes, sessions, users, groups, functions, aggregates, external-table DDL and whole-schema DDL export | ✅ |
| Kerberos authentication (`kerberos=1`, needs the Perl module GSSAPI) | ✅ see "Kerberos" below |

## Kerberos

The driver logs in with the Kerberos ticket of the caller (#984). Get a ticket with `kinit` first; the driver uses the ticket cache that `KRB5CCNAME` names, or the default cache.

```perl
my $dbh = DBI->connect('dbi:SmartWire:host=nps-host.example.com;database=DEVELOPMENT;kerberos=1',
    'adam', undef, { RaiseError => 1 });
my $c = Smart::Wire::Client->connect(host => 'nps-host.example.com',
    database => 'DEVELOPMENT', user => 'adam', kerberos => 1);
```

- The driver needs the Perl module `GSSAPI` for Kerberos only (RHEL: `dnf install perl-GSSAPI`; Debian and Ubuntu: `apt install libgssapi-perl`; or `GSSAPI` from CPAN). A password login still needs only core Perl. Without the module, a Kerberos connect fails with the install hint.
- The service principal is `netezza/<host>`. The host must be the appliance name in its keytab, not an IP address. When you connect to an address, give the name in `krb_host`.
- NPS asks this driver (client type ODBC) for the legacy `krb5_sendauth` exchange (authentication code 2). The server must prove its identity with its AP-REP: the GSS context must complete with mutual authentication, or the connect fails. The driver also has the GSS token exchange (code 7). NPS 7.2 and 11.2 end that exchange with no server token, so the driver refuses it there.
- With `kerberos`, the connect fails when the server answers with no Kerberos exchange or asks for a password. The driver never falls back to a password.
- Without `kerberos`, a server that asks for Kerberos gives the error "the server asks for Kerberos login for this user". NPS sends the same request for a user name that does not exist.
- The driver writes no ticket, token or key to a log or an error text.
- TLS (`security_level`) works with Kerberos in the same way as with a password.

External tables example (`REMOTESOURCE 'odbc'`):

```perl
$c->do("CREATE EXTERNAL TABLE '/data/out.dat' " .
       "USING (REMOTESOURCE 'odbc' DELIMITER '|') AS SELECT * FROM t");
```

A failed load of a local file (a missing file, an unreadable file, a refused
path) does not close the connection. The driver sends the server the fixed
12-byte EXTAB_ERROR frame, which holds no path and no error text. The statement
then dies with the local reason and the server text, for example
`external table load failed: cannot open /data/in.dat: No such file or
directory (file '/data/in.dat'); server: Transaction rolled back by client`.
The next statement runs on the same connection. If the server does not end the
failed load, the driver sends a cancel at half of `$Smart::Wire::Client::DRAIN_SECONDS`
(10 s) and another at the full deadline, then closes the connection.

CPAN publication coming soon. Until then: `use lib` this repo's `lib/`.

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. Part of our native-drivers programme.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
