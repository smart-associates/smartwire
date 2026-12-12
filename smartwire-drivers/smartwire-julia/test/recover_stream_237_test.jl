# Test for the #237 review: a protocol or decode error between the send and
# 'Z' must never leave the rest of the answer unread. Before the guard the
# driver threw and kept the connection, so the NEXT call read the answer of
# the call before it (the #237 class).
#
# Rule (Python _recover_stream #188, C #153):
# - At a message boundary (a whole message of a type that does not belong
#   there, a decode error of a whole message): send the
#   cancel, drain to 'Z' within the drain deadline, keep the connection.
#   (#266) The 'x' parser abort is read whole and the server sends the rest
#   itself: the driver reads on to 'Z', with no cancel.
# - Inside a message (an unknown type byte): send the cancel FIRST, then close,
#   and say "; the connection is closed". Never a bare close while a
#   statement can run: NPS 7.2 restarts.
# - In both cases an open transaction becomes failed.
#
# Offline: a loopback fake appliance that also accepts the CancelRequest.
# Run: julia --project=. test/recover_stream_237_test.jl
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
errz(m) = vcat(frame('E', cstr("ERROR:  $m\n")), frame('Z'))
answer42() = vcat(frame('T', vcat(UInt8[0, 1], cstr("A"), i32(23), UInt8[0, 4], i32(-1), [0x00])),
                  frame('D', vcat(UInt8[0x80], i32(6), Vector{UInt8}("42"))), tagf("SELECT"), frame('Z'))

mutable struct Fake
    port::Int
    events::Vector{String}     # "seen <sql>", "cancel", "eof", in order
    main::Any                  # the socket of the session
    pending::Vector{UInt8}     # the rest of a stalled answer: sent after a cancel
end

function answer(f::Fake, sql::String)
    push!(f.events, "seen $sql")
    sql == "SELECT 42" && return answer42()
    sql == "BEGIN" && return vcat(tagf("BEGIN"), frame('Z'))
    sql == "ROLLBACK" && return vcat(tagf("ROLLBACK"), frame('Z'))
    # a whole message of a type that does not belong in a query answer
    sql == "WRONGFRAME" && return vcat(frame('K', vcat(i32(1), i32(2))), errz("wrong frame"))
    # (#1067) The same, but the statement still runs: the rest comes after a cancel.
    if sql == "WRONGFRAME_RUNS"
        f.pending = errz("Query was cancelled.")
        return frame('K', vcat(i32(1), i32(2)))
    end
    # the external-table parser abort: 'x', marker, 4 bytes; then 'E' and 'Z'
    sql == "PARSERABORT" && return vcat(UInt8['x', 0, 0, 0, 0], i32(0), errz("parser abort"))
    # a whole 'D' message whose body is too short for its bitmap: a decode error
    sql == "BADROW" && return vcat(frame('T', vcat(UInt8[0, 1], cstr("A"), i32(23), UInt8[0, 4], i32(-1), [0x00])),
                                   frame('D', UInt8[0x80, 0x00]), tagf("SELECT"), frame('Z'))
    # an unknown type byte: its framing is unknown, the position is lost
    sql == "UNKNOWN" && return vcat(UInt8['Q', 0, 0, 0, 0], Vector{UInt8}("junk"), errz("unknown"))
    # an external-table load request whose file name has no end (#115)
    sql == "LONGNAME" && return vcat(UInt8['l', 0, 0, 0, 0], zeros(UInt8, 4),
                                     fill(UInt8('A'), 2 * SmartWire.MAX_EXT_NAME))
    # "BEGIN; <bad>": the call opens a transaction, then the answer breaks
    sql == "BEGINBAD" && return vcat(tagf("BEGIN"), frame('K', vcat(i32(1), i32(2))), errz("wrong frame"))
    # an unload whose error record is read whole (EXTAB_ERROR), then 'E' and 'Z'
    if sql == "UNLOADERR"
        path = Vector{UInt8}(UNLOAD_PATH)
        u = vcat(UInt8['u', 0, 0, 0, 0], zeros(UInt8, 10 + 16), i32(length(path)), path)
        rec = vcat(i32(2), UInt8[0, 10], Vector{UInt8}("disk full!"), UInt8[0, 3], Vector{UInt8}("obj"))
        return vcat(u, UInt8['U', 0, 0, 0, 0], zeros(UInt8, 4), rec, errz("unload failed"))
    end
    startswith(lowercase(sql), "set ") && return vcat(tagf("SET VARIABLE"), frame('Z'))
    vcat(tagf("OK"), frame('Z'))
