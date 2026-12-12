# Test for #266: a failed local-file load must read the server's answer with
# the right framing, keep the connection, and put the server text in the error.
#
# Live facts (NPS 11.2, raw wire capture):
# - After the int32 EXTAB_ERROR status the server reads exactly 8 more bytes.
#   Every byte after them is read as a new command: the server answers
#   "FATAL 1: Socket command type g unknown" and ends the session. The old
#   frame (status + message + file name) was longer than 12 bytes.
# - With a 12-byte frame the server sends 'x' (marker + 4 bytes), then the
#   log-file exchange 'e' (directory, name, type, chunks to a zero length),
#   then 'E' "Transaction rolled back by client" and 'Z'. The session stays
#   usable.
#
# The fake appliance below plays those bytes. It reads exactly 12 bytes after
# the client version, and it treats any later byte that is not a query as a
# stray command (FATAL, then the close), as NPS does.
#
# Run: julia --project=. test/extab_load_fail_266_test.jl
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

const LOGDIR = mktempdir()
const MISSING = joinpath(mktempdir(), "sw266_missing.dat")
const ROLLED = "ERROR:  Transaction rolled back by client\n"

mutable struct Fake
    port::Int
    events::Vector{String}     # "seen <sql>", "frame <hex>", "cancel", "stray", "eof"
end

# The load request: 'l', marker, pad, the NUL-ended file name, host version,
# format, block size (the order ext_load_file reads).
load_request(path) = vcat(UInt8['l', 0, 0, 0, 0], zeros(UInt8, 4), cstr(path), i32(1), i32(0), i32(8192))

# The answer NPS 11.2 sends after a 12-byte EXTAB_ERROR frame.
function after_error()
    log = Vector{UInt8}("Load started ... Transaction rolled back by client\n")
    e = vcat(UInt8['e', 0, 0, 0, 1], i32(length(LOGDIR) + 1), cstr(LOGDIR), cstr("SW266_T.SWTEST"),
             i32(1), i32(length(log)), log, i32(0))
    vcat(UInt8['x', 0, 0, 0, 0], i32(0), e, frame('E', cstr(ROLLED)), frame('Z'))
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
    function take!(n)
        while length(buf) < n
            more = readavailable(s)
            isempty(more) && error("eof")
            append!(buf, more)
        end
        v = buf[1:n]; buf = buf[n+1:end]; v
    end
    try
        while true
            i = findfirst(==(0x00), buf)
            if !isempty(buf) && buf[1] != UInt8('P')
                # NPS reads a byte here as the next command: anything that is
                # not a query is a stray byte of the last frame.
                push!(f.events, "stray")
                write(s, vcat(UInt8['E'], zeros(UInt8, 4), i32(40), cstr("FATAL 1:  Socket command type unknown\n")))
                flush(s); close(s); push!(f.events, "eof"); return
            end
            if i === nothing
                more = try readavailable(s) catch; UInt8[] end
                if isempty(more)
                    push!(f.events, "eof"); return
                end
                append!(buf, more); continue
            end
            sql = String(buf[6:i-1]); buf = buf[i+1:end]
            push!(f.events, "seen $sql")
            if sql == "SELECT 42"
                write(s, answer42())
            elseif sql == "BEGIN"
                write(s, vcat(tagf("BEGIN"), frame('Z')))
            elseif sql == "ROLLBACK"
                write(s, vcat(tagf("ROLLBACK"), frame('Z')))
            elseif sql in ("LOAD", "LOADSILENT", "LOADBAD", "LOADDEAF")
                write(s, load_request(MISSING)); flush(s)
                take!(4)                                  # the client version
                fr = take!(12)                            # NPS reads exactly 12 bytes
                push!(f.events, "frame " * bytes2hex(fr))
                if sql == "LOADBAD"
                    # (review BLOCKER) 'x', then a 'Y' before any 'X' (a protocol
                    # error at a message boundary), then 'E' and 'Z'.
                    write(s, vcat(UInt8['x', 0, 0, 0, 0], i32(0), frame('Y', UInt8[1, 2, 3]),
                                  frame('E', cstr(ROLLED)), frame('Z')))
                elseif sql == "LOADDEAF"
                    # (review S1) A server that ignores every cancel.
                    while isopen(s)
                        sleep(0.05)
                    end
                elseif sql == "LOADSILENT"
                    # A server that waits for more bytes: only a cancel ends it.
                    t0 = time()
                    while !("cancel" in f.events) && time() - t0 < 15
                        sleep(0.05)
                    end
                    write(s, vcat(frame('E', cstr("ERROR:  Query was cancelled.\n")), frame('Z')))
                else
                    write(s, after_error())
                end
            elseif startswith(lowercase(sql), "set ")
                write(s, vcat(tagf("SET VARIABLE"), frame('Z')))
            else
                write(s, vcat(tagf("OK"), frame('Z')))
            end
            flush(s)
        end
    catch e
        push!(f.events, "eof")
    end
end

function fake()
    srv = listen(ip"127.0.0.1", 0)
    f = Fake(Int(getsockname(srv)[2]), String[])
    @async while true
        s = try accept(srv) catch; break end
        @async begin
            h = read(s, 4)
            if length(h) == 4 && be32(h) == 16
                read(s, 12); push!(f.events, "cancel"); close(s)
            elseif length(h) == 4
                main_conn(f, s, h)
            end
        end
    end
    f
