# Test for #986: the query timeout of non-stream calls (contract
# docs/session-settings.md sections 7, 9.6, 9.9.3, 9.10).
#  - A statement that runs longer than the timeout gets a CancelRequest, and
#    the call throws SQLSTATE 57014; the connection stays usable.
#  - The timer of a run cancels only that run (run id).
#  - No cancel key: the statement fails before the send.
#  - A cancel that cannot be sent: the statement runs on, and a later error
#    is not reported as a timeout.
#  - A timeout on COMMIT: the driver sends ROLLBACK and says that the outcome
#    is not known.
# Run: julia --project=. test/query_timeout_986_test.jl
include("../src/SmartWire.jl")
using .SmartWire
include("fake_nps_816.jl")
@async (sleep(600); println(stderr, "FAILED: watchdog"); exit(1))
const SW = SmartWire
threw(f) = try f(); nothing catch e; e end
cancelled() = vcat(errmsg("ERROR:  Query was cancelled."), ready())
one_row() = vcat(rowdesc("x"), datarow(1), tagmsg("SELECT 1"), ready())

f = fake_nps(on_cancel = f -> send(f, cancelled())) do f, s, sql
    if sql in ("BEGIN", "ROLLBACK")
        write(s, vcat(tagmsg(sql), ready()))
    elseif sql == "slow" || sql == "COMMIT"
        # runs until a cancel arrives (on_cancel answers)
    elseif sql == "two parts"
        # The answer comes in two parts: the client starts a new read between them.
        @async (sleep(0.8); send(f, rowdesc("x")); sleep(1.2);
                send(f, vcat(datarow(1), tagmsg("SELECT 1"), ready())))
    elseif startswith(sql, "after ")
        # answers by itself after N seconds: "after 0.6 ok" or "after 0.6 cancelled"
        w = split(sql)
        @async (sleep(parse(Float64, w[2])); send(f, w[3] == "ok" ? one_row() : cancelled()))
    else
        write(s, one_row())
    end
    flush(s)
end
c = fake_conn(f)
ok1(c) = SW.query(c, "SELECT 1").rows == [["1"]]

# ---- 1. The timeout cancels the statement -----------------------------------------
check(SW.query_timeout(c) == 0.0, "the default is no limit")
n0 = f.cancels; t0 = time()
e = threw(() -> SW.query(c, "slow"; timeout=0.4))
check(e isa SW.SmartWireError && e.sqlstate == "57014" && occursin("the query timeout of 0.4 s expired", e.msg),
      "a slow statement throws the timeout error 57014 ($(repr(e)))")
check(f.cancels == n0 + 1 && time() - t0 > 0.3, "one CancelRequest went out after the timeout")
check(!c.closed && ok1(c), "the connection stays usable")
for (name, run) in (("query_multi", () -> SW.query_multi(c, "slow"; timeout=0.3)),
                    ("execute", () -> SW.execute(c, "slow"; timeout=0.3)),
                    ("query_params", () -> SW.query_params(c, "slow", Any[]; timeout=0.3)),
                    ("prepared", () -> SW.query(SW.prepare(c, "slow"); timeout=0.3)))
    local e = threw(run)
    check(e isa SW.SmartWireError && e.sqlstate == "57014" && ok1(c), "$name takes the timeout keyword")
end

# ---- 2. The default of the connection, and the per-call value ----------------------
SW.set_query_timeout!(c, 0.3)
e = threw(() -> SW.query(c, "slow"))
check(e isa SW.SmartWireError && e.sqlstate == "57014", "the default of the connection applies")
n0 = f.cancels
check(SW.query(c, "after 0.8 ok"; timeout=0).rows == [["1"]] && f.cancels == n0, "timeout=0 for one call means no limit")
check(SW.query(c, "after 0.1 ok"; timeout=5).rows == [["1"]], "a per-call value replaces the default")
e = threw(() -> SW.stream(c, "slow") do s; collect(s); end)
check(e isa SW.SmartWireError && e.sqlstate == "57014" && ok1(c), "a stream takes the default of the connection ($(repr(e)))")
SW.set_query_timeout!(c, 0)
for bad in (-1, NaN, Inf, true, "5")
    n = length(f.seen)
    local e = threw(() -> SW.query(c, "SELECT 1"; timeout=bad))
    check(e isa SW.SmartWireError && occursin("timeout must be", e.msg) && length(f.seen) == n, "timeout=$(repr(bad)) is refused; nothing is sent")
end