end

function main_conn(f::Fake, s, h)
    while true                    # handshake frames until CLIENT_DONE
        body = read(s, be32(h) - 4)
        ((Int(body[1]) << 8) | Int(body[2])) == 0x03E8 && break
        write(s, UInt8('N')); flush(s)
        h = read(s, 4)
    end
    write(s, vcat(UInt8['R'], i32(0), frame('K', vcat(i32(77), i32(88))), frame('Z'))); flush(s)
    f.main = s
    buf = UInt8[]
    while true
        i = findfirst(==(0x00), buf)
        if i === nothing
            more = try readavailable(s) catch; UInt8[] end
            if isempty(more)
                push!(f.events, "eof"); return
            end
            append!(buf, more); continue
        end
        if buf[1] != UInt8('P')
            buf = buf[2:end]          # the unload ack (four zero bytes)
            continue
        end
        sql = String(buf[6:i-1]); buf = buf[i+1:end]
        if sql == "ERREOF"
            # the server error, then the server ends the session
            write(s, frame('E', cstr("ERROR:  the real reason\n"))); flush(s)
            close(s); push!(f.events, "eof"); return
        end
        write(s, answer(f, sql)); flush(s)
    end
end

function fake()
    srv = listen(ip"127.0.0.1", 0)
    f = Fake(Int(getsockname(srv)[2]), String[], nothing, UInt8[])
    @async while true
        s = try accept(srv) catch; break end
        @async begin
            h = read(s, 4)
            if length(h) == 4 && be32(h) == 16
                read(s, 12); push!(f.events, "cancel")
                if !isempty(f.pending)
                    write(f.main, f.pending); flush(f.main); f.pending = UInt8[]
                end
                close(s)
            elseif length(h) == 4
                main_conn(f, s, h)
            end
        end
    end
    f
end

const UNLOAD_PATH = joinpath(mktempdir(), "sw237_unload.dat")
conn(f) = SmartWire.connect(host="127.0.0.1", port=f.port, database="D", user="u", password="p")
err(thunk) = try thunk(); nothing catch e; e end
emsg(e) = e isa SmartWire.SmartWireError ? e.msg : string(e)
is42(c) = try SmartWire.query(c, "SELECT 42").rows == [["42"]] catch; false end
SmartWire.DRAIN_SECONDS[] = 4.0
@async (sleep(90); println(stderr, "FAILED: watchdog"); exit(1))

# 1. At a message boundary: cancel, drain, keep the connection; the next
# query returns its OWN answer, never the rest of the last one.
for sql in ("WRONGFRAME", "BADROW")
    f = fake(); c = conn(f)
    e = err(() -> SmartWire.query(c, sql))
    check(e isa SmartWire.SmartWireError && !occursin("connection is closed", emsg(e)),
          "1 $sql: a protocol error that keeps the connection, got $(emsg(e))")
    # (#1067, contract 9.10.1) The complete answer is in the client's
    # buffers: the driver holds the cancel, reads to 'Z' and sends nothing.
    check(!("cancel" in f.events), "1 $sql: no cancel for an answer that is complete: $(f.events)")
    check(!c.closed && is42(c), "1 $sql: the next query must return its own answer (42)")
    SmartWire.close(c)
end
# 1a. The statement still runs after the bad message: the probe finds no
# byte, so the cancel goes out, and the drain reads the cancelled answer.
let f = fake(), c = conn(f)
    e = err(() -> SmartWire.query(c, "WRONGFRAME_RUNS"))
    check(e isa SmartWire.SmartWireError && !occursin("connection is closed", emsg(e)),
          "1a: a protocol error that keeps the connection, got $(emsg(e))")
    check("cancel" in f.events, "1a: the cancel is sent before the drain: $(f.events)")
    check(!c.closed && is42(c), "1a: the next query must return its own answer (42)")
    SmartWire.close(c)
end

# 1b. (#266) The 'x' parser abort is read whole, and the server sends the rest
# of the answer itself ('E' and 'Z'; after a failed load also the log-file
# exchange 'e'). The driver reads on to 'Z': no cancel is needed, the error
# is the server text, and the connection is kept.
f = fake(); c = conn(f)
e = err(() -> SmartWire.query(c, "PARSERABORT"))
check(e isa SmartWire.SmartWireError && occursin("parser abort", emsg(e)) &&
      !occursin("connection is closed", emsg(e)),
      "1b PARSERABORT: the server error, the connection kept, got $(emsg(e))")
