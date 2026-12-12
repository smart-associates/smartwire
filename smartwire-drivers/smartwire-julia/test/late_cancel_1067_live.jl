# Live check for #1067 and the query timeout of #986 (contract 7, 9.10.1).
# NPS 11 and later ONLY: the test runs no cancel and no timeout on NPS 7.2
# (it reads the version first and skips that host).
#  1. A query timeout cancels a running NZPLSQL loop: SQLSTATE 57014, the
#     connection stays usable. The same with the session setting.
#  2. A cancel for an answer that is complete in the client's buffers is
#     held and dropped at the end of the answer: no CancelRequest goes out,
#     and the open transaction commits.
#  3. A cancel that is sent after the complete answer (the 30 s bound, here
#     0.3 s): the server aborts the transaction and sends a late error. The
#     driver reads it, throws 57014, refuses the next statement, and a COMMIT
#     throws 40000. The inserted row is not in the table. The connection stays.
# Hosts: SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
# SMARTWIRE_TEST_DB (required). Objects: I1067_T, I1067_SPIN; dropped at the end.
# Run: julia --project=. test/late_cancel_1067_live.jl
include("../src/SmartWire.jl")
using .SmartWire
const SW = SmartWire
hosts = filter(!isempty, split(get(ENV, "SMARTWIRE_TEST_HOSTS", ""), ","))
isempty(hosts) && (println("set SMARTWIRE_TEST_HOSTS"); exit(2))
const DB = get(ENV, "SMARTWIRE_TEST_DB", "")
isempty(DB) && (println("set SMARTWIRE_TEST_DB"); exit(2))
fails = 0
function check(ok, what)
    global fails += ok ? 0 : 1
    println(ok ? "ok   " : "FAIL ", what); flush(stdout)
end
threw(f) = try f(); nothing catch e; e end
conn(h; kw...) = SW.connect(host=String(h), database=DB, user=ENV["SMARTWIRE_TEST_USER"],
                            password=ENV["SMARTWIRE_TEST_PASSWORD"]; kw...)
drop(c) = (try SW.query(c, "DROP TABLE I1067_T") catch end;
           try SW.query(c, "DROP PROCEDURE I1067_SPIN(INTEGER)") catch end)
const PROC = """
CREATE OR REPLACE PROCEDURE I1067_SPIN(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS
BEGIN_PROC
DECLARE
  n ALIAS FOR \$1;
  i INTEGER;
BEGIN
  i := 0;
  WHILE i < n LOOP
    i := i + 1;
  END LOOP;
  RETURN i;
END;
END_PROC
"""
const SPIN = "CALL I1067_SPIN(200000000)"
is42(c) = try SW.query(c, "SELECT 42").rows == [["42"]] catch; false end
count(c) = parse(Int, SW.query(c, "SELECT COUNT(*) FROM I1067_T").rows[1][1])
# A stream whose whole answer is received; the caller pauses after row 1.
function paused_stream(c)
    s = SW.stream(c, "SELECT N FROM I1067_T")
    iterate(s)
    sleep(1.0)
    s
end
rest(s) = (n = 1; for _ in s; n += 1; end; n)

