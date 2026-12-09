# Live #716: statement 3 of a text fails. The error names it, says that 2
# statements ran (2 rows) and says whether they are committed. A second
# session counts the rows. Short statements only (NPS 7.2 restarts when a
# client closes under a running query; this test never does that). It creates
# the table SW716_julia and drops it at the end.
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... [SMARTWIRE_TEST_DB=SWTEST] \
#     julia --project=. test/multistmt_counts_716_e2e.jl
include("../src/SmartWire.jl")
using .SmartWire

env(k) = get(ENV, k, "")
hosts = filter(!isempty, split(env("SMARTWIRE_TEST_HOSTS"), ","))
if isempty(hosts) || env("SMARTWIRE_TEST_USER") == "" || env("SMARTWIRE_TEST_PASSWORD") == ""
    println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD (and SMARTWIRE_TEST_DB)")
    exit(2)
end
db = env("SMARTWIRE_TEST_DB") == "" ? "SWTEST" : env("SMARTWIRE_TEST_DB")
failures = 0
function check(ok::Bool, what::String)
    global failures
    println(ok ? "  ok   " : "  FAIL ", what)
    ok || (failures += 1)
end
err(thunk) = try thunk(); nothing catch e; e end
emsg(e) = e isa SmartWire.SmartWireError ? e.msg : string(e)
sql = "insert into SW716_julia values ('a'); insert into SW716_julia values ('b'); " *
      "insert into SW716_julia values ('toolong'); insert into SW716_julia values ('d')"
for h in hosts
    println("== ", h)
    open_conn() = SmartWire.connect(host=String(h), database=db, user=env("SMARTWIRE_TEST_USER"),
                                    password=env("SMARTWIRE_TEST_PASSWORD"))
    a = open_conn(); b = open_conn()
    cnt() = SmartWire.query(b, "select count(*) from SW716_julia").rows[1][1]
    try
        SmartWire.query(a, "drop table SW716_julia if exists")
        SmartWire.query(a, "create table SW716_julia (s varchar(3))")
        for tx in (false, true)
            SmartWire.query(a, "truncate table SW716_julia")
            tx && SmartWire.query(a, "begin")
            e = err(() -> SmartWire.query_multi(a, sql))
            m = emsg(e)
            println("     ", m)
            check(e isa SmartWire.SmartWireError && length(e.results) == 2, "two results kept")
            check(occursin("statement 3 failed", m) && occursin("statements 1-2 ran (2 rows)", m), "names statement 3 and 2 rows")
            if tx
                check(occursin("not committed, the transaction is aborted", m) && cnt() == "0", "tx: not committed, 0 visible")
                SmartWire.query(a, "rollback")
            else
                check(occursin("are committed", m) && cnt() == "2", "autocommit: committed, 2 visible")
            end
        end
        # a text with COMMIT in it: plain error
        SmartWire.query(a, "truncate table SW716_julia")
        e = err(() -> SmartWire.query_multi(a, "insert into SW716_julia values ('a'); commit; insert into SW716_julia values ('toolong')"))
        check(e isa SmartWire.SmartWireError && !occursin("committed", emsg(e)) && !occursin("statement 3", emsg(e)), "COMMIT in text: plain error: $(emsg(e))")
        # first statement fails: plain error
        e = err(() -> SmartWire.query_multi(a, "insert into SW716_julia values ('toolong'); insert into SW716_julia values ('x')"))
        check(e isa SmartWire.SmartWireError && !occursin("statement", emsg(e)), "statement 1 fails: plain error")
    finally
        err(() -> SmartWire.query(a, "rollback"))
        err(() -> SmartWire.query(a, "drop table SW716_julia if exists"))
        SmartWire.close(a); SmartWire.close(b)
    end
end
if failures == 0
    println("ok multistmt_counts_716_e2e")
else
    println(stderr, "$failures check(s) failed")
    exit(1)
end
