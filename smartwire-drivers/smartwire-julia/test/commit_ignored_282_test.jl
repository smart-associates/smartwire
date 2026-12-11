# Test for #282: NPS 7.2 and 11.2 answer the COMMIT of a transaction that the
# server aborted with the tag COMMIT and the NOTICE "transaction is aborted,
# COMMIT ignored; now accepting queries", and they roll back. The driver must
# throw "rolled back, not committed" (SQLSTATE 40000) with the notice text.
# The match is case-insensitive and binds to the tag of the same statement,
# so each COMMIT of a multi-statement text gets the check.
#
# Run: julia --project=. test/commit_ignored_282_test.jl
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
                  frame('D', vcat(UInt8[0x80], i32(6), Vector{UInt8}("42"))), tagf("SELECT"))

mutable struct Fake
    port::Int
    events::Vector{String}     # "seen <sql>", "cancel", "eof", "after-close <n> bytes"
    script::Dict{String,Any}   # sql => bytes to send, or (:close, bytes before the close)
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
        sql = String(buf[6:i-1]); buf = buf[i+1:end]
        push!(f.events, "seen $sql")
        a = get(f.script, sql, nothing)
        if a isa Tuple && a[1] == :close
            # The server reads the statement and the link is lost.
            write(s, a[2]); flush(s)
            close(s); push!(f.events, "eof"); return
        elseif a !== nothing
            write(s, a)
        elseif sql == "SELECT 42"
            write(s, vcat(answer42(), frame('Z')))
        elseif sql == "BEGIN"
            write(s, vcat(tagf("BEGIN"), frame('Z')))
        elseif sql == "ROLLBACK"
            write(s, vcat(tagf("ROLLBACK"), frame('Z')))
        elseif startswith(sql, "INSERT")
            write(s, vcat(tagf("INSERT 0 1"), frame('Z')))
        elseif startswith(lowercase(sql), "set ")
            write(s, vcat(tagf("SET VARIABLE"), frame('Z')))
        else
            write(s, vcat(tagf("OK"), frame('Z')))
        end
        flush(s)
    end
end

function fake(script=Dict{String,Any}())
    srv = listen(ip"127.0.0.1", 0)
    f = Fake(Int(getsockname(srv)[2]), String[], script)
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
SmartWire.DRAIN_SECONDS[] = 2.0
@async (sleep(120); println(stderr, "FAILED: watchdog"); exit(1))


const IGN = "NOTICE:  transaction is aborted, COMMIT ignored; now accepting queries\n"
notice(t) = frame('N', cstr(t))

# 1. COMMIT and COMMIT WORK answered with the notice: 40000 with the notice
# text, the transaction is over, the session works.
for (sql, n) in (("COMMIT", IGN), ("COMMIT WORK", IGN), ("commit", lowercase(IGN)),
                 ("COMMIT", "NOTICE:  Commit IGNORED\n"))
    local f, c, e
    f = fake(Dict{String,Any}(sql => vcat(notice(n), tagf("COMMIT"), frame('Z')))); c = conn(f)
    SmartWire.query(c, "BEGIN")
    e = err(() -> SmartWire.query(c, sql))
    check(e isa SmartWire.SmartWireError && occursin("40000", emsg(e)) &&
          occursin("rolled back, not committed", emsg(e)) && occursin(strip(n), emsg(e)),
          "1 $sql + $(repr(n)): 40000 with the notice, got $(e === nothing ? "success" : emsg(e))")
    check(!c.in_tx && !c.tx_failed && !c.closed && is42(c), "1 $sql: the transaction is over, the session works")
    SmartWire.close(c)
end

# 2. Multi-statement text: the notice of the COMMIT statement counts, also
# when the COMMIT is not the first statement.
for (sql, ans) in (("COMMIT; SELECT 42", vcat(notice(IGN), tagf("COMMIT"), answer42(), frame('Z'))),
                   ("INSERT INTO t VALUES (1); COMMIT", vcat(tagf("INSERT 0 1"), notice(IGN), tagf("COMMIT"), frame('Z'))))
    local f, c, e
    f = fake(Dict{String,Any}(sql => ans)); c = conn(f)
    SmartWire.query(c, "BEGIN")
    e = err(() -> SmartWire.query(c, sql))
    check(e isa SmartWire.SmartWireError && occursin("40000", emsg(e)) && occursin("COMMIT ignored", emsg(e)),
          "2 $sql: 40000, got $(e === nothing ? "success" : emsg(e))")
    SmartWire.close(c)
end

# 3. Controls: the notice binds to its own statement only, and other notices
# do not count.
for (sql, ans) in (("SELECT 42; COMMIT", vcat(notice(IGN), answer42(), tagf("COMMIT"), frame('Z'))),
                   ("COMMIT", vcat(notice("NOTICE:  some other notice\n"), tagf("COMMIT"), frame('Z'))),
                   ("COMMIT", vcat(tagf("COMMIT"), frame('Z'))))
    local f, c, e
    f = fake(Dict{String,Any}(sql => ans)); c = conn(f)
    SmartWire.query(c, "BEGIN")
    e = err(() -> SmartWire.query(c, sql))
    check(e === nothing && !c.in_tx, "3 $sql: success, got $(emsg(e))")
    SmartWire.close(c)
end

# 4. (review S3) The notice arrived, then the link was lost before the tag:
# the server rolled back, so 40000 with the notice, never 08007.
for sql in ("COMMIT", "INSERT INTO t VALUES (1); COMMIT")
    local f, c, e
    before = startswith(sql, "INSERT") ? vcat(tagf("INSERT 0 1"), notice(IGN)) : notice(IGN)
    f = fake(Dict{String,Any}(sql => (:close, before))); c = conn(f)
    SmartWire.query(c, "BEGIN")
    e = err(() -> SmartWire.query(c, sql))
    check(e isa SmartWire.SmartWireError && occursin("40000", emsg(e)) && occursin("COMMIT ignored", emsg(e)) &&
          !occursin("08007", emsg(e)),
          "4 $sql: notice then EOF gives 40000, got $(e === nothing ? "success" : emsg(e))")
end

# 5. (review N1) The notice after its COMMIT tag: at 'Z', before the next
# tag, and before an EOF.
for (sql, ans) in (("COMMIT", vcat(tagf("COMMIT"), notice(IGN), frame('Z'))),
                   ("COMMIT; SELECT 42", vcat(tagf("COMMIT"), notice(IGN), answer42(), frame('Z'))),
                   ("COMMIT", (:close, vcat(tagf("COMMIT"), notice(IGN)))))
    local f, c, e
    f = fake(Dict{String,Any}(sql => ans)); c = conn(f)
    SmartWire.query(c, "BEGIN")
    e = err(() -> SmartWire.query(c, sql))
    check(e isa SmartWire.SmartWireError && occursin("40000", emsg(e)) && occursin("COMMIT ignored", emsg(e)),
          "5 $sql $(ans isa Tuple ? "(EOF)" : ""): notice after the tag gives 40000, got $(e === nothing ? "success" : emsg(e))")
end

if failures == 0
    println("ok commit_ignored_282")
else
    println(stderr, "$failures check(s) failed")
    exit(1)
end