for (hi, h) in enumerate(hosts)
    println("== host ", hi)
    c = conn(h)
    v = SW.query(c, "SELECT VERSION()").rows[1][1]
    m = match(r"Release (\d+)", v)
    if m === nothing || parse(Int, m.captures[1]) < 11
        println("   skipped: no cancel or timeout test on NPS before 11 (", v, ")")
        SW.close(c)
        continue
    end
    try
        drop(c)
        SW.query(c, PROC)
        SW.query(c, "CREATE TABLE I1067_T (N INTEGER) DISTRIBUTE ON RANDOM")
        for k in 1:5; SW.query(c, "INSERT INTO I1067_T VALUES ($k)"); end
        for _ in 1:10; SW.query(c, "INSERT INTO I1067_T SELECT N FROM I1067_T"); end
        total = count(c)
        check(total == 5120, "the table has $total rows")

        # ---- 1. The query timeout ------------------------------------------------------
        n0 = SW.CANCELS_SENT[]; t0 = time()
        e = threw(() -> SW.query(c, SPIN; timeout=1.5))
        check(e isa SW.SmartWireError && e.sqlstate == "57014" && occursin("query timeout of 1.5 s expired", e.msg),
              "a timeout of 1.5 s cancels the running CALL: $(e === nothing ? "no error" : e.msg)")
        check(SW.CANCELS_SENT[] == n0 + 1 && time() - t0 < 12, "one CancelRequest; the call ended in $(round(time() - t0; digits=1)) s")
        check(!c.closed && is42(c), "the connection stays usable after the timeout")
        c2 = conn(h; session=Dict("query_timeout" => 2, "client_application_name" => "I1067 julia"))
        check(SW.query_timeout(c2) == 2.0, "the session setting query_timeout gives the default")
        e = threw(() -> SW.query(c2, SPIN))
        check(e isa SW.SmartWireError && e.sqlstate == "57014" && is42(c2), "the default timeout cancels the CALL; the connection stays usable")
        check(SW.query(c2, "SELECT 42"; timeout=30).rows == [["42"]], "a statement that ends before its timeout is not cancelled")
        SW.close(c2)

        # ---- 2. A held cancel is dropped at the end of the answer ----------------------
        SW.query(c, "BEGIN")
        SW.query(c, "INSERT INTO I1067_T VALUES (-1)")
        s = paused_stream(c)
        n0 = SW.CANCELS_SENT[]
        check(SW.cancel(c) === true && c.held != 0, "cancel on a complete buffered answer is held")
        sleep(1.5)
        check(SW.CANCELS_SENT[] == n0, "no CancelRequest while the caller pauses")
        n = rest(s)
        check(n == total + 1 && SW.CANCELS_SENT[] == n0, "the stream gave all $n rows; no CancelRequest went out")
        check(c.in_tx && !c.tx_failed, "the transaction is healthy")
        SW.query(c, "COMMIT")
        check(count(c) == total + 1, "the COMMIT kept the inserted row")
        SW.query(c, "DELETE FROM I1067_T WHERE N = -1")

        # ---- 3. A cancel after the complete answer: the late error ---------------------
        SW.HOLD_MAX_SECONDS[] = 0.3
        SW.query(c, "BEGIN")
        SW.query(c, "INSERT INTO I1067_T VALUES (-2)")
        s = paused_stream(c)
        n0 = SW.CANCELS_SENT[]
        SW.cancel(c)
        sleep(1.5)
        check(SW.CANCELS_SENT[] == n0 + 1, "the wall-clock bound sent the held cancel after the complete answer")
        e = threw(() -> rest(s))
        check(e isa SW.SmartWireError && e.sqlstate == "57014" && occursin("aborted the open transaction", e.msg),
              "the late error is read: the stream throws 57014 ($(e === nothing ? "NO ERROR: the server sent no late 'E'" : e.msg))")
        check(!c.closed && c.in_tx && c.tx_failed, "the connection stays open; the transaction is failed")
        e = threw(() -> SW.query(c, "SELECT 42"))
        check(e isa SW.SmartWireError && occursin("25P02", e.msg), "the next statement is refused (25P02)")
        e = threw(() -> SW.query(c, "COMMIT"))
        check(e isa SW.SmartWireError && occursin("rolled back, not committed", e.msg) && occursin("40000", e.msg),
              "COMMIT throws 40000: $(e === nothing ? "no error" : e.msg)")
        check(!c.in_tx && is42(c), "the connection is in step: SELECT 42 gives 42")
        check(count(c) == total, "the row of the aborted transaction is not in the table")
        SW.HOLD_MAX_SECONDS[] = 30.0
    catch e
        global fails += 1
        println("FAIL unexpected error: ", sprint(showerror, e))
    finally
        c.closed && (c = conn(h))
        c.in_tx && (try SW.query(c, "ROLLBACK") catch end)
        drop(c)
        left = SW.query(c, "SELECT COUNT(*) FROM _V_OBJECT_DATA WHERE OBJNAME LIKE 'I1067%'").rows[1][1]
        check(left == "0", "the test objects are dropped ($left left)")
        SW.close(c)
    end
end
println(fails == 0 ? "all ok" : "$fails failure(s)")
exit(fails == 0 ? 0 : 1)