check(!("cancel" in f.events), "1b PARSERABORT: no cancel: $(f.events)")
check(!c.closed && is42(c), "1b PARSERABORT: the next query must return its own answer (42)")
SmartWire.close(c)

# 2. Inside a message: the cancel first, then the close; the error says so,
# and the next call says that the connection is closed (never stale data).
f = fake(); c = conn(f)
e = err(() -> SmartWire.query(c, "UNKNOWN"))
check(e isa SmartWire.SmartWireError && endswith(emsg(e), "; the connection is closed"),
      "2: the error must say that the connection is closed, got $(emsg(e))")
sleep(0.3)
ic = findfirst(==("cancel"), f.events); ie = findfirst(==("eof"), f.events)
check(ic !== nothing && ie !== nothing && ic < ie, "2: the cancel must come before the close: $(f.events)")
e = err(() -> SmartWire.query(c, "SELECT 42"))
check(e isa SmartWire.SmartWireError && occursin("connection is closed", emsg(e)),
      "2: the next call must say connection is closed, got $(e === nothing ? "a result" : emsg(e))")

# 3. In a transaction: the drained connection has a FAILED transaction.
f = fake(); c = conn(f)
SmartWire.query(c, "BEGIN")
err(() -> SmartWire.query(c, "WRONGFRAME"))
e = err(() -> SmartWire.query(c, "SELECT 42"))
check(e isa SmartWire.SmartWireError && occursin("25P02", emsg(e)),
      "3: the next statement in the transaction must throw 25P02, got $(e === nothing ? "a result" : emsg(e))")
e = err(() -> SmartWire.query(c, "COMMIT"))
check(e isa SmartWire.SmartWireError && occursin("40000", emsg(e)), "3: COMMIT must throw 40000, got $(emsg(e))")
check(is42(c), "3: the session works after the rollback")
SmartWire.close(c)

# 4. An external-table file name over the cap (#115) inside a query: the
# position is lost, so the cancel comes first, then the close. Before the
# review the helper closed the socket itself, under the running statement.
f = fake(); c = conn(f)
e = err(() -> SmartWire.query(c, "LONGNAME"))
check(e isa SmartWire.SmartWireError && occursin("longer than", emsg(e)) &&
      count("the connection is closed", emsg(e)) == 1,
      "4: the over-cap name must close the connection, said once, got $(emsg(e))")
sleep(0.3)
ic = findfirst(==("cancel"), f.events); ie = findfirst(==("eof"), f.events)
check(ic !== nothing && ie !== nothing && ic < ie, "4: the cancel must come before the close: $(f.events)")

# 5. A server 'E' and then EOF: the error is the server text, and it says
# that the connection is closed (review SHOULD 2).
f = fake(); c = conn(f)
e = err(() -> SmartWire.query(c, "ERREOF"))
check(e isa SmartWire.SmartWireError && startswith(emsg(e), "ERROR:  the real reason") &&
      endswith(emsg(e), "; the connection is closed"),
      "5: the server text must survive the EOF, got $(emsg(e))")

# 6. An unload error record read whole is a message boundary: cancel, drain,
# keep the connection (review SHOULD 3).
f = fake(); c = conn(f)
e = err(() -> SmartWire.query(c, "UNLOADERR"))
check(e isa SmartWire.SmartWireError && occursin("external table unload failed: disk full! (obj)", emsg(e)),
      "6: the unload error, got $(emsg(e))")
check(!("cancel" in f.events), "6: no cancel for an answer that is complete (#1067): $(f.events)")
check(!c.closed && is42(c), "6: the connection is kept and the next query returns 42")
SmartWire.close(c)

# 7. The call opened a transaction and the answer broke: recover! sends
# ROLLBACK, and the error says so (review SHOULD 5).
f = fake(); c = conn(f)
e = err(() -> SmartWire.query(c, "BEGINBAD"))
check(e isa SmartWire.SmartWireError && endswith(emsg(e), "; the transaction is rolled back"),
      "7: the error must say that the transaction is rolled back, got $(emsg(e))")
check("seen ROLLBACK" in f.events && !c.in_tx && !c.tx_failed && is42(c),
      "7: ROLLBACK sent, no transaction left, the session works: $(f.events)")
SmartWire.close(c)

if failures == 0
    println("ok recover_stream_237")
else
    println(stderr, "$failures check(s) failed")
    exit(1)
end
