# Test for #265: the half-deadline cancel resend of the #188 drain must never
# reach the NEXT statement.
#
# The race: the resend timer fires in the same event-loop turn in which 'Z'
# arrives. libuv runs the timer first, so the timer task schedules the
# `@async cancel(c)` task, and then the read wakes the query task. The query
# task reads 'Z', ends the statement (no cancel is in flight yet, so it does
# not wait), and starts the next statement. The cancel task runs at the first
# yield of that statement and stops it.
#
# The fake appliance forces that order: after the first cancel it sends 'E'
# and 'Z' just before the half deadline and then blocks the thread past it.
#
# Run: julia --project=. test/cancel_resend_265_test.jl
include("../src/SmartWire.jl")
using .SmartWire
using Sockets

failures = 0
function check(ok::Bool, what::String)
    global failures
    ok && return
    failures += 1
    println(stderr, "FAILED: $what")
end

be32(b) = (Int(b[1]) << 24) | (Int(b[2]) << 16) | (Int(b[3]) << 8) | Int(b[4])
i32(v) = reinterpret(UInt8, [hton(Int32(v))])
cstr(s) = vcat(Vector{UInt8}(s), [0x00])
frame(t::Char, body::Vector{UInt8}=UInt8[]) = vcat(UInt8[UInt8(t), 0, 0, 0, 0], i32(length(body)), body)
tagf(t) = frame('C', cstr(t))
answer42() = vcat(frame('T', vcat(UInt8[0, 1], cstr("A"), i32(23), UInt8[0, 4], i32(-1), [0x00])),
                  frame('D', vcat(UInt8[0x80], i32(6), Vector{UInt8}("42"))), tagf("SELECT"), frame('Z'))

const DRAIN = 2.0
mutable struct Fake
    port::Int
    events::Vector{String}     # "seen <sql>", "cancel"
    cancel_at::Float64
end

function main_conn(f::Fake, s, h)
    while true                    # handshake frames until CLIENT_DONE
        body = read(s, be32(h) - 4)
        ((Int(body[1]) << 8) | Int(body[2])) == 0x03E8 && break
        write(s, UInt8('N')); flush(s)
        h = read(s, 4)
    end
    write(s, vcat(UInt8['R'], i32(0), frame('K', vcat(i32(77), i32(88))), frame('Z'))); flush(s)
    buf = UInt8[]
    while true
        i = findfirst(==(0x00), buf)
        if i === nothing
            more = try readavailable(s) catch; UInt8[] end
            isempty(more) && return
            append!(buf, more); continue
        end
        sql = String(buf[6:i-1]); buf = buf[i+1:end]
        push!(f.events, "seen $sql")
        if sql == "SELECT 42"
            write(s, answer42())
        elseif sql == "WRONGFRAME"
            # A whole message that does not belong here: the driver cancels
            # and drains. Answer the drain only just before its half deadline.
            write(s, frame('K', vcat(i32(1), i32(2)))); flush(s)
            while f.cancel_at == 0.0
                sleep(0.01)
            end
            sleep(max(0.0, f.cancel_at + DRAIN / 2 - 0.15 - time()))
            write(s, vcat(frame('E', cstr("ERROR:  Query was cancelled.\n")), frame('Z'))); flush(s)
            # Block the thread past the half deadline: the resend timer and
            # the 'Z' bytes are then both ready in the same event-loop turn.
            Libc.systemsleep(0.4)
            continue
        elseif startswith(lowercase(sql), "set ")
            write(s, vcat(tagf("SET VARIABLE"), frame('Z')))
        else
            write(s, vcat(tagf("OK"), frame('Z')))
        end
        flush(s)
    end
end

function fake()
    srv = listen(ip"127.0.0.1", 0)
    f = Fake(Int(getsockname(srv)[2]), String[], 0.0)
    @async while true
        s = try accept(srv) catch; break end
        @async begin
            h = read(s, 4)
            if length(h) == 4 && be32(h) == 16
                read(s, 12); push!(f.events, "cancel")
                f.cancel_at == 0.0 && (f.cancel_at = time())
                close(s)
            elseif length(h) == 4
                main_conn(f, s, h)
            end
        end
    end
    f
end

conn(f) = SmartWire.connect(host="127.0.0.1", port=f.port, database="D", user="u", password="p")
err(thunk) = try thunk(); nothing catch e; e end
SmartWire.DRAIN_SECONDS[] = DRAIN
@async (sleep(60); println(stderr, "FAILED: watchdog"); exit(1))

for round in 1:3
    f = fake(); c = conn(f)
    e = err(() -> SmartWire.query(c, "WRONGFRAME"))
    check(e isa SmartWire.SmartWireError && !c.closed, "round $round: the drain keeps the connection: $e")
    # The next statement starts at once, as an application does.
    r = SmartWire.query(c, "SELECT 42")
    check(r.rows == [["42"]], "round $round: the next statement returns its answer")
    sleep(0.5)                       # a late cancel task would run by now
    i42 = findfirst(==("seen SELECT 42"), f.events)
    late = count(==("cancel"), f.events[i42:end])
    check(late == 0, "round $round: no cancel may reach the next statement: $(f.events)")
    SmartWire.close(c)
end

if failures == 0
    println("ok cancel_resend_265")
else
    println(stderr, "$failures check(s) failed")
    exit(1)
end
