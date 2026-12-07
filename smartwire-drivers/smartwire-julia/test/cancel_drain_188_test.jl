# Test for #188: when a statement is interrupted, the driver must not leave
# the socket out of step or close it mid-query (NPS 7.2 restarts when a client
# closes mid-query). It sends the NPS CancelRequest on a new connection, waits
# until the server closes that connection, drains the answer to 'Z' within one
# deadline, and closes only if that fails. SmartWire.cancel(c) from another
# task (for example a Timer) stops the running statement.
#
# Offline: a loopback fake appliance does the login (with BackendKeyData 'K'),
# answers queries by scenario, and accepts the 16-byte CancelRequest on a
# second connection to the same port. An interrupt is simulated with
# schedule(task, InterruptException(); error=true), as Ctrl-C does in the REPL.
# Run: julia --project=. test/cancel_drain_188_test.jl
include("../src/SmartWire.jl")
using .SmartWire
using Sockets

const PID = Int32(4242)
const KEY = Int32(0x5EED1234)

failures = 0
function check(ok::Bool, msg::String)
    global failures
    ok && return
    failures += 1
    println(stderr, "FAILED: $msg")
end

be32(b) = (Int(b[1]) << 24) | (Int(b[2]) << 16) | (Int(b[3]) << 8) | Int(b[4])
i32(v) = reinterpret(UInt8, [hton(Int32(v))])
msg(t::Char, body::Vector{UInt8}=UInt8[]) = vcat(UInt8[UInt8(t), 0xFF, 0xFF, 0xFF, 0xFF], i32(length(body)), body)
tag(t) = vcat(msg('C', vcat(Vector{UInt8}(t), [0x00])), msg('Z'))
answer42() = vcat(msg('T', vcat(UInt8[0, 1], Vector{UInt8}("?column?"), [0x00], i32(23), UInt8[0, 4], i32(-1), [0x00])),
                  msg('D', vcat(UInt8[0x80], i32(6), Vector{UInt8}("42"))), tag("SELECT 1"))
cancelled() = vcat(msg('E', vcat(Vector{UInt8}("ERROR:  Query was cancelled.\n"), [0x00])), msg('Z'))

mutable struct Fake
    srv::Sockets.TCPServer
    port::Int
    scenario::String
    report::Vector{String}
    main::Union{TCPSocket,Nothing}
    pending::Union{String,Nothing}
    applied::Bool
    cancels::Int
end

put_main(f::Fake, data) = f.main === nothing ? false : (try write(f.main, data); flush(f.main); true catch; false end)

function trickle(f::Fake)
    put_main(f, vcat(UInt8['N', 0xFF, 0xFF, 0xFF, 0xFF], i32(1000)))
    # then one body byte per 0.2 s: only the drain deadline can end this
    while put_main(f, UInt8['x'])
        sleep(0.2)
    end
end

function cancel_conn(f::Fake, s)
    b = read(s, 8)
    push!(f.report, "cancel $(be32(b[1:4])) $(Int32(be32(b[5:8]) % UInt32))")
    f.cancels += 1
    p = f.pending; f.pending = nothing
    if f.scenario == "SLOW" && p !== nothing
        put_main(f, cancelled())
    elseif f.scenario == "BEGIN" && p !== nothing
        put_main(f, tag("BEGIN"))
    elseif f.scenario == "TRICKLE"
        @async trickle(f)
    elseif f.scenario == "DEAF"
        # the first cancel is lost (ignored); the second one is obeyed
        f.cancels == 2 && p !== nothing && put_main(f, cancelled())
        f.cancels == 1 && (f.pending = p)
    else
        # LATE: the statement ends on its own as the cancel arrives; the
        # server applies the cancel 1 s later. QUICK: the statement already
        # ended; the cancel is applied 1 s later.
        f.scenario == "LATE" && p !== nothing && put_main(f, tag("SELECT 0"))
        sleep(1.0)
        f.applied = true
    end
    close(s)
end

function answer(f::Fake, s, sql)
    push!(f.report, "seen $sql")
    if startswith(sql, "set ")
        write(s, tag("SET VARIABLE"))
    elseif sql in ("SLOW", "BEGIN", "TRICKLE", "LATE", "DEAF")
        f.pending = sql
    elseif sql == "QUICK"
        @async (sleep(0.3); put_main(f, tag("SELECT 0")))
    elseif f.cancels > 0 && !f.applied && f.scenario in ("LATE", "QUICK")
        push!(f.report, "hit $sql")
        write(s, cancelled())
    elseif sql == "SELECT 42"
        write(s, answer42())
    else
        write(s, tag(sql))
    end
    flush(s)
