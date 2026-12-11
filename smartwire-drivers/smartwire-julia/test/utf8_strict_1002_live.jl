# Live check for #1002: valid NVARCHAR and NCHAR data still reads unchanged
# after the strict UTF-8 check, in the table path (dbos) and in the text row
# path (a query with no FROM). Both servers refuse to store invalid UTF-8 in
# NVARCHAR, so test/utf8_strict_1002_test.jl proves the invalid-data path
# offline.
# Hosts: SMARTWIRE_TEST_HOSTS (comma list), user SMARTWIRE_TEST_USER, password
# SMARTWIRE_TEST_PASSWORD, database SMARTWIRE_TEST_DB (required). Makes only
# I1002_UTF8 and drops it. Small queries only (NPS 7.2).
# Run: julia --project=. test/utf8_strict_1002_live.jl
include("../src/SmartWire.jl")
using .SmartWire
hosts = filter(!isempty, split(get(ENV, "SMARTWIRE_TEST_HOSTS", ""), ","))
isempty(hosts) && (println("set SMARTWIRE_TEST_HOSTS"); exit(2))
const DB = get(ENV, "SMARTWIRE_TEST_DB", "")
isempty(DB) && (println("set SMARTWIRE_TEST_DB"); exit(2))
const VALS = ["€uro Š ž œ Ÿ", "café ż €"]
fails = 0
function check(ok, what)
    global fails += ok ? 0 : 1
    println(ok ? "ok   " : "FAIL ", what); flush(stdout)
end
conn(h) = SmartWire.connect(host=String(h), database=DB, user=ENV["SMARTWIRE_TEST_USER"],
                            password=ENV["SMARTWIRE_TEST_PASSWORD"])
drop(c) = try SmartWire.query(c, "DROP TABLE I1002_UTF8") catch end

for h in hosts
    println("== host ", findfirst(==(h), hosts))
    c = conn(h)
    try
        drop(c)
        SmartWire.query(c, "CREATE TABLE I1002_UTF8 (K INT, N NVARCHAR(20), C NCHAR(14))")
        for (k, v) in enumerate(VALS)
            SmartWire.query_params(c, "INSERT INTO I1002_UTF8 VALUES (?, ?, ?)", [k, v, v])
        end
        r = SmartWire.query(c, "SELECT N, C FROM I1002_UTF8 ORDER BY K")
        for (k, v) in enumerate(VALS)
            check(r.rows[k][1] == v, "table NVARCHAR = $(repr(r.rows[k][1]))")
            check(r.rows[k][2] == rpad(v, 14), "table NCHAR(14) = $(repr(r.rows[k][2]))")
        end
        for v in VALS
            r = SmartWire.query_params(c, "SELECT CAST(? AS NVARCHAR(20)) AS N", [v])
            check(r.rows == [[v]], "text row NVARCHAR = $(repr(r.rows))")
        end
        # An untyped literal in a table scan: NPS sends it in the database
        # character set (dbos type 18 or VARCHAR), decoded by the default
        # char_varchar_encoding (LATIN9).
        r = SmartWire.query(c, "SELECT 'café €' AS L FROM I1002_UTF8 WHERE K = 1")
        check(r.rows == [["café €"]], "table literal = $(repr(r.rows))")
        check(!c.in_tx && !c.tx_failed && !c.closed, "the connection is healthy")
        # NPS 11 and later (measured 2026-12-11): a JSON value keeps the bytes
        # of its literal. A literal whose characters all fit in the database
        # character set (LATIN9) is stored in LATIN9, so the stored JSON is
        # not UTF-8. The strict check must give 22021, never wrong text, and
        # the open transaction must stay usable (decode-error rule).
        v = SmartWire.query(c, "SELECT VERSION()").rows[1][1]
        m = match(r"Release (\d+)", v)
        if m !== nothing && parse(Int, m.captures[1]) >= 11
            SmartWire.query(c, "DROP TABLE I1002_UTF8")
            SmartWire.query(c, "CREATE TABLE I1002_UTF8 (K INT, J JSON)")
            SmartWire.query(c, "INSERT INTO I1002_UTF8 VALUES (1, '{\"a\":\"café €\"}')")
            SmartWire.query(c, "BEGIN")
            e = try SmartWire.query(c, "SELECT J FROM I1002_UTF8"); nothing catch x; x end
            check(e isa SmartWire.SmartWireError && e.sqlstate == "22021" &&
                  occursin("column 1 (J)", e.msg) && occursin("JSON", e.msg),
                  "JSON stored in LATIN9 gives 22021: $(e === nothing ? "no error" : e.msg)")
            check(c.in_tx && !c.tx_failed, "the transaction is not marked failed")
            r = SmartWire.query(c, "SELECT K FROM I1002_UTF8")
            check(r.rows == [["1"]], "the next statement in the transaction runs")
            SmartWire.query(c, "COMMIT")
            check(!c.in_tx && !c.closed, "COMMIT ends the transaction")
        end
    catch e
        global fails += 1
        println("FAIL unexpected error: ", sprint(showerror, e))
    finally
        c.closed && (c = conn(h))
        drop(c)
        r = SmartWire.query(c, "SELECT COUNT(*) FROM _V_TABLE WHERE TABLENAME = 'I1002_UTF8'")
        check(r.rows == [["0"]], "the table is dropped")
        SmartWire.close(c)
    end
end
println(fails == 0 ? "all ok" : "$fails failure(s)")
exit(fails == 0 ? 0 : 1)
