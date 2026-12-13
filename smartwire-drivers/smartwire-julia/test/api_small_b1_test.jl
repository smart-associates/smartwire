# Test for the small API items of CATALOG-AND-LOAD.md section 6 (batch B1):
#  - SmartWire.transaction: refuses a nested block, an open or failed
#    transaction, and COMMIT or ROLLBACK in the SQL text of the block (also
#    after a "--" comment that ends at "\r", and inside no comment); a failed
#    ROLLBACK after an error is a warning and the error of the block goes on.
#  - connect(...; on_connect=f): checked before any I/O; runs after the login;
#    a failure closes the connection and the error goes to the caller; a
#    transaction left open is refused.
#  - SmartWire.status_message(c): the last command tag.
# Julia has no connection pool and no cursor object in this driver, so
# pool.stats(), cursor.callproc and cursor.rownumber have no place here.
# Run: julia --project=. test/api_small_b1_test.jl
include("../src/SmartWire.jl")
using .SmartWire
using Test
include("fake_nps_816.jl")
@async (sleep(240); println(stderr, "FAILED: watchdog"); exit(1))
const SW = SmartWire
threw(f) = try f(); nothing catch e; e end

const REFUSE_ROLLBACK = Ref(false)
f = fake_nps() do f, s, sql
    if sql == "ROLLBACK" && REFUSE_ROLLBACK[]
        write(s, vcat(errmsg("ERROR:  rollback refused by the test"), ready()))
    elseif sql in ("BEGIN", "COMMIT", "ROLLBACK")
        write(s, vcat(tagmsg(sql), ready()))
    elseif sql == "fail"
        write(s, vcat(errmsg("ERROR:  Relation does not exist"), ready()))
    elseif sql == "insert5"
        write(s, vcat(tagmsg("INSERT 0 5"), ready()))
    elseif sql == "select then fail"
        write(s, vcat(rowdesc("x"), datarow(1), tagmsg("SELECT"), errmsg("ERROR:  second failed"), ready()))
    elseif sql == "two"
        write(s, vcat(tagmsg("INSERT 0 2"), rowdesc("x"), datarow(1), tagmsg("SELECT 1"), ready()))
    else
        write(s, vcat(rowdesc("x"), datarow(1), tagmsg("SELECT 1"), ready()))
    end
    flush(s)
end
c = fake_conn(f)
user_seen() = filter(q -> !startswith(lowercase(q), "set "), f.seen)

# ---- transaction ------------------------------------------------------------------------
n0 = length(f.seen)
v = SW.transaction(c) do
    SW.query(c, "SELECT 1"); 42
end
check(v == 42 && f.seen[n0+1:end] == ["BEGIN", "SELECT 1", "COMMIT"] && !c.in_tx && !c.tx_block, "transaction commits and gives the value of the block")
n0 = length(f.seen)
e = threw(() -> SW.transaction(c) do
    SW.query(c, "SELECT 1"); error("boom")
end)
check(e isa ErrorException && f.seen[n0+1:end] == ["BEGIN", "SELECT 1", "ROLLBACK"] && !c.in_tx && !c.tx_block,
      "transaction rolls back on an exception and raises it again")
# Nested: refused before anything is sent; the outer block still commits.
n0 = length(f.seen)
inner = Ref{Any}(nothing)
SW.transaction(c) do
    inner[] = threw(() -> SW.transaction(() -> 1, c))
    SW.query(c, "SELECT 1")
end
check(inner[] isa SW.SmartWireError && startswith(inner[].msg, "nested SmartWire.transaction") && f.seen[n0+1:end] == ["BEGIN", "SELECT 1", "COMMIT"],
      "a nested transaction is refused, nothing is sent for it")
# A transaction that is open or failed before the block.
SW.query(c, "BEGIN")
n0 = length(f.seen)
e = threw(() -> SW.transaction(() -> 1, c))
check(e isa SW.SmartWireError && occursin("already open", e.msg) && length(f.seen) == n0 && !c.tx_block, "an open transaction is refused, nothing is sent")
try SW.query(c, "fail") catch end
check(c.in_tx && c.tx_failed, "the statement failed in the open transaction")
n0 = length(f.seen)
e = threw(() -> SW.transaction(() -> 1, c))
check(e isa SW.SmartWireError && occursin("already open", e.msg) && length(f.seen) == n0, "a failed transaction is refused, nothing is sent")
SW.query(c, "ROLLBACK")
check(!c.in_tx && !c.tx_failed, "ROLLBACK ends the failed transaction")
# COMMIT or ROLLBACK in the SQL text of the block.
for text in ("COMMIT", "rollback", "SELECT 1; COMMIT", "-- c\nCOMMIT", "--c\rCOMMIT", "/* a /* b */ */ ROLLBACK", "SELECT 1;ROLLBACK;")
    global n0 = length(f.seen)
    global e = threw(() -> SW.transaction(c) do
        SW.query(c, text)
    end)
    check(e isa SW.SmartWireError && occursin("COMMIT or ROLLBACK in the SQL text", e.msg) &&
          f.seen[n0+1:end] == ["BEGIN", "ROLLBACK"] && !c.in_tx && !c.tx_block,
          "COMMIT or ROLLBACK in the block text is refused and not sent ($(repr(text)))")
