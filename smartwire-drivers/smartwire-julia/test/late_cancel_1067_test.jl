# Test for #1067 (contract docs/session-settings.md 9.10.1): no cancel after
# the complete answer, and the late 'E'.
# A CancelRequest that reaches NPS after the 'Z' of a statement, while the
# session is idle in a transaction, aborts the transaction; NPS then sends an
# extra 'E' ("Query was cancelled.") and 'Z'. The fake appliance below acts so
# when it gets a cancel after it sent a complete answer.
#  - A cancel for an answer that is complete in the client's buffers is held,
#    and void when the reader reads the 'Z' (paused stream consumer).
#  - The 30 s bound sends a held cancel; the late 'E' is read with its 'Z',
#    the transaction is failed, the stream throws 57014, the connection stays.
#  - A late 'E' that comes after 0.5 s is read by the next statement first;
#    a COMMIT after it is a ROLLBACK and throws (40000).
#  - A late 'E' that comes after the next statement went out is not read as
#    the answer of that statement.
#  - A cancel while the reader waits on the server goes out at once.
#  - A close before the 'Z' sends a held cancel before it closes the socket.
# Run: julia --project=. test/late_cancel_1067_test.jl
include("../src/SmartWire.jl")
using .SmartWire
include("fake_nps_816.jl")

@async (sleep(300); println(stderr, "FAILED: watchdog"); exit(1))
const SW = SmartWire
threw(f) = try f(); nothing catch e; e end

# :none = a cancel changes nothing; :late = after LATE_DELAY the server
# sends the late 'E' and 'Z' (it is idle in a transaction); :answer = the
# cancel stops the running "stall" statement.
const MODE = Ref(:none)
const LATE_DELAY = Ref(0.0)
const ABORTED = Ref(false)       # the server state: the transaction is aborted
const LATE_SENT = Ref(false)
const EOF_AT_CANCEL = Bool[]
const PLAIN_COMMIT = Ref(false)  # the server answers COMMIT with the bare tag, after the late 'E'
late_pair() = vcat(errmsg("ERROR:  Query was cancelled."), ready())

f = fake_nps(on_cancel = function (f)
    push!(EOF_AT_CANCEL, f.eof)
    if MODE[] === :late
        @async begin
            sleep(LATE_DELAY[])
            ABORTED[] = true
            send(f, late_pair())
            LATE_SENT[] = true
        end
    elseif MODE[] === :answer
        send(f, late_pair())
    end
end) do f, s, sql
    if sql == "BEGIN"
        ABORTED[] = false
        write(s, vcat(tagmsg("BEGIN"), ready()))
    elseif sql == "ROLLBACK"
        ABORTED[] = false
        write(s, vcat(tagmsg("ROLLBACK"), ready()))
    elseif sql == "COMMIT" && PLAIN_COMMIT[]
        # A server that answers the COMMIT of the aborted transaction with
        # the bare tag COMMIT, after the late 'E' and 'Z'.
        timedwait(() -> LATE_SENT[], 5.0)
        sleep(0.05)
        ABORTED[] = false
        write(s, vcat(tagmsg("COMMIT"), ready()))
    elseif sql == "COMMIT"
        # NPS: the COMMIT of an aborted transaction gets this notice and the
        # tag COMMIT, and the server rolls back (#282).
        msgs = ABORTED[] ? vcat(msg('N', cstr("NOTICE:  transaction is aborted, COMMIT ignored; now accepting queries\n")),
                                tagmsg("COMMIT")) : tagmsg("COMMIT")
        ABORTED[] = false
        write(s, vcat(msgs, ready()))
    elseif sql == "wait for the late E, then SELECT 1"
        timedwait(() -> LATE_SENT[], 5.0)
        sleep(0.05)
        write(s, vcat(ABORTED[] ? tagmsg("*ABORT STATE*") : vcat(rowdesc("x"), datarow(1), tagmsg("SELECT 1")), ready()))
    elseif sql == "big"
        write(s, vcat(rowdesc("n"), reduce(vcat, [datarow(k) for k in 1:5000]), tagmsg("SELECT 5000"), ready()))
    elseif sql == "stall"
        write(s, vcat(rowdesc("n"), datarow(1), datarow(2), datarow(3)))
    elseif ABORTED[]
        write(s, vcat(tagmsg("*ABORT STATE*"), ready()))
    else
        write(s, vcat(rowdesc("x"), datarow(1), tagmsg("SELECT 1"), ready()))
    end
    flush(s)
