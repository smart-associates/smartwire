# Test for #816: SmartWire.stream reads the rows of a SELECT from the socket
# as the caller takes them, so memory stays flat. Owner rules, each with a
# check below:
#  - The driver holds at most a few batches of rows.
#  - The timeout counts only the wait for the server, never the time of the
#    caller between rows, and the deadline wakes the socket wait itself.
#  - An early end (return from the do-block, an exception, close(s), close of
#    the connection) NEVER sends a cancel. The driver reads the rest of the
#    answer with a no-data deadline that restarts at each arrival of data;
#    only when that deadline passes does it close the connection, with an
#    error.
#  - A cancel goes out only for SmartWire.cancel and for the timeout.
#  - A connection lost in the middle of a stream is an error, never an end.
# Offline: a loopback fake appliance (fake_nps_816.jl).
# Run: julia --project=. test/stream_816_test.jl
include("../src/SmartWire.jl")
using .SmartWire
include("fake_nps_816.jl")

@async (sleep(240); println(stderr, "FAILED: watchdog"); exit(1))

const N_BIG = 300_000
cancelled_answer() = vcat(errmsg("ERROR:  Query was cancelled."), ready())

# The fake writes the rows of "big" in parts, so a client that reads ahead
# without limit would hold all of them. "stall": a row descriptor and 3 rows,
# then nothing until a CancelRequest arrives.
function handler(f, s, sql)
    if sql == "big"
        write(s, rowdesc("n"))
        part = UInt8[]
        for i in 1:N_BIG
            append!(part, datarow(i))
            if i % 5000 == 0
                write(s, part); empty!(part)
            end
        end
        write(s, vcat(part, tagmsg("SELECT $N_BIG"), ready()))
    elseif sql == "small"
        write(s, vcat(rowdesc("n"), reduce(vcat, [datarow(i) for i in 1:10]), tagmsg("SELECT 10"), ready()))
    elseif sql == "stall"
        write(s, vcat(rowdesc("n"), datarow(1), datarow(2), datarow(3)))
    elseif sql == "paced"
        # 5 rows, one each 0.3 s: 1.5 s of server time in all.
        write(s, rowdesc("n")); flush(s)
        for i in 1:5
            sleep(0.3); write(s, datarow(i)); flush(s)
        end
        write(s, vcat(tagmsg("SELECT 5"), ready()))
    elseif sql == "trickle"
        # 8 rows, one each 0.5 s (4 s in all), then the end: a drain with a
        # 2 s no-data deadline must read all of it, because data keeps coming.
        write(s, rowdesc("n")); flush(s)
        for i in 1:8
            sleep(0.5); write(s, datarow(i)); flush(s)
        end
        write(s, vcat(tagmsg("SELECT 8"), ready()))
    elseif sql == "slowmsg"
        # One row message sent in 7 parts, 0.5 s apart (3 s for ONE message):
        # each gap is below a 2 s limit, but the message takes longer.
        write(s, vcat(rowdesc("n"), datarow(1))); flush(s)
        m = datarow(2)
        for k in 1:7
            sleep(0.5)
            lo = (k - 1) * cld(length(m), 7) + 1
            hi = min(k * cld(length(m), 7), length(m))
            lo <= hi && (write(s, m[lo:hi]); flush(s))
        end
        write(s, vcat(tagmsg("SELECT 2"), ready()))
    elseif sql == "lost"
        write(s, vcat(rowdesc("n"), datarow(1), datarow(2))); flush(s)
        sleep(0.2); close(s)
        return
    elseif sql == "midfail"
        write(s, vcat(rowdesc("n"), datarow(1), errmsg("ERROR:  Relation does not exist X"), ready()))
    elseif sql == "twosets"
        write(s, vcat(rowdesc("a"), datarow(1), tagmsg("SELECT 1"),
                      rowdesc("b"), datarow(2), tagmsg("SELECT 1"), ready()))
    elseif sql == "insert"
        write(s, vcat(tagmsg("INSERT 0 7"), ready()))
    else
        write(s, vcat(rowdesc("x"), datarow(42), tagmsg("SELECT 1"), ready()))
    end
    flush(s)
end
# A CancelRequest stops a stalled statement, as NPS does.
on_cancel(f) = send(f, cancelled_answer())

is42(c) = try SmartWire.query(c, "q").rows == [["42"]] catch; false end
newfake() = fake_nps(handler; on_cancel = on_cancel)

