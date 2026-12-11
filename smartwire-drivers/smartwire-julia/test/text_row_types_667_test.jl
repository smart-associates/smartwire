# Test for #667: a query with no FROM (the text 'D' row path) gives the same
# BOOLEAN and VARBINARY value as the table path: "true"/"false" and the raw
# bytes. NPS sends t/f and the text X'00FF'. Before the fix the driver gave
# those texts as they came. Offline: a loopback fake appliance.
# Run: julia --project=. test/text_row_types_667_test.jl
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

# One text-row SELECT: cols = [(name, oid)], vals = the text of each column.
function textsel(cols, vals)
    t = vcat(UInt8[0, length(cols)], [vcat(cstr(n), i32(o), UInt8[0, 4], i32(-1), [0x00]) for (n, o) in cols]...)
    d = vcat(UInt8[reduce(|, [0x80 >> (i - 1) for i in 1:length(vals)])],
             [vcat(i32(4 + length(v)), Vector{UInt8}(v)) for v in vals]...)
    vcat(frame('T', t), frame('D', d), tagf("SELECT"), frame('Z'))
end

mutable struct Fake
    port::Int
    events::Vector{String}
end

function answer(f::Fake, sql::String)
    push!(f.events, "seen $sql")
    sql == "types" && return textsel([("B", 16), ("F", 16), ("VB", 2568), ("HL", 2569), ("E", 2568), ("T", 25)],
                                      ["t", "f", "X'00FF'", "X'0102'", "X''", "t"])
    sql == "bad" && return textsel([("VB", 2568)], ["00FF"])
    sql == "odd" && return textsel([("VB", 2568)], ["X'0'"])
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
r = SmartWire.query(c, "types")
row = r.rows[1]
check(row[1] == "true", "BOOLEAN t is \"true\" (got $(repr(row[1])))")
check(row[2] == "false", "BOOLEAN f is \"false\" (got $(repr(row[2])))")
check(codeunits(row[3]) == UInt8[0x00, 0xff], "VARBINARY X'00FF' is the bytes 00 ff")
check(codeunits(row[4]) == UInt8[0x01, 0x02], "hex literal X'0102' is the bytes 01 02")
check(row[5] == "", "VARBINARY X'' is the empty string")
check(row[6] == "t", "a text column \"t\" is unchanged")
SmartWire.close(c)
for k in ("bad", "odd")
    local cc = conn(f)
    ex = try SmartWire.query(cc, k); nothing catch err; err end
    check(ex isa SmartWire.SmartWireError && occursin("VARBINARY text is not X'..'", ex.msg),
          "malformed VARBINARY text ($k) throws")
    try SmartWire.close(cc) catch end
end
exit(failures == 0 ? 0 : 1)
