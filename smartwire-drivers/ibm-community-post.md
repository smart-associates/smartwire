# IBM® Netezza® community post — driver programme announcement (draft, 2026-07-23)

Post target: IBM Community portal (Netezza / Db2 Warehouse community).
Status: DRAFT — awaiting Adam's approval to post. This message asks IBM how
to contribute; it does not itself publish any code.

---

**Subject: Driver fixes for nzpy, nzgo and nzalchemy, plus new native Netezza drivers. How can we contribute?**

Hi all,

We are Smart Associates, a consultancy that has worked on IBM Netezza for two decades. Over the years we have fixed a number of driver-level issues our customers kept hitting, and built native connectivity for languages that never had it. Everything below was tested live against both a classic NPS 7.2 appliance and an NPS 11.2 (CP4D) system. We would like to contribute the fixes back and want to ask the right way to do that.

**nzpy** (github.com/IBM/nzpy). We maintain an internal build with these fixes:

- External tables fail outright on NPS 7.x: the backend accepts REMOTESOURCE only from a compiled-in list of client literals, and 'python' is not in the 7.x list. Our build detects the server generation once per connection and adapts the literal, so the same REMOTESOURCE 'python' SQL works on 7.x and 11.x, both unload and reload.
- Parameterised (qmark) queries fail on NPS 7.x: the driver's prepare/describe round-trip is refused by NPS below 11 for python clients. We skip it there; the client-side interpolated SQL is what executes anyway.
- Parameter escaping: values containing a single quote (O'Brien) produced broken SQL, which is also an injection vector. Quotes are now doubled; backslashes are left alone because NPS treats them as literal characters.
- CHAR/VARCHAR character corruption: Netezza stores these columns as LATIN9 (ISO 8859-15) but the driver decoded latin-1, silently corrupting the euro sign and Š, š, Ž, ž, Œ, œ, Ÿ on every read. The default decode is now LATIN9, verified with a multilingual test matrix on both generations.
- Packaging: the scramp==1.4.12 pin requires Python 3.10 or later, so on Python 3.9 pip silently backtracks to a years-old nzpy release. Relaxed to scramp>=1.4.5.
- getpass.getuser() crashes at import in containers running under an arbitrary UID with no passwd entry (common on OpenShift), and an abstime handling fix.

**nzgo** (github.com/abhishekjog/nzgo):

- Parameter substitution had no escaping at all: O'Brien broke the SQL, and a crafted value could break out of its string literal, a textbook injection vector. nil, bool and timestamp parameters errored with "unknown type of parameter". All fixed.
- Parameterised queries failed on NPS 7.x for the same prepare/describe reason as nzpy; fixed with a cached server-version probe.
- CHAR/VARCHAR came back as invalid UTF-8 (the same LATIN9 issue) in the tuple decoder; fixed with a dependency-free LATIN9 table.
- The driver panicked on every connection in containers with no passwd entry: two connect-time user.Current() results were dereferenced without a nil check. Guarded.
- Quoted identifiers were being lowercased.
- External tables on NPS 7.x: same REMOTESOURCE whitelist issue as nzpy, fixed the same way; unload and reload verified on both generations.

**nzalchemy** (github.com/IBM/nzalchemy):

- SQLAlchemy 2.0 compatibility: dialect registration ("Can't load plugin", issues #15 and #8), reflection crashes (raw SQL needs text(), dict-style bind parameters, inspector connection handling, has_table signature, which is issue #11), and the driver_connection deprecation. The full reflection matrix now passes on both NPS generations under SQLAlchemy 2.0 and 1.4.
- Issue #14: the import-time log file lock that prevents two processes using the dialect on one host.
- Issue #4: setup.py crashes installing from sdist because it reads a README outside the package.

**New drivers we have built.** The gap that started all this was JDBC: there is no driver a JVM tool can discover on its own, so we wrote a pure-Java Type 4 JDBC driver that implements the NPS wire protocol directly (handshake, MD5 and SHA-256 auth, result decoding, external tables, TLS) in a single small jar with no native libraries; DBeaver, DataGrip and Spark pick it up via JDBC 4.0 auto-discovery. Beyond that we have working, live-tested native drivers for Rust, C#/.NET, Perl (DBI/DBD), Ruby, Elixir, R and Julia, a small C client library with a PHP binding on top, an asyncio Python driver, an Apache Arrow/Polars/DuckDB integration, and Singer and Airbyte connectors, all verified against NPS 7.2 and 11.2.

**Our question.** What is the preferred route to contribute the nzpy and nzalchemy patches upstream: pull requests against the IBM repositories, or issues with patches attached? For nzgo we are happy to send pull requests to the community repository. And if there is interest in the wider driver set, we are open to contributing or co-maintaining those under whichever arrangement suits IBM and the community best.

Happy to share test evidence for any of the above.

Regards,
Adam Matusewicz
Smart Associates
info@smart-associates.biz

---

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