# ---- 3. The timer of a run cancels only that run -------------------------------------
n0 = f.cancels
check(SW.query(c, "SELECT 1"; timeout=0.2).rows == [["1"]], "a fast statement ends before its timeout")
r = SW.query(c, "after 0.8 ok")        # runs while the old timer would fire
sleep(0.3)
check(r.rows == [["1"]] && f.cancels == n0, "a timer never cancels a later statement ($(f.cancels - n0) cancels)")
# The timer closes when its statement ends, but a timer that already fired
# can run its cancel after that. The cancel carries the run number of its
# statement: for another run it sends nothing (contract 9.6.2).
old = c.seq
t = @async SW.query(c, "after 1.0 ok")
timedwait(() -> c.running == old + 1, 20.0)
check(c.running == old + 1 && SW.cancel(c; run=old) === false,
      "the cancel of the timer of an ended run does nothing")
r = fetch(t)
sleep(0.2)
check(r isa SW.Result && r.rows == [["1"]] && f.cancels == n0,
      "the later statement ends normally, with no cancel ($(f.cancels - n0) cancels)")

# ---- 4. No cancel key: the timeout cannot be enforced --------------------------------
c.has_key = false
n = length(f.seen)
e = threw(() -> SW.query(c, "slow"; timeout=1))
check(e isa SW.SmartWireError && occursin("the server sent no cancel key", e.msg) && length(f.seen) == n,
      "no cancel key: the statement fails before the send ($(repr(e)))")
e = threw(() -> SW.stream(c, "slow"; timeout=1))
check(e isa SW.SmartWireError && occursin("the server sent no cancel key", e.msg) && length(f.seen) == n && c.stream === nothing,
      "no cancel key: a stream with a timeout fails before the send")
check(ok1(c), "without a timeout the statement runs")
c.has_key = true

# ---- 5. A cancel that cannot be sent --------------------------------------------------
# The cancel dials a port where nothing listens. The statement runs on; its
# later error (the server's own cancel text) is NOT reported as a timeout.
dead = listen(ip"127.0.0.1", 0); deadport = getsockname(dead)[2]; close(dead)
peer = c.peer
c.peer = (ip"127.0.0.1", deadport)
n0 = f.cancels
e = threw(() -> SW.query(c, "after 1.0 cancelled"; timeout=0.2))
check(e isa SW.SmartWireError && !occursin("query timeout", e.msg) && occursin("Query was cancelled", e.msg) && f.cancels == n0,
      "a cancel that was not sent: a later error is not a timeout ($(repr(e)))")
e = threw(() -> SW.query(c, "after 0.8 ok"; timeout=0.2))
check(e === nothing, "a cancel that was not sent: the statement runs on and succeeds ($(repr(e)))")
c.peer = peer
check(ok1(c), "the connection is in step")

# ---- 6. A timeout inside a transaction, and on COMMIT --------------------------------
SW.query(c, "BEGIN")
e = threw(() -> SW.query(c, "slow"; timeout=0.3))
check(e isa SW.SmartWireError && e.sqlstate == "57014" && c.in_tx && c.tx_failed, "a timeout in a transaction marks it failed")
SW.query(c, "ROLLBACK")
SW.query(c, "BEGIN")
e = threw(() -> SW.query(c, "COMMIT"; timeout=0.3))
check(e isa SW.SmartWireError && e.sqlstate == "57014" && occursin("outcome of the COMMIT is not known", e.msg) &&
      occursin("08007", e.msg) && occursin("no transaction is open", e.msg),
      "a timeout on COMMIT: the outcome is not known ($(repr(e)))")
check(f.seen[end] == "ROLLBACK" && !c.in_tx && !c.tx_failed && ok1(c), "the driver sent ROLLBACK; no transaction is open")

# ---- 7. A stream that waits for a running call does not give it its deadline ------
# Task A runs a statement with no timeout. Task B opens a stream with a
# timeout on the same connection: it waits for the call lock. The deadline of
# the stream must not fire in the read of task A.
n0 = f.cancels
# The answer of task A comes in two parts, so task A starts a new read after
# task B asked for its stream.
ta = @async threw(() -> SW.query(c, "two parts"))
sleep(0.3)
tb = @async threw(() -> SW.stream(c, "SELECT 1"; timeout=0.3) do s; collect(s); end)
ea = fetch(ta); eb = fetch(tb)
check(ea === nothing && f.cancels == n0, "the running call of task A is not cancelled by the stream deadline of task B ($(repr(ea)))")
check(eb === nothing && ok1(c), "the stream of task B runs after the call of task A ($(repr(eb)))")
SW.close(c); close(f.srv)

if failures > 0
    println(stderr, "$failures failure(s)")
    exit(1)
end
println("all ok")
