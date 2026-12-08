# Live #282 and #253: COMMIT as SQL text on a real appliance. Short
# statements only; the test never closes a socket under a statement. It
# creates the table SW282_JL_T in the test database and drops it at the end.
#
# #282: the driver normally refuses the COMMIT of a failed transaction before
# the send. To get the server's real answer (the tag COMMIT and the notice
# "transaction is aborted, COMMIT ignored; now accepting queries"), the test
# hides the failure from the driver (tx_failed = false) and sends COMMIT.
# #253: the tag ROLLBACK and a lost link are proven offline only (NPS sends no
# ROLLBACK tag for a short query; a close under COMMIT is not safe on 7.2).
# Here the test proves that normal COMMIT texts still commit, with no false
# 40000.
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=SWTEST \
#     julia --project=. test/commit_282_253_e2e.jl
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
rows(c) = Set(r[1] for r in SmartWire.query(c, "SELECT a FROM SW282_JL_T").rows)

for h in hosts
    println("== ", h)
    open_conn() = SmartWire.connect(host=String(h), database=db, user=env("SMARTWIRE_TEST_USER"),
                                    password=env("SMARTWIRE_TEST_PASSWORD"))
    c = open_conn(); obs = open_conn()
    try
        SmartWire.query(c, "DROP TABLE SW282_JL_T IF EXISTS")
        SmartWire.query(c, "CREATE TABLE SW282_JL_T (a INT)")

        # #253 regression: COMMIT texts that commit give no false 40000.
        for (n, sql) in ((1, "COMMIT"), (2, "COMMIT WORK"), (3, "commit"),
                         (4, "COMMIT; /* a /* b */ */ ROLLBACK"))
            SmartWire.query(c, "BEGIN")
            SmartWire.execute(c, "INSERT INTO SW282_JL_T VALUES ($n)")
            e = err(() -> SmartWire.query(c, sql))
            check(e === nothing && !c.in_tx && string(n) in rows(obs),
                  "#253 '$sql' commits: $(e === nothing ? "ok" : emsg(e))")
        end
        SmartWire.query(c, "BEGIN")
        e = err(() -> SmartWire.query(c, "INSERT INTO SW282_JL_T VALUES (5); COMMIT"))
        check(e === nothing && !c.in_tx && "5" in rows(obs), "#253 'INSERT; COMMIT' commits: $(emsg(e))")

        # The known failed transaction: refused before the send, 40000.
        SmartWire.query(c, "BEGIN")
        SmartWire.execute(c, "INSERT INTO SW282_JL_T VALUES (6)")
        err(() -> SmartWire.query(c, "SELECT 1/0"))
        e = err(() -> SmartWire.query(c, "COMMIT"))
        check(e isa SmartWire.SmartWireError && occursin("40000", emsg(e)) && !("6" in rows(obs)),
              "known failed transaction: 40000, nothing committed: $(emsg(e))")

        # #282: the server's own "COMMIT ignored" answer.
        for (n, sql) in ((7, "COMMIT"), (8, "COMMIT WORK"), (9, "COMMIT; SELECT 5 AS a"))
            SmartWire.query(c, "BEGIN")
            SmartWire.execute(c, "INSERT INTO SW282_JL_T VALUES ($n)")
            e1 = err(() -> SmartWire.query(c, "SELECT 1/0"))
            check(e1 isa SmartWire.SmartWireError, "#282 ($sql) the failing statement throws")
            c.tx_failed = false               # hide the failure from the driver
            e = err(() -> SmartWire.query(c, sql))
            check(e isa SmartWire.SmartWireError && occursin("40000", emsg(e)) &&
                  occursin("COMMIT ignored", emsg(e)),
                  "#282 '$sql' answered 'COMMIT ignored': $(e === nothing ? "success" : emsg(e))")
            check(!c.in_tx && !c.tx_failed, "#282 '$sql': the transaction is over")
            check(!(string(n) in rows(obs)), "#282 '$sql': nothing committed")
            check(SmartWire.query(c, "SELECT 3 AS a").rows == [["3"]], "#282 '$sql': the session works")
        end
    finally
        try SmartWire.query(c, "DROP TABLE SW282_JL_T IF EXISTS") catch end
        SmartWire.close(c); SmartWire.close(obs)
    end
end

if failures == 0
    println("ok commit_282_253_e2e")
else
    println("$failures check(s) failed")
    exit(1)
end
