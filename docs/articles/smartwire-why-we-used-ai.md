# Your Netezza driver may be lying to you

## Why we used AI to test thirteen drivers and five integrations on two appliance generations, and what it found in IBM's own code

---

Here is a defect we found in nzpy, IBM's open-source Python driver for Netezza. After the first commit on a connection, the driver never sent BEGIN again. Every later statement committed at once. `rollback()` ran, returned, and undid nothing.

No error. No warning. Your code looked correct, your tests passed, and the safety net you thought you had was not there. nzalchemy and nzpyida run on nzpy, so they had the same defect.

That is one entry in a long list. We want to explain how we found it, why we used AI to do the work, and why we think anyone who runs Netezza with open-source drivers should read the list.

## The job nobody can do by hand

SmartWire is a family of Netezza client drivers: Python (sync and async), Go, Rust, C, .NET, Ruby, Perl, PHP, Julia, Elixir, R and JDBC, plus integrations for SQLAlchemy, in-database analytics, Airbyte, Singer and Arrow. Thirteen drivers and five integrations in all.

Now multiply. Each driver has to handle every Netezza data type: integers of four sizes, NUMERIC at every scale, CHAR and VARCHAR in LATIN9, NCHAR and NVARCHAR in UTF-8, dates, times, time zones, intervals, binary. It has to handle parameters, transactions, multi-statement batches, external-table loads and unloads, cancel and timeout. It has to log in with a password or with Kerberos, in cleartext or over TLS at four security levels. And it has to do all of that on NPS 7.2 and on NPS 11.2, two generations that disagree on cipher suites, client types and option literals.

Write that out as a test matrix, one row per type, mode, login and server for each of eighteen drivers and integrations, and it runs off the page. A careful engineer works through a handful of those cells in a day. The arithmetic does not work.

Building the environment is a project of its own. You need both appliance generations, a Kerberos realm, Windows and macOS build machines, and a runner for each language that speaks the same test protocol. Then you need someone to read the IBM source line by line, looking for the places where a value can escape its quotes or a status message gets ignored.

So we used AI. Not to write marketing, and not to replace engineers. We used it to do the volume work that a team of our size could never staff: read every code path, write the test for every cell, run it on both appliances, and file the defect when the result is wrong. The engineers decide what gets fixed, review every change, and own the result.

## How it works

The work runs as a coordinator and a set of agents, each with one narrow job. A finder agent uses one driver the way an application developer would, against the lab appliances, and files a GitHub issue with evidence for each defect it hits. It fixes nothing. A fixer agent takes the approved issues for one driver and opens one pull request. A separate reviewer agent reads that pull request with one brief: find the reasons it will fail. A tester agent then runs the live proof.

Two rules keep this honest.

First, a fix is done only after it runs live on both appliance generations, NPS 7.2 and NPS 11.2. A unit test against a mock proves the code does what the author thought. Only the real server proves the author thought correctly. Where a live proof is still owed, the issue says so, and it stays labelled until the proof passes.

Second, the differential test. We keep one corpus of tables, rows and expected values, and the expected values come from the SQL literals, never from a driver run. The Python, JDBC and Go drivers read the same corpus on every appliance, and a comparator lines the answers up; for the other drivers we ran the same probe of every data type by hand and compared each answer with the server's own text. If two drivers return different values for the same NUMERIC column on NPS 7.2, one of them is wrong, and the matrix shows which. A defect that hides in one language has a hard time hiding from the others.