# 1. Flat memory: the caller takes one row and waits. The driver must not
# read the rest of the 300,000 rows meanwhile.
f = newfake(); c = fake_conn(f)
n = SmartWire.stream(c, "big") do s
    check(s.columns == [("n", Int32(20))], "columns are known when stream returns")
    first = iterate(s)
    check(first !== nothing && first[1] == ["1"], "the first row is 1")
    sleep(1.5)
    check(s.rows_read <= SmartWire.STREAM_BATCH * (SmartWire.STREAM_DEPTH + 3),
          "flat memory: the driver read only a few batches ahead ($(s.rows_read) rows)")
    k = 1
    for _ in s
        k += 1
    end
    k
end
check(n == N_BIG, "all $N_BIG rows arrive in order ($n)")
check(f.cancels == 0, "a full read sends no cancel")
check(is42(c), "the connection is usable after the stream")

# 2. Early end from a do-block (return after 3 rows): no cancel, the rest is
# drained, and the connection stays usable.
got = SmartWire.stream(c, "big") do s
    rows = Any[]
    for r in s
        push!(rows, r)
        length(rows) == 3 && break
    end
    rows
end
check(got == [["1"], ["2"], ["3"]], "early end: the first 3 rows")
check(f.cancels == 0, "early end (return from the block): NO cancel is sent ($(f.cancels))")
check(!f.eof && !c.closed, "early end: the socket stays open")
check(is42(c), "early end: the connection is usable (the rest was drained)")

# 3. Early end by an exception in the block: no cancel, the exception reaches
# the caller, the connection is usable.
e = try
    SmartWire.stream(c, "big") do s
        iterate(s); error("caller fault 816")
    end
    nothing
catch x
    x
end
check(e isa ErrorException && e.msg == "caller fault 816", "an exception in the block reaches the caller")
check(f.cancels == 0, "early end (exception): NO cancel is sent")
check(is42(c), "early end (exception): the connection is usable")

# 4. close(s) without a block, and busy while open.
s = SmartWire.stream(c, "big")
iterate(s)
before = length(f.seen)
e = try SmartWire.query(c, "q"); nothing catch x; x end
check(e isa SmartWire.SmartWireError && occursin("busy", e.msg), "a second statement while a stream is open: busy")
check(length(f.seen) == before, "busy: nothing was sent")
close(s)
check(f.cancels == 0, "close(s): NO cancel is sent")
e = try iterate(s); nothing catch x; x end
check(e isa SmartWire.SmartWireError, "a read after close(s) is an error, never a normal end")
check(is42(c), "close(s): the connection is usable")
SmartWire.close(c); close(f.srv)

# 5. close(c) with an open stream: drain, no cancel, then close.
f = newfake(); c = fake_conn(f)
s = SmartWire.stream(c, "big")
iterate(s)
SmartWire.close(c)
check(f.cancels == 0, "close(c) with an open stream: NO cancel is sent")
check(c.closed, "close(c): the connection is closed")
e = try iterate(s); nothing catch x; x end
check(e isa SmartWire.SmartWireError, "a read after close(c) is an error, never a normal end")
close(f.srv)

# 6. Slow live server (owner rule): drain_timeout 2 s, a message each 0.5 s,
# 4 s in all. Each gap is below the limit and the total is above it: the
# limit restarts at each message, so the drain ends with no error.
f = newfake()
check(fake_conn(f).drain_timeout == 60.0, "drain_timeout: the default is 60 s")
for bad in (0, -1, true, NaN, Inf, "5")
    local e = try fake_conn(f; drain_timeout = bad); nothing catch x; x end
    check(e isa SmartWire.SmartWireError, "drain_timeout=$(repr(bad)) is refused")
end
c = fake_conn(f; drain_timeout = 2)
SmartWire.stream(c, "trickle") do s
    iterate(s)
end
check(f.cancels == 0 && !c.closed, "a slow drain that keeps getting data ends normally, no cancel")
check(is42(c), "after the slow drain the connection is usable")

# 7. The drain deadline: the server sends nothing more. The driver closes the
# connection with an error after drain_timeout, and sends no cancel.
t0 = time()
e = try
    SmartWire.stream(c, "stall") do s
        iterate(s)
    end
    nothing
catch x
    x
end
dt = time() - t0
check(e isa SmartWire.SmartWireError && occursin("drain_timeout", e.msg) &&
      occursin("may still run the statement", e.msg) && occursin("rolls back an open transaction", e.msg),
      "drain deadline: an error that says the statement may still run ($(repr(e)))")
check(1.5 < dt < 6, "drain deadline: the error came after about 2 s ($(round(dt, digits=2)) s)")
check(f.cancels == 0, "drain deadline: NO cancel is sent")
check(c.closed, "drain deadline: the connection is closed")
close(f.srv)

# 7b. The limit is per MESSAGE, not per arrival of bytes: one message that
# takes 3 s in 0.5 s parts fails a 2 s limit, with no cancel.
f = newfake(); c = fake_conn(f; drain_timeout = 2)
t0 = time()
e = try
    SmartWire.stream(c, "slowmsg") do s
        iterate(s)
    end
    nothing
