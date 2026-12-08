# Live #237: transaction state, empty SQL and multi-statement results on a
# real appliance. Short statements only (NPS 7.2 restarts when a client closes
# a socket under a running query; this test never does that). It creates the
# table SW237_JL_T and drops it at the end.
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=SWTEST \
#     julia --project=. test/tx_state_237_e2e.jl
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
count_rows(c) = SmartWire.query(c, "SELECT COUNT(*) FROM SW237_JL_T").rows[1][1]

for h in hosts
    println("== ", h)
    open_conn() = SmartWire.connect(host=String(h), database=db, user=env("SMARTWIRE_TEST_USER"),
                                    password=env("SMARTWIRE_TEST_PASSWORD"))
    c = open_conn(); c2 = open_conn()
    try
        SmartWire.query(c, "DROP TABLE SW237_JL_T IF EXISTS")
        SmartWire.query(c, "CREATE TABLE SW237_JL_T (a INT, b VARCHAR(5))")

        # 1. The issue's steps.
        SmartWire.query(c, "BEGIN")
        e = err(() -> SmartWire.query(c, "SELECT * FROM SW237_JL_NOSUCH"))
        check(e isa SmartWire.SmartWireError, "1 the failing SELECT throws: $(emsg(e))")
        e = err(() -> SmartWire.execute(c, "INSERT INTO SW237_JL_T VALUES (1,'a')"))
        check(e isa SmartWire.SmartWireError && occursin("25P02", emsg(e)), "1 INSERT in the failed transaction throws 25P02")
        e = err(() -> SmartWire.query(c, "SELECT 99 AS a"))
        check(e isa SmartWire.SmartWireError && occursin("25P02", emsg(e)), "1 SELECT in the failed transaction throws 25P02")
        e = err(() -> SmartWire.query(c, "COMMIT"))
        check(e isa SmartWire.SmartWireError && occursin("40000", emsg(e)), "1 COMMIT throws: $(emsg(e))")
        check(count_rows(c) == "0", "1 no row stored (same session)")
        check(count_rows(c2) == "0", "1 no row stored (second session)")
        check(SmartWire.query(c, "SELECT 7 AS a").rows == [["7"]], "1 the session works after the failed COMMIT")

        # 2. ROLLBACK ends a failed transaction; a good transaction commits.
        SmartWire.query(c, "BEGIN")
        err(() -> SmartWire.query(c, "SELECT 1/0"))
        SmartWire.query(c, "ROLLBACK")
        check(SmartWire.query(c, "SELECT 8 AS a").rows == [["8"]], "2 ROLLBACK ends the failed transaction")
        SmartWire.query(c, "BEGIN")
        check(SmartWire.execute(c, "INSERT INTO SW237_JL_T VALUES (2,'b')") == 1, "2 INSERT count 1")
        SmartWire.query(c, "COMMIT")
        check(count_rows(c2) == "1", "2 the committed row is visible to a second session")

        # 3. An error in a multi-statement string that opens a transaction.
        e = err(() -> SmartWire.query(c, "BEGIN; SELECT * FROM SW237_JL_NOSUCH; SELECT 5"))
        check(e isa SmartWire.SmartWireError, "3 the multi-statement error throws")
        e = err(() -> SmartWire.query(c, "SELECT 5 AS a"))
        check(e isa SmartWire.SmartWireError && occursin("25P02", emsg(e)), "3 the transaction BEGIN opened is failed")
        SmartWire.query(c, "ROLLBACK")

        # 4. Empty and blank SQL.
        for blank in ("", "   ")
            e = err(() -> SmartWire.query(c, blank))
            check(e isa SmartWire.SmartWireError && occursin("empty", emsg(e)), "4 blank SQL $(repr(blank)) throws")
        end
        check(SmartWire.query(c, "SELECT 1 AS a").rows == [["1"]], "4 SELECT 1 after blank SQL")
        check(SmartWire.query(c, "SELECT 2 AS a").rows == [["2"]], "4 SELECT 2 after blank SQL")
        r = SmartWire.query(c, ";")
        check(isempty(r.columns) && SmartWire.query(c, "SELECT 3 AS a").rows == [["3"]], "4 ';' alone keeps the stream in step")

        # 5. Multi-statement strings.
        r = SmartWire.query(c, "SELECT 1 AS a; SELECT 2 AS b")
        check(r.columns == [("B", r.columns[1][2])] && r.rows == [["2"]], "5 query gives the last row result: $(r.columns) $(r.rows)")
        rs = SmartWire.query_multi(c, "SELECT 1 AS a; SELECT 2 AS b")
        check(length(rs) == 2 && rs[1].columns[1][1] == "A" && rs[1].rows == [["1"]] &&
              rs[2].columns[1][1] == "B" && rs[2].rows == [["2"]], "5 query_multi gives one result per statement")
        e = err(() -> SmartWire.query_multi(c, "SELECT 1 AS a; SELECT 1/0; SELECT 3 AS c"))
        check(e isa SmartWire.SmartWireError && length(e.results) == 1 && e.results[1].rows == [["1"]],
              "5 an error in the middle throws and keeps the earlier result")
        r = SmartWire.query(c, "INSERT INTO SW237_JL_T VALUES (3,'c'); SELECT COUNT(*) FROM SW237_JL_T")
        check(r.rows == [["2"]] && r.update_count == 1, "5 INSERT; SELECT gives the row and the count")
    finally
        try SmartWire.query(c, "ROLLBACK") catch end
        try SmartWire.query(c, "DROP TABLE SW237_JL_T IF EXISTS") catch e; println("  cleanup: ", e) end
        SmartWire.close(c); SmartWire.close(c2)
    end
end

if failures == 0
    println("ok tx_state_237_e2e")
else
    println("$failures check(s) failed")
    exit(1)
end