end

c = fake_conn(f)
sel1(c) = SW.query(c, "SELECT 1").rows == [["1"]]

# A stream whose whole answer is in the client's buffers; the caller pauses
# after row 1. Returns (stream, first row).
function paused_stream(c)
    s = SW.stream(c, "big")
    x = iterate(s)
    sleep(0.3)                        # the reader reads all bytes, then waits for the caller
    (s, x[1])
end
count_rest(s) = (n = 1; for _ in s; n += 1; end; n)

# ---- 1. A held cancel is void at the 'Z' ---------------------------------------
MODE[] = :late; LATE_DELAY[] = 0.0
SW.query(c, "BEGIN")
s, _ = paused_stream(c)
n0 = f.cancels
check(SW.cancel(c) === true, "cancel on a complete buffered answer returns true")
check(c.held != 0, "the cancel is held")
check(SW.cancel(c) === true && c.held != 0, "a second cancel adds nothing: one cancel per statement")
sleep(1.2)                            # the caller pauses; the reader reads nothing more
check(f.cancels == n0, "no cancel went out while the caller paused ($(f.cancels - n0))")
n = count_rest(s)
sleep(0.3)
check(n == 5000 && f.cancels == n0, "the reader read the 'Z': the held cancel is void ($n rows, $(f.cancels - n0) cancels)")
check(c.held == 0 && c.in_tx && !c.tx_failed, "the transaction is healthy")
check(sel1(c), "the next statement reads its own answer")
SW.query(c, "ROLLBACK")

# ---- 2. The wall-clock bound sends it; the late 'E' is read, 57014 -------------
SW.HOLD_MAX_SECONDS[] = 0.4
LATE_SENT[] = false
SW.query(c, "BEGIN")
s, _ = paused_stream(c)
n0 = f.cancels
SW.cancel(c)
sleep(0.2)
check(f.cancels == n0, "the cancel is held before the bound")
# No fixed sleep: a host under load runs the timer and the first send late.
timedwait(() -> f.cancels == n0 + 1, 30.0)
check(f.cancels == n0 + 1, "the 30 s bound (here 0.4 s) sent the held cancel ($(f.cancels - n0))")
e = threw(() -> count_rest(s))
check(e isa SW.SmartWireError && e.sqlstate == "57014" && occursin("aborted the open transaction", e.msg),
      "the stream throws 57014 for the late cancel ($(repr(e)))")
check(!c.closed && c.in_tx && c.tx_failed, "the connection stays open, the transaction is failed")
n0s = length(f.seen)
e = threw(() -> SW.query(c, "SELECT 1"))
check(e isa SW.SmartWireError && occursin("25P02", e.msg) && occursin("cancel reached the server", e.msg) &&
      length(f.seen) == n0s, "the next statement is refused (25P02) and names the late cancel; nothing sent")
e = threw(() -> SW.query(c, "COMMIT"))
check(e isa SW.SmartWireError && occursin("rolled back, not committed", e.msg) && occursin("40000", e.msg) &&
      occursin("cancel reached the server", e.msg) &&
      f.seen[end] == "ROLLBACK", "COMMIT after the late abort is a ROLLBACK and throws 40000 with the reason ($(repr(e)))")
check(!c.in_tx && !c.tx_failed && sel1(c), "after the rollback the connection is in step")

# ---- 3. A late 'E' after 0.5 s: the next statement reads it first --------------
LATE_DELAY[] = 1.5; LATE_SENT[] = false
SW.query(c, "BEGIN")
s, _ = paused_stream(c)
n0 = f.cancels
SW.cancel(c)
timedwait(() -> f.cancels == n0 + 1, 30.0)   # the bound sends the cancel
n = count_rest(s)                     # the late 'E' comes after the 0.5 s wait
check(n == 5000 && c.late_pending, "no late 'E' within 0.5 s: the stream ends, the next statement looks first")
timedwait(() -> LATE_SENT[], 5.0); sleep(0.2)
e = threw(() -> SW.query(c, "COMMIT"))
check(e isa SW.SmartWireError && occursin("rolled back, not committed", e.msg) &&
      f.seen[end] == "ROLLBACK", "COMMIT reads the late 'E' first and is a ROLLBACK ($(repr(e)))")