end
# The same words as data are not statements.
for text in ("SELECT 'COMMIT'", "/* COMMIT */ SELECT 1", "-- rollback\rSELECT 1", "SELECT \"rollback\"")
    global n0 = length(f.seen)
    SW.transaction(c) do
        SW.query(c, text)
    end
    check(f.seen[n0+1:end] == ["BEGIN", text, "COMMIT"], "the word in a literal or a comment is not refused ($(repr(text)))")
end
# After the block the flag is off, so a COMMIT is allowed again.
SW.query(c, "BEGIN"); SW.query(c, "COMMIT")
check(!c.in_tx, "after the block, COMMIT as SQL text works again")
# A failed statement that the block caught: COMMIT throws and nothing reads as committed.
n0 = length(f.seen)
e = threw(() -> SW.transaction(c) do
    try SW.query(c, "fail") catch end
end)
check(e isa SW.SmartWireError && occursin("rolled back, not committed", e.msg) && f.seen[n0+1:end] == ["BEGIN", "fail", "ROLLBACK"],
      "a failed statement in the block makes the end of the block throw")
# A failed ROLLBACK is a warning; the error of the block goes on.
REFUSE_ROLLBACK[] = true
logger = Test.TestLogger()
e = Base.CoreLogging.with_logger(logger) do
    threw(() -> SW.transaction(c) do
        error("first")
    end)
end
REFUSE_ROLLBACK[] = false
check(e isa ErrorException && e.msg == "first" && any(r -> r.level == Base.CoreLogging.Warn, logger.logs) && !c.tx_block,
      "a failed ROLLBACK after an error is a warning, and the error of the block goes on")
c.closed || SW.query(c, "ROLLBACK")

# ---- status_message ------------------------------------------------------------------------
check(SW.status_message(c) !== nothing, "status_message is set after a statement")
SW.query(c, "insert5")
check(SW.status_message(c) == "INSERT 0 5", "status_message gives the command tag ($(SW.status_message(c)))")
SW.query_multi(c, "two")
check(SW.status_message(c) == "SELECT 1", "status_message of a statement list is the tag of the last statement ($(SW.status_message(c)))")
threw(() -> SW.query(c, "fail"))
check(SW.status_message(c) === nothing, "when the first statement fails, status_message is nothing")
e = threw(() -> SW.query(c, "select then fail"))
check(e isa SW.SmartWireError && SW.status_message(c) == "SELECT", "a later failure keeps the tag of the last statement that completed ($(SW.status_message(c)))")
SW.stream(c, "SELECT 1") do s
    for _ in s end
end
check(SW.status_message(c) == "SELECT 1", "a stream gives its tag after the last row")

# ---- on_connect ------------------------------------------------------------------------------
# Checked before any I/O: a closed port gives no connection error.
e = threw(() -> SW.connect(host="127.0.0.1", port=1, database="D", user="u", password="p", on_connect=42))
check(e isa SW.SmartWireError && occursin("on_connect must be a function", e.msg) && occursin("no connection was opened", e.msg),
      "a wrong on_connect is refused before any I/O")
got = Ref{Any}(nothing)
c2 = fake_conn(f; on_connect=conn -> (got[] = conn; SW.query(conn, "SELECT 'set up'")))
check(got[] === c2 && "SELECT 'set up'" in f.seen && !c2.closed, "on_connect gets the connection and runs before connect returns")
SW.close(c2)
# A failure closes the connection and the error goes to the caller.
sleep(0.2); f.eof = false
captured = Ref{Any}(nothing)
e = threw(() -> fake_conn(f; on_connect=conn -> (captured[] = conn; error("setup failed"))))
for _ in 1:100
    f.eof && break
    sleep(0.05)
end
check(e isa ErrorException && e.msg == "setup failed" && captured[].closed && f.eof, "a failing on_connect closes the connection and raises the error")
# A transaction left open is refused, and the connection closes.
sleep(0.2); f.eof = false
captured[] = nothing
e = threw(() -> fake_conn(f; on_connect=conn -> (captured[] = conn; SW.query(conn, "BEGIN"))))
for _ in 1:100
    f.eof && break
    sleep(0.05)
end
check(e isa SW.SmartWireError && occursin("left a transaction open", e.msg) && captured[].closed && f.eof,
      "a transaction left open by on_connect is refused and the connection closes")
# A transaction that on_connect ended is fine.
c3 = fake_conn(f; on_connect=conn -> (SW.query(conn, "BEGIN"); SW.query(conn, "COMMIT")))
check(!c3.closed && !c3.in_tx, "on_connect may open and end a transaction")
SW.close(c3)
SW.close(c); close(f.srv)

if failures > 0
    println(stderr, "$failures failure(s)")
    exit(1)
end
println("all ok")