catch x
    x
end
dt = time() - t0
check(e isa SmartWire.SmartWireError && occursin("drain_timeout", e.msg),
      "one slow message: the per-message limit passes ($(repr(e)))")
check(1.5 < dt < 3.0 && f.cancels == 0 && c.closed,
      "one slow message: error after about 2 s, no cancel, closed ($(round(dt, digits=2)) s)")
close(f.srv)

# 8. The timeout wakes the socket wait: the server stalls, the driver cancels
# (the timeout is one of the two cancel cases) and raises 57014.
f = newfake(); c = fake_conn(f)
t0 = time()
rows = Any[]
e = try
    SmartWire.stream(c, "stall"; timeout = 1.0) do s
        for r in s
            push!(rows, r)
        end
    end
    nothing
catch x
    x
end
dt = time() - t0
check(length(rows) == 3, "timeout: the rows before the stall arrive")
check(e isa SmartWire.SmartWireError && e.sqlstate == "57014", "timeout: SQLSTATE 57014 ($(repr(e)))")
check(dt < 4, "timeout: the deadline woke the wait ($(round(dt, digits=2)) s)")
check(f.cancels == 1, "timeout: one cancel is sent ($(f.cancels))")
check(is42(c), "timeout: the connection is usable")

# 9. The timeout counts only the wait for the server: 1.5 s of server time,
# 5 s of caller time, timeout 2.5 s: no timeout.
e = try
    SmartWire.stream(c, "paced"; timeout = 2.5) do s
        for _ in s
            sleep(1.0)
        end
    end
    nothing
catch x
    x
end
check(e === nothing, "the caller's time does not count for the timeout ($(repr(e)))")
check(f.cancels == 1, "no cancel for a slow caller")

# 10. Explicit cancel from another task during a stream: a cancel goes out.
before = f.cancels
e = try
    SmartWire.stream(c, "stall") do s
        Timer(_ -> SmartWire.cancel(c), 0.3)
        for _ in s end
    end
    nothing
catch x
    x
end
check(f.cancels == before + 1, "SmartWire.cancel sends one cancel")
check(e isa SmartWire.SmartWireError && e.sqlstate == "57014", "cancel: the stream ends with 57014")
check(is42(c), "cancel: the connection is usable")

# 11. A server error in the middle of the stream reaches the caller, with
# its SQLSTATE.
e = try
    SmartWire.stream(c, "midfail") do s
        for _ in s end
    end
    nothing
catch x
    x
end
check(e isa SmartWire.SmartWireError && e.sqlstate == "42P01", "mid-stream server error: 42P01 ($(repr(e)))")
check(is42(c), "after a mid-stream error the connection is usable")

# 12. Two row sets: an error, no cancel, the connection stays usable.
before = f.cancels
e = try
    SmartWire.stream(c, "twosets") do s
        for _ in s end
    end
    nothing
catch x
    x
end
check(e isa SmartWire.SmartWireError && occursin("more than one row set", e.msg), "two row sets: an error")
check(f.cancels == before, "two row sets: no cancel")
check(is42(c), "two row sets: the connection is usable")

# 13. A statement with no rows: an empty stream with the count.
s = SmartWire.stream(c, "insert")
check(isempty(collect(s)) && s.update_count == 7, "a statement with no rows: empty, count 7")
check(is42(c), "after the empty stream the connection is usable")
SmartWire.close(c); close(f.srv)

# 14. The connection is lost in the middle of the stream: an error, never a
# normal end, and no crash.
f = newfake(); c = fake_conn(f)
rows = Any[]
e = try
    SmartWire.stream(c, "lost") do s
        for r in s
            push!(rows, r)
        end
    end
    nothing
catch x
    x
end
check(length(rows) == 2, "lost link: the rows before the loss arrive")
check(e isa SmartWire.SmartWireError, "lost link: an error, never a normal end ($(repr(e)))")
check(c.closed, "lost link: the connection is closed")
close(f.srv)

# 15. A bad timeout is refused before anything is sent.
f = newfake(); c = fake_conn(f)
before = length(f.seen)
for bad in (0, -1, true, NaN, Inf)
    local e = try SmartWire.stream(c, "small"; timeout = bad); nothing catch x; x end
    check(e isa SmartWire.SmartWireError, "timeout=$(repr(bad)) is refused")
end
check(length(f.seen) == before, "a refused timeout sends nothing")
check(collect(SmartWire.stream(c, "small")) == [[string(i)] for i in 1:10], "a plain stream without a block")
SmartWire.close(c); close(f.srv)

failures == 0 || exit(1)
println("all #816 checks passed")