check(!c.closed && !c.in_tx && sel1(c), "the connection is in step after the late 'E'")

# ---- 4. A late 'E' that arrives after the next statement went out --------------
LATE_DELAY[] = 1.5; LATE_SENT[] = false
SW.query(c, "BEGIN")
s, _ = paused_stream(c)
n0 = f.cancels
SW.cancel(c)
timedwait(() -> f.cancels == n0 + 1, 30.0)
count_rest(s)
check(c.late_pending, "the late 'E' has not arrived yet")
e = threw(() -> SW.query(c, "wait for the late E, then SELECT 1"))
check(e isa SW.SmartWireError && occursin("ignored the statement", e.msg),
      "the late 'E' is not the answer of the next statement; its own answer counts ($(repr(e)))")
check(c.in_tx && c.tx_failed && !c.closed, "the transaction is failed, the connection stays")
SW.query(c, "ROLLBACK")
check(sel1(c), "in step after the rollback")

# ---- 4b. COMMIT goes out before the late 'E'; the server answers with the bare tag --
LATE_DELAY[] = 1.5; LATE_SENT[] = false; PLAIN_COMMIT[] = true
SW.query(c, "BEGIN")
s, _ = paused_stream(c)
n0 = f.cancels
SW.cancel(c)
timedwait(() -> f.cancels == n0 + 1, 30.0)
count_rest(s)
check(c.late_pending, "4b: the late 'E' has not arrived yet")
e = threw(() -> SW.query(c, "COMMIT"))
check(e isa SW.SmartWireError && occursin("rolled back, not committed", e.msg) && occursin("40000", e.msg) &&
      occursin("cancel reached the server", e.msg),
      "4b: a COMMIT tag after the late abort is a rollback (40000), never a commit ($(repr(e)))")
check(!c.closed && !c.in_tx && !c.tx_failed && sel1(c), "4b: the connection is in step")
PLAIN_COMMIT[] = false
SW.HOLD_MAX_SECONDS[] = 30.0

# ---- 4c. Two cancel calls at the same time: one send --------------------------------
MODE[] = :answer
n0 = f.cancels
t = @async threw(() -> SW.query(c, "stall"))
sleep(0.5)
t1 = @async SW.cancel(c; now=true)
t2 = @async SW.cancel(c; now=true)
fetch(t1); fetch(t2)
e = fetch(t)
check(f.cancels == n0 + 1, "4c: only one cancel send runs for one statement ($(f.cancels - n0))")
check(e isa SW.SmartWireError && !c.closed && sel1(c), "4c: the statement is cancelled; the connection stays")
MODE[] = :late

# ---- 5. The reader waits on the server: the cancel goes out at once ------------
MODE[] = :answer
n0 = f.cancels
t = @async threw(() -> SW.query(c, "stall"))
sleep(0.5)
t0 = time()
SW.cancel(c)
# The read that runs is the probe: 5 ms with no byte, then the cancel goes out.
# The bound is wide: a CI host under load runs the timer late. A cancel that
# waits for the 30 s limit still fails the check.
timedwait(() -> f.cancels == n0 + 1, 10.0)
check(f.cancels == n0 + 1 && time() - t0 < 10, "a reader that waits on the server: the cancel goes out after the 5 ms probe")
e = fetch(t)
check(e isa SW.SmartWireError && occursin("cancelled", e.msg), "the statement fails with the cancel ($(repr(e)))")
check(!c.closed && sel1(c), "the connection stays usable")

# ---- 6. A close before the 'Z' sends the held cancel first -------------------------
MODE[] = :none
SW.query(c, "BEGIN")
s, _ = paused_stream(c)
SW.cancel(c)
check(c.held != 0, "held before the close")
n0 = f.cancels
empty!(EOF_AT_CANCEL)
SW.close_now(c)
sleep(0.3)
check(f.cancels == n0 + 1 && EOF_AT_CANCEL == [false],
      "close_now sent the held cancel before it closed the socket ($(EOF_AT_CANCEL))")
close(f.srv)

if failures > 0
    println(stderr, "$failures failure(s)")
    exit(1)
end
println("all ok")