The pace this allows is the point. Between 7 and 10 December 2026, the project closed 314 GitHub issues and merged 362 pull requests (counted with `gh` on 10 December at about 09:00 UTC: `gh issue list --state closed --search "closed:>=2026-12-07"` and `gh pr list --state merged --search "merged:>=2026-12-07"`). Every one of them is public in the [SmartWire repository](https://github.com/smart-associates/smartwire).

## What we found in IBM's drivers

IBM publishes four Netezza client libraries as open source: nzpy (Python), nzgo (Go), nzalchemy (SQLAlchemy) and nzpyida (in-database analytics). We forked them because we needed them to work on both Netezza generations, and they did not.

We expected rough edges. We did not expect this.

| Driver | What happened | What it means for you |
|---|---|---|
| nzpy, nzalchemy, nzpyida | After the first commit, every statement committed at once and `rollback()` undid nothing | Your transactions were not transactions |
| nzpy, nzgo | After an error inside a transaction, NPS answers COMMIT with "COMMIT" and rolls back. Both drivers reported success | Lost work read as committed |
| nzgo | String parameters went into SQL with `fmt.Sprintf("'%s'", arg)` and no escaping. nzpy had the same defect | `O'Brien` broke the query; a crafted value ran as SQL |
| nzpyida | A filter on the value `nobody') OR ('1'='1` returned every row; an `id` passed to `train_test_split` dropped a table (live test, NPS 7.2) | An analyst's input could read or destroy data |
| nzgo | `sslmode=require` did not request TLS. The appliance answered "no TLS" and the session ran in cleartext | You asked for encryption and did not get it |
| nzpy | Never checked the server's host name on a TLS certificate | Any certificate from your CA, for any host, was accepted |
| nzgo | Wrote the password in cleartext at DEBUG level, and every SQL statement to a file at the default level | Credentials and queries on disk |
| nzpy, nzgo | Decoded Netezza's LATIN9 text as LATIN1 (nzpy) or not at all (nzgo) | `€`, `Š`, `ž`, `œ` and `Ÿ` came back wrong on every read |
| nzgo | Timestamp fractions below 0.1 s were printed with the wrong width, so `12:00:00.000123` became `.123000` | Times silently a thousand times too large |
| nzpy | `executemany` sent one statement and one COMMIT for each row under autocommit, and a failure at row 3 left rows 1 and 2 committed | 1000 rows took 52.7 s on NPS 11.2 before the fix and 13.1 s after, and a failed batch is now all or nothing |
| nzgo | A server error came back as a plain `errors.New(text)`, so the `Code` field of its own error type was never set | Your code had to parse English text to tell a missing table from a unique violation |
| nzalchemy | The dialect knew NPS has no index, but sent `CREATE INDEX` anyway; `String` and `Unicode` with no length crashed or went to NPS without a size | Pandas `to_sql` with its default settings, and any model with `index=True`, could not create its table |
| nzpy, nzgo | No working query cancel. nzgo threw away the cancel key; nzpy never kept it | On NPS 7.2, closing a socket mid-query made the whole appliance restart, about five minutes offline |

Look at the last row again. A Python client that hit its timeout had one way out: close the connection. On NPS 7.2 we saw in the appliance logs that a client which closes its socket during a query makes the backend abort, and the system restarts. A timeout in one application took the warehouse offline for everyone. Both drivers now send a real cancel request, wait for the server to answer, and close only if that fails.

Some defects were simpler and almost as bad. Parameterised queries failed outright on NPS 7 from Python and Go, because the drivers asked the server to describe a statement in a form NPS 7 refuses. External-table loads failed on NPS 7 because the drivers sent a client name that only NPS 11 knows. Python sessions could not be killed by an administrator on NPS 7 at all: the appliance did not recognise the client type, so `DROP SESSION` refused it. And IBM's nzgo master branch, as published, does not build.

We checked the nzgo defects against every IBM release tag from v11.0.0 to v12.0.12. Unless our technical write-up says otherwise, each one is present in all of them. nzpyida has had no upstream commit since November 2023.

## Then we looked at our own drivers

IBM's code was the first target. Ours was the second, and the sweeps on 9 December were aimed at it. A driver that reads a column correctly in the test it was written for can still be wrong for a value nobody thought to try.

The first sweep was about silent wrong data. For each driver we took 178 values and compared what the driver returned with what `nzsql` showed for the same value, on both appliances. Python, Go, Rust, C, Ruby, Perl and PHP came back clean. The other drivers did not:

- Python async rounded a `REAL` read from a table to six digits, so 16777216 came back as 16777200, and a bind wrote the changed value (#788).
- .NET lost one trailing blank per emoji in an `NCHAR` (#789), and Julia padded an `NCHAR` with an emoji to the wrong width (#790).
- R lost the microseconds of a `TIMESTAMP` far from the year 2000, and `9999-12-31 23:59:59.999999` came back as the year 10000 (#791).
- JDBC returned `ST_GEOMETRY` as a String of raw bytes, and threw on a valid timestamp that falls inside a daylight-saving gap of the JVM's time zone (#792, #805).
- Elixir failed a whole query when a table held a `DOUBLE` or `REAL` Infinity, and named a protocol fault instead of the value (#793).

None of these raised an error that pointed at the cause. All of them are fixed and closed.

The second sweep covered bulk loads and the integrations. Loads and unloads of 100,000 rows came back byte for byte identical in Python, JDBC, Go and .NET. The integrations were less tidy. SQLAlchemy hid the server's error behind "the transaction was rolled back" when a pandas `to_sql` failed (#806), and could not create a column named `first`, `last`, `rows`, `range` or a few other words it forgot to quote (#807). The Arrow reader returned `VARBINARY` as a Python repr string (#808). A `VARBINARY` column stopped an Airbyte sync (#809) and ended a Singer tap with a raw traceback (#810).

The worst of that group was in the Singer tap (#811). An incremental run asked for rows with a key greater than the saved bookmark. A row written later with a key equal to the bookmark was never sent, in that run or any later one. With a date or timestamp key, two loads on one day are enough.

## Results that do not fit in memory

Eleven of our drivers read a whole `SELECT` result into memory before the application saw the first row. On a small table nobody notices. On a large one the JDBC driver ran out of memory at a 64 MB heap, and PHP failed at its default memory limit, on one million narrow rows (#816).

We decided to stream in all eleven, and to give each one a proper SQLSTATE on its errors while we were in the code (#817). The appliance does not send one, so each driver maps the server's text to a code with a shared rule table. Streaming means the driver reads a row from the socket when the application asks for it. Closing a result early must read and drop the rest, never close the socket in the middle of an answer, because on NPS 7.2 that restarts the appliance. Every such close now has a limit for silence, the `drainTimeout` property (60 seconds by default), and JDBC `Connection.close` follows the same rule (#828).

Here are the measurements, from the pull requests. Every one is a live run of about one million rows on NPS 11.2. We did not run them on NPS 7.2, so none of these numbers is a two-appliance result.

| Driver | Pull request | Before | After | Status on 10 December |
|---|---|---|---|---|
| Rust | #818 | peak memory +86 MB | +0 KiB | merged |
| .NET | #821 | heap growth 81,136 KiB | 32 KiB | merged |
| JDBC | #824 | OutOfMemoryError at -Xmx64m | 24 MB peak heap at -Xmx64m | merged |
| C | #819 | 347 MB peak | 4 MB | merged |
| PHP | #820 | fatal error, memory limit 128M | PHP peak 2 MB | merged |
| Ruby | #825 | 153.6 MB peak | 30.6 MB | merged |
| Python async | #826 | 136 MB peak | 21 MB | merged |
| Perl | #827 | 182 MB peak | 17.6 MB | merged |
| Elixir | #834 | `query` +138 MB | `stream` +0 MB | merged |
| Julia | #838 | `query` +263 MB | `stream` +0 MB | merged |

Ten of the eleven pull requests are merged, and the R pull request (#836) is still open. Issue #816 stays open until R merges and the live proofs pass. Go got the SQLSTATE half (#831, merged); a Go streaming change is not part of this list. The Elixir and Julia figures are the growth of the process memory, taken from the pull requests, so they are not comparable with the peak figures above. We are telling you because a streaming claim for a driver that has not shipped it would be exactly the kind of thing this article is about.

The .NET numbers show a second effect. Cancelling after 1,000 rows took 13,485 ms before, because the driver had read every row first. Afterwards it took 85 ms.

## How the method caught its own mistakes

The reviewer agents did not rubber-stamp our work. On the streaming pull requests they found a timeout design that several of them shared: the clock kept running while the application worked on a row, so a slow consumer lost rows to a timeout the server never caused. The .NET review found it first, and the fix went into C (the commit is in #819), Rust (#823) and JDBC, which now times each batch on its own (#824), with a test that fails without it.

In JDBC a review found that a cancel between batches was lost, the kind of fault that leaves a tool like DBeaver hanging on a large result. The fix ran live: a cancel between batches of a million rows gave the server's cancel error (57014) after 11,306 rows, and closing the result early took 3 ms. In C, a review found a path where a result that had been cut off looked complete. Now closing the connection with a stream open makes the stream fail, so the application never reads a short result as a whole one. Each fix came with a test that fails without it, and went in before the merge.

We also changed a rule after a live run. In Perl, NPS 7.2 refused connections for about 30 seconds after a cancel during an early close. We could not prove the cancel was the cause, so we took the safe choice: an early close now only reads and drops the rest, and a cancel stays only for an explicit cancel and for a timeout.

## Why wrong data is the worst kind of bug

A crash is easy. You see it, you file it, someone fixes it.

The defects above mostly do not crash. A rollback that does nothing returns normally. A COMMIT that silently rolled back says "COMMIT". A euro sign that comes back as a different character is still a valid string. A timestamp a thousand times too large is still a timestamp. These are the bugs that end up in a quarterly report, or a reconciliation that fails three weeks later, with nothing in any log to point at the cause.

They are also exactly the bugs that a small manual test plan misses. You find them by running every type, every mode and every server version, and comparing the answer against a value you know is right. That is the work AI made possible for us.

## What this means if you run Netezza

If your pipelines use nzpy, nzgo, nzalchemy or nzpyida against a Netezza appliance, check them against the list. Our full technical write-up, [What we fixed in IBM's open-source Netezza drivers](ibm-netezza-drivers-what-we-fixed.md), gives every defect with the file and line in the IBM source, so your own engineers can verify each claim rather than take our word for it.

Every fix has a regression test that fails on the old code. Every fix ran live on NPS 7.2 and NPS 11.2 before we called it done, with one exception we have said above: the streaming memory runs were on NPS 11.2 only, and the pull requests that carry them say what is still owed. The issues, the pull requests and the reviews are public.

We used AI because the alternative was not a slower, more careful version of the same testing. The alternative was not testing most of it at all, which is where these drivers had been for years.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
