# What we tested

A database driver is easy to demonstrate and hard to trust. This page says what we checked in the SmartWire drivers, how we checked it, and where the evidence is, so that you can judge the scope yourself and repeat any of it.

We test in three ways. Offline tests drive the real driver code against a fake server or in-memory streams, and CI runs them on each change. Live tests run against two appliances, NPS 7.2.1.11 and NPS 11.2.1.10, because the two generations differ in login, TLS and external-table syntax. CI gates check the things that are not driver code: the installers, the build outputs and the dependencies.

This page is the overview. The detail for the drivers most people start with is in four posts:

- [SmartWire Python](articles/smartwire-python-whats-improved.md#what-we-tested)
- [SmartWire JDBC](articles/smartwire-jdbc-whats-improved.md#what-we-tested)
- [SmartWire Go, SQLAlchemy and pyida](articles/smartwire-go-sqlalchemy-pyida-whats-improved.md#what-we-tested)
- [The expired appliance TLS certificate](articles/netezza-default-tls-certificate.md#what-we-tested)

The defects we found in IBM's open-source drivers on the way, each with its fix, are in [What we fixed in IBM's open-source Netezza drivers](articles/ibm-netezza-drivers-what-we-fixed.md).

## Security

**Login.** Each driver logs in with a password on both generations: NPS 7.2 uses MD5 and NPS 11.2 uses SHA-256, and no flag chooses between them. Kerberos logins ran live for the C, JDBC, .NET, PHP, Rust, Python, async Python, Julia and Ruby drivers, and the transcripts are in [`packaging/proof/transcripts`](../packaging/proof/transcripts) (`*-kerberos.log`, `kerberos-nps11.log`). Offline tests in the Python, async Python, C, JDBC and .NET drivers check that a Kerberos login fails unless the server proves its own identity. The JDBC driver's Windows single sign-on was run on a domain-joined machine with Credential Guard (`windows-sspi-sso.log`).

**TLS.** The Python, async Python, Go, C, JDBC, .NET, Ruby, Perl, Julia and Elixir drivers each have an offline test for the TLS 1.2 minimum. All of those except .NET also have one for the warning and the refusal when a session has no forward secrecy. A "no TLS" answer from the server when you asked for TLS must be an error, and that has its own tests. Certificate checks ran live on both generations, including the cases that must be refused. The [certificate article](articles/netezza-default-tls-certificate.md#what-we-tested) lists the drivers and the files.

**Values bound into SQL.** NPS takes parameters as text inside the statement, so the driver does the quoting. The Python, async Python, Go, C, .NET, JDBC, Ruby, Perl, Elixir and Node.js drivers and the pyida library have offline tests for it. The cases include quotes, placeholders inside comments and strings, and NUL bytes. The differential test below binds a value with a quote and a semicolon on live appliances.

**Files the server can name.** In an external-table load or unload, the appliance tells the client which local file to open. With a data directory set, a path outside it must be refused. This ran live on both generations for the C, .NET, Go, Julia, Perl, async Python, R, Ruby and Rust drivers (`*-exttab-containment.log`). Offline tests in the Python, JDBC and Go drivers add the harder cases: a symbolic link that points out of the directory, and a directory that is swapped during the check.

**A broken or hostile server.** The Python, async Python, JDBC, Go, C and .NET drivers have offline tests that feed them malformed frames, impossible lengths and oversized counts. The expected result is an error, not wrong rows and not a hang.

**Credentials.** The Python and Go drivers have tests that the log holds no password, salt or digest.

**Known vulnerabilities in dependencies.** A scheduled workflow, [`cve-sweep.yml`](../.github/workflows/cve-sweep.yml), scans the repository and the one container image we build with Grype. It fails on a High or Critical finding that has a fix. It runs each week and on each push to `main`. The workflow also tests itself: a known-vulnerable fixture must be refused, and the scan must still see a dependency that we know is there, so an empty scan cannot pass as a clean one. Dependabot watches eight package ecosystems.

## Stability, and the NPS 7.2 restart

NPS 7.2 has a behaviour that shaped much of our testing. If a client closes its socket while a query runs, the whole system restarts and is offline for about five minutes. A driver that handles a timeout by dropping the connection can take a warehouse down.

So every driver that has cancel or a timeout sends the real cancel request, reads the answer to its end, and only then closes. The Python, async Python, JDBC, Go, C, PHP, Ruby, Perl, Julia, Elixir, R and .NET drivers have offline tests for this, and the Rust driver has a live one. Ending a result early follows the same rule: the driver reads the rest and discards it. That was run live on both appliances for the JDBC, async Python, Ruby, Perl, C, PHP, Elixir, Julia, Rust, .NET and R drivers, and after each early finish the next query had to return the right answer on the same connection (issue #816).

We keep to the rule in our own tests too. Live tests on NPS 7.2 use small tables, and the million-row runs below ran on NPS 11.2 only.

**Transactions.** The appliance answers `COMMIT` with the word "COMMIT" even when it has rolled a failed transaction back. The Python, JDBC, Go, .NET and SQLAlchemy drivers have offline and live transaction tests, and the Python live test uses a second connection to see what the server really stored. The Ruby, Perl, Julia, Elixir and R drivers each have a test for the ignored commit.

## Memory and CPU

A driver that reads a whole result into memory before it returns the first row works in a demo and fails on a real table. We measured a read of 1,000,000 narrow rows on NPS 11.2 through each driver's streaming call. These are the recorded figures from issues #408 and #816.

| Driver | Peak during a 1,000,000 row read |
|---|---|
| Python | 3 MB added to the process (247 MB before the fix) |
| JDBC | 24 MB of heap, in a JVM limited to 64 MB |
| Go | 32 MB resident |
| SQLAlchemy (`stream_results=True`) | 47 MB resident |
| Async Python | 21 MB |
| C | 4 MB resident, with no growth |
| Rust | no growth |
| .NET | heap growth of 80 KiB at most |
| Ruby | 31.5 MB resident |
| Perl | 18.3 MB resident |
| PHP | 18.7 MB resident, with `memory_limit=128M` |
| R | 77 MB resident |

The Elixir and Julia processes did not grow during the same read. For JDBC this is also a build gate: `Stream816Test` reads 1,000,000 rows in a JVM started with `-Xmx64m`, and the build fails if it cannot.

On CPU, the defect to know about was in the Python driver we forked: its read loop used 100% of one core, with no end, after the server closed the connection during a statement. `closed_connection_test.py` runs the real loops on a closed socket and requires an error at once.

## Data types

`testing/differential` holds one corpus of edge values: 11 tables and 41 cases. It runs through the Python, JDBC and Go drivers on live appliances and compares each value with the SQL literal that created it, never with another driver's output. The types in it are BYTEINT, SMALLINT, INTEGER, BIGINT, NUMERIC (38,0), (38,10), (18,4) and (9,2), REAL, DOUBLE PRECISION, BOOLEAN, CHAR, VARCHAR, NCHAR, NVARCHAR, DATE, TIME, TIME WITH TIME ZONE, TIMESTAMP, INTERVAL and VARBINARY. The values include the integer limits, NULL, BC dates, text outside the Basic Multilingual Plane and all 256 byte values. The cases also bind parameters, run multi-statement text, and provoke errors (division by zero, overflow, a missing table), then check that the session still works.

The other drivers have their own typed-value tests rather than a runner in this corpus. ST_GEOMETRY is tested as bytes in the Python, async Python and JDBC drivers. The JSON types exist only on NPS 11.2 and are not in the corpus.

## Encodings

NPS sends CHAR and VARCHAR as single-byte text, LATIN9 on a standard database, and NCHAR and NVARCHAR as UTF-8. The Python, async Python, Go, .NET, Rust, Ruby, Perl, R, Julia and Elixir drivers decode CHAR and VARCHAR as LATIN9 by default, which is why `€`, `Š` and `ž` survive, and take a `char_varchar_encoding` option for a database that holds other bytes. Each has tests for the option. In the async Python, .NET, Ruby, Rust and Perl drivers, NCHAR or NVARCHAR bytes that are not valid UTF-8 raise an error with SQLSTATE 22021, and no replacement character slips through.

## Load and unload

External tables are how real volumes move in and out of Netezza, and the two generations spell the option differently, so the drivers' live tests load and unload on both. Beyond the path checks above, most drivers have tests for three failure cases: an unload must not replace a file that exists, a failed unload must remove the file it created, and a bad load file must give an error that leaves the session usable. The Arrow reader has tests for unload to Arrow and Parquet, and the Singer and Airbyte connectors for their bulk load paths.

## Catalog and metadata

For JDBC we tested the `DatabaseMetaData` calls that DBeaver and other tools use to draw the object tree, each on live appliances. The list is in the [JDBC post](articles/smartwire-jdbc-whats-improved.md#what-we-tested). `Escape400E2E` also runs every `{fn ...}` escape function that the driver lists in its metadata. For SQLAlchemy we tested reflection and Alembic migrations.

The catalog queries themselves are in one data file, [`catalog-queries.json`](../smartwire-drivers/catalog-queries.json): databases, schemas, tables, views, columns, distribution and organising columns, primary, unique and foreign keys, procedures, synonyms and sequences. A live script creates one of each object, runs each query on NPS 7.2 and NPS 11.2, rebuilds the DDL from the answers, and compares the catalog before and after (`testing/catalog_queries/catalog_queries_943_live.py`).

## Installers and builds

The installers for Linux (`.rpm`, `.deb`), Windows (`.msi`) and macOS (`.pkg`) are built on each platform. A CI job, `verify_installers.py`, opens each committed installer and compares its payload with the committed driver outputs and with `SHA256SUMS`. A check that cannot run counts as a failure.

Builds are reproducible where we ship a binary. CI rebuilds the JDBC jar from source and requires the committed jar to match, rebuilds the Python wheels and requires the shipped ones to match, and builds the Python packages a second time, from another folder, to confirm the bytes are the same. CI also imports the shipped wheels under Python 3.14.

## Run the tests yourself

The offline command for each driver is its step in [`.github/workflows/ci.yml`](../.github/workflows/ci.yml). Some examples:

```
# Python: each test file runs on its own
cd smartwire-drivers/smartwire-python && python test/transactions_146_test.py

# JDBC
cd smartwire-drivers/smartwire-jdbc && ./run-tests.sh

# Go
cd smartwire-drivers/smartwire-go/driver-src && go test ./...

# C
cd smartwire-drivers/smartwire-c && make all && make check
```

The live tests read the appliance from the environment, so no address is in the repository. Most live scripts read `SMARTWIRE_TEST_HOSTS` (one or more hosts, separated by commas), `SMARTWIRE_TEST_USER`, `SMARTWIRE_TEST_PASSWORD` and `SMARTWIRE_TEST_DB`, and the header of each script lists what it needs. For JDBC, `./run-tests.sh --live` runs the whole live set. Use a scratch database: the tests create their tables and drop them at the end. For the differential test, copy `testing/systems.example.json` as its README describes and run `python3 testing/differential/run.py`.

One warning before you point any test at NPS 7.2: do not interrupt a client in the middle of a query. Let it finish or cancel it properly.

---

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