end

function main_conn(f::Fake, s, head)
    # handshake frames until CLIENT_DONE (0x03E8); answer 'N' to each other one
    h = head
    while true
        n = be32(h)
        body = read(s, n - 4)
        op = (Int(body[1]) << 8) | Int(body[2])
        op == 0x03E8 && break
        write(s, UInt8('N')); flush(s)
        h = read(s, 4)
    end
    write(s, vcat(UInt8['R'], i32(0), msg('K', vcat(i32(PID), i32(KEY))), msg('Z'))); flush(s)
    f.main = s
    buf = UInt8[]
    while true
        i = findfirst(==(0x00), buf)
        if i === nothing
            more = try readavailable(s) catch; UInt8[] end
            if isempty(more)
                push!(f.report, "eof"); f.main = nothing
                return
            end
            append!(buf, more)
            continue
        end
        sql = String(buf[6:i-1])
        buf = buf[i+1:end]
        answer(f, s, sql)
    end
end

function fake(scenario)
    srv = listen(ip"127.0.0.1", 0)
    f = Fake(srv, Int(getsockname(srv)[2]), scenario, String[], nothing, nothing, false, 0)
    @async while true
        s = try accept(srv) catch; break end
        @async begin
            head = read(s, 4)
            if length(head) == 4 && be32(head) == 16
                rest = read(s, 4)
                be32(rest) == 80877102 ? cancel_conn(f, s) : close(s)
            elseif length(head) == 4
                main_conn(f, s, head)
            end
        end
    end
    f
end

conn(f) = SmartWire.connect(host="127.0.0.1", port=f.port, database="D", user="u", password="p")
is42(c) = try SmartWire.query(c, "SELECT 42").rows == [["42"]] catch; false end
key_line = "cancel $PID $KEY"

# Interrupts the calling task after `secs` (as Ctrl-C would).
function interrupt_after(secs)
    t = current_task()
    Timer(_ -> (istaskdone(t) || schedule(t, InterruptException(); error=true)), secs)
end

# Runs a query and returns the exception (or the result).
run(c, sql) = try SmartWire.query(c, sql) catch e; e end

@async (sleep(150); println(stderr, "FAILED: watchdog"); exit(1))

# 1. An interrupt mid-query: cancel with the login key, drain, and the
# connection stays usable.
f = fake("SLOW"); c = conn(f)
tm = interrupt_after(0.5)
res = run(c, "SLOW"); close(tm)
check(res isa InterruptException, "interrupt: InterruptException expected, got $res")
check(is42(c), "interrupt: the next query must return 42")
check(count(==(key_line), f.report) == 1, "interrupt: one CancelRequest with the login key: $(f.report)")
SmartWire.close(c); close(f.srv)
println("ok #188 interrupt mid-query: CancelRequest sent, drained, next query = 42")

# 2. SmartWire.cancel(c) from a Timer task; when idle it sends nothing.
f = fake("SLOW"); c = conn(f)
check(SmartWire.cancel(c) == false, "idle: cancel(c) must send nothing when no statement runs")
got = Ref{Any}(:none)
tm = Timer(_ -> (got[] = SmartWire.cancel(c)), 0.3)
res = run(c, "SLOW")
timedwait(() -> got[] !== :none, 6.0)
check(got[] === true, "cancel: must return true, got $(got[])")
check(res isa SmartWire.SmartWireError && occursin("Query was cancelled", res.msg), "cancel: server error expected, got $res")
check(is42(c), "cancel: the next query must return 42")
check(count(l -> startswith(l, "cancel"), f.report) == 1, "cancel: one request: $(f.report)")
SmartWire.close(c); close(f.srv)
println("ok #188 SmartWire.cancel from a Timer task: statement cancelled, next query = 42")