end

conn(f) = SmartWire.connect(host="127.0.0.1", port=f.port, database="D", user="u", password="p")
err(thunk) = try thunk(); nothing catch e; e end
emsg(e) = e isa SmartWire.SmartWireError ? e.msg : string(e)
is42(c) = try SmartWire.query(c, "SELECT 42").rows == [["42"]] catch; false end
frames(f) = [e[7:end] for e in f.events if startswith(e, "frame ")]
SmartWire.DRAIN_SECONDS[] = 2.0
@async (sleep(90); println(stderr, "FAILED: watchdog"); exit(1))

# 1. A load from a missing file: the error has the local reason AND the
# server text, the frame is 12 bytes, no stray byte reaches the server, no
# cancel and no close are needed, and the session works after it.
f = fake(); c = conn(f)
e = err(() -> SmartWire.query(c, "LOAD"))
check(e isa SmartWire.SmartWireError, "1: the failed load must throw, got $(e === nothing ? "a result" : e)")
check(occursin("external table load failed", emsg(e)) && occursin("No such file or directory", emsg(e)),
      "1: the error must keep the local reason, got $(emsg(e))")
check(occursin("Transaction rolled back by client", emsg(e)),
      "1: the error must carry the server text, got $(emsg(e))")
fr = frames(f)
check(length(fr) == 1 && startswith(fr[1], "00000002"), "1: one EXTAB_ERROR frame of 12 bytes: $(f.events)")
check(!c.closed, "1: the connection must stay open: $(emsg(e))")
check(is42(c), "1: the next query must return its own answer (42): $(f.events)")
check(!("stray" in f.events) && !("eof" in f.events), "1: no stray byte and no close: $(f.events)")
check(!("cancel" in f.events), "1: no cancel is needed when the server answers: $(f.events)")
check(isfile(joinpath(LOGDIR, "SW266_T.SWTEST.nzlog")), "1: the log-file exchange is read with its own framing")
SmartWire.close(c)

# 2. Inside a transaction: the failed load fails the transaction, and the
# session still works after ROLLBACK.
f = fake(); c = conn(f)
SmartWire.query(c, "BEGIN")
err(() -> SmartWire.query(c, "LOAD"))
check(!c.closed && c.in_tx && c.tx_failed, "2: the transaction must be failed, the connection open")
e = err(() -> SmartWire.query(c, "SELECT 42"))
check(e isa SmartWire.SmartWireError && occursin("25P02", emsg(e)), "2: 25P02 after the failed load, got $(emsg(e))")
SmartWire.query(c, "ROLLBACK")
check(is42(c), "2: the session works after ROLLBACK")
SmartWire.close(c)

# 3. A server that does not answer the frame: the driver sends a cancel (never
# a close under the running statement), reads to 'Z' and keeps the session.
f = fake(); c = conn(f)
t0 = time()
e = err(() -> SmartWire.query(c, "LOADSILENT"))
check(e isa SmartWire.SmartWireError && occursin("No such file or directory", emsg(e)) &&
      occursin("Query was cancelled", emsg(e)),
      "3: the error must keep the local reason and the server text, got $(emsg(e))")
check("cancel" in f.events && !("eof" in f.events), "3: a cancel, never a close: $(f.events)")
check(!c.closed && is42(c), "3: the session works after the cancel")
check(time() - t0 < 10, "3: the cancel comes at the drain deadline")
SmartWire.close(c)

# 4. (review BLOCKER) The answer breaks after the failed load ('Y' before
# 'X'): the call fails with the load reason, the drain keeps the connection,
# and the recorded reason must not fail the next, healthy statement.
f = fake(); c = conn(f)
e = err(() -> SmartWire.query(c, "LOADBAD"))
check(e isa SmartWire.SmartWireError && occursin("No such file or directory", emsg(e)),
      "4: the error keeps the load reason, got $(emsg(e))")
check(!c.closed && c.ext_refused === nothing, "4: the connection is kept and the reason cleared")
check(is42(c), "4: the next SELECT 42 returns 42, not the old load error")
SmartWire.close(c)

# 5. (review S1) A server that ignores the cancels: a cancel at half the
# drain deadline, another at the full deadline, and then the close. Never a
# close before the cancels.
f = fake(); c = conn(f)
t0 = time()
e = err(() -> SmartWire.query(c, "LOADDEAF"))
el = time() - t0
check(e isa SmartWire.SmartWireError && occursin("No such file or directory", emsg(e)) &&
      occursin("did not end the failed load", emsg(e)) && occursin("the connection is closed", emsg(e)),
      "5: the error says why the connection is closed, got $(emsg(e))")
check(c.closed, "5: the connection is closed")
check(count(==("cancel"), f.events) >= 2, "5: two cancels before the close: $(f.events)")
check(1.8 <= el <= 8, "5: the close comes at the drain deadline ($(round(el; digits=1)) s)")

if failures == 0
    println("ok extab_load_fail_266")
else
    println(stderr, "$failures check(s) failed")
    exit(1)
end
