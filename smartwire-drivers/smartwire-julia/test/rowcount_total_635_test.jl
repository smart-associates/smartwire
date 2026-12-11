# Test for #635: for one query or execute of a text with several statements,
# the row count is the TOTAL of its INSERT, UPDATE and DELETE statements (owner
# rule, as the Go driver). A text with none of them keeps the last count (-1:
# a SELECT or DDL statement has no count). Before, update_count was the count
# of the LAST statement that had one, so "insert 3; update 2" gave 2.
#
# Offline: a loopback fake appliance with the frames of the live NPS 7.2 and
# 11.2 (one tag per statement, one 'Z' at the end).
# Run: julia --project=. test/rowcount_total_635_test.jl
include("../src/SmartWire.jl")
using .SmartWire
using Sockets

failures = 0
function check(ok::Bool, what::String)
    global failures
    println(ok ? "  ok   " : "  FAIL ", what)
    ok || (failures += 1)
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
    events::Vector{String}
end

sel5() = vcat(frame('T', vcat(UInt8[0, 1], cstr("A"), i32(23), UInt8[0, 4], i32(-1), [0x00])),
              frame('D', vcat(UInt8[0x80], i32(5), Vector{UInt8}("1"))), tagf("SELECT"))
function answer(f::Fake, sql::String)
    push!(f.events, "seen $sql")
    sql == "ins; upd; sel" && return vcat(tagf("INSERT 0 3"), tagf("UPDATE 2"), sel5(), frame('Z'))
    sql == "del; ins" && return vcat(tagf("DELETE 4"), tagf("INSERT 0 1"), frame('Z'))
    sql == "ddl; sel" && return vcat(tagf("CREATE TABLE"), sel5(), frame('Z'))
    sql == "upd" && return vcat(tagf("UPDATE 2"), frame('Z'))
    sql == "ins; err" && return vcat(tagf("INSERT 0 1"), errz("Divide by 0"))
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
@async (sleep(60); println(stderr, "FAILED: watchdog"); exit(1))

f = fake(); c = conn(f)
check(SmartWire.query(c, "ins; upd; sel").update_count == 5, "query: insert 3 + update 2 + select = 5")
check(SmartWire.execute(c, "ins; upd; sel") == 5, "execute: insert 3 + update 2 + select = 5")
check(SmartWire.execute(c, "del; ins") == 5, "execute: delete 4 + insert 1 = 5")
r = SmartWire.query_multi(c, "ins; upd; sel")
check([x.update_count for x in r] == [3, 2, -1], "query_multi keeps the count of each statement")
check(SmartWire.query(c, "ddl; sel").update_count == -1, "no DML: the last statement count stays (-1)")
check(SmartWire.execute(c, "ddl; sel") == 0, "execute with no DML gives 0")
check(SmartWire.execute(c, "upd") == 2, "one UPDATE keeps its count")
ex = try SmartWire.execute(c, "ins; err"); nothing catch err; err end
check(ex isa SmartWire.SmartWireError && occursin("Divide by 0", ex.msg), "an error in statement 2 throws")
SmartWire.close(c)
exit(failures == 0 ? 0 : 1)