# 3. A late cancel: the statement ends on its own as the cancel arrives, and the
# server applies the cancel 1 s later. The next statement must not be hit.
f = fake("LATE"); c = conn(f)
tm = interrupt_after(0.5)
res = run(c, "LATE"); close(tm)
check(res isa InterruptException, "late: InterruptException expected, got $res")
check(is42(c), "late: the next query must get its own answer")
check(!any(l -> startswith(l, "hit"), f.report), "late: the cancel hit the next statement: $(f.report)")
SmartWire.close(c); close(f.srv)
println("ok #188 late cancel: the driver waits for the cancel socket, next query = 42")

# 4. The cancel lands after BEGIN completed: the driver rolls back.
f = fake("BEGIN"); c = conn(f)
tm = interrupt_after(0.5)
res = run(c, "BEGIN"); close(tm)
check(res isa InterruptException, "begin: InterruptException expected, got $res")
check(is42(c), "begin: next query = 42")
seen = [l[6:end] for l in f.report if startswith(l, "seen ")]
check(length(seen) >= 2 && seen[end-1:end] == ["ROLLBACK", "SELECT 42"], "begin: ROLLBACK must follow, got $seen")
SmartWire.close(c); close(f.srv)
println("ok #188 cancel after BEGIN completed: the driver sent ROLLBACK")

# 5. cancel(c) from a Timer fires just as the statement ends by itself
# (F2 addendum 3): the next statement returns its own answer.
f = fake("QUICK"); c = conn(f)
tm = Timer(_ -> SmartWire.cancel(c), 0.2)
run(c, "QUICK")
check(is42(c), "race: the next statement must get its own answer")
check(!any(l -> startswith(l, "hit"), f.report), "race: the cancel hit the next statement: $(f.report)")
SmartWire.close(c); close(f.srv)
println("ok #188 cancel racing the end of a statement: next query = 42")

# 6. A trickling server: the drain ends at its deadline and closes.
SmartWire.DRAIN_SECONDS[] = 2.0
f = fake("TRICKLE"); c = conn(f)
tm = interrupt_after(0.5)
t0 = time()
res = run(c, "TRICKLE"); close(tm)
el = time() - t0
check(res isa InterruptException, "trickle: InterruptException expected, got $res")
check(2.4 < el < 5.0, "trickle: the drain must end at its deadline, took $(round(el; digits=1)) s")
check(!is42(c), "trickle: the connection must be closed")
timedwait(() -> "eof" in f.report, 3.0)
check("eof" in f.report, "trickle: the server must see the close: $(f.report)")
close(f.srv)
println("ok #188 trickling server: drain stopped after $(round(el; digits=1)) s and closed the connection")

# 7. F2 addendum 4: the first cancel is lost. At half the drain deadline the
# driver sends it again; the call ends and the connection stays open.
SmartWire.DRAIN_SECONDS[] = 4.0
f = fake("DEAF"); c = conn(f)
tm = interrupt_after(0.5)
t0 = time()
res = run(c, "DEAF"); close(tm)
el = time() - t0
check(res isa InterruptException, "deaf: InterruptException expected, got $res")
check(count(==(key_line), f.report) == 2, "deaf: two CancelRequests expected: $(f.report)")
check(el < 4.4, "deaf: the second cancel must end the drain before the deadline, took $(round(el; digits=1)) s")
check(is42(c), "deaf: the connection must stay open, next query = 42")
check(!("eof" in f.report), "deaf: the connection must not be closed: $(f.report)")
SmartWire.close(c); close(f.srv)
println("ok #188 lost first cancel: resent at half the deadline after $(round(el; digits=1)) s, next query = 42")

# 8. F2 addendum 4: close(c) while a query runs in another task cancels and
# drains first, and closes only after the query has ended.
SmartWire.DRAIN_SECONDS[] = 10.0
f = fake("SLOW"); c = conn(f)
qt = @async run(c, "SLOW")
sleep(0.3)
SmartWire.close(c)
res = fetch(qt)
check(res isa SmartWire.SmartWireError && occursin("Query was cancelled", res.msg), "close: the query must end with the cancel error, got $res")
timedwait(() -> "eof" in f.report, 3.0)
ci = findfirst(l -> startswith(l, "cancel"), f.report); ei = findfirst(==("eof"), f.report)
check(ci !== nothing && ei !== nothing && ci < ei, "close: the cancel must come before the close: $(f.report)")
close(f.srv)
println("ok #188 close while a query runs in another task: cancelled and drained before the close")

failures == 0 || (println(stderr, "$failures failure(s)"); exit(1))
println("all #188 checks passed")
exit(0)
