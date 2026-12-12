# Test for #253: COMMIT as SQL text must never read as committed when the
# server did not commit, and a lost connection during COMMIT must never read
# as "rolled back".
#
# - The server answers a COMMIT statement with the tag ROLLBACK: SQLSTATE
#   40000 "rolled back, not committed". Also for COMMIT WORK, and for a
#   COMMIT that is not the first statement of the text. A ROLLBACK statement
#   with the tag ROLLBACK stays a success.
# - The connection is lost after the server read COMMIT and before its tag:
#   "commit outcome unknown", SQLSTATE 08007, never "rolled back", and the
#   driver writes nothing more on that socket.
# - The COMMIT tag arrived and then the connection was lost: the transaction
#   is committed. A text that is only COMMIT returns (with a warning).
#
# Offline: a loopback fake appliance. Live NPS never sends the tag ROLLBACK
# for a short query (live fact, PRs #272 and #279), and a close under a
# running COMMIT is not safe on NPS 7.2 (#188).
# Run: julia --project=. test/commit_text_253_test.jl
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

# 1. The tag ROLLBACK answers a COMMIT statement: 40000, the transaction is
# over, and the session works.
for sql in ("COMMIT", "COMMIT WORK", "commit", "/* c */ COMMIT", "INSERT INTO t VALUES (1); COMMIT")
    local f, c, e
    rb = startswith(sql, "INSERT") ? vcat(tagf("INSERT 0 1"), tagf("ROLLBACK"), frame('Z')) :
                                     vcat(tagf("ROLLBACK"), frame('Z'))
    f = fake(Dict{String,Any}(sql => rb)); c = conn(f)
    SmartWire.query(c, "BEGIN")
    e = err(() -> SmartWire.query(c, sql))
    check(e isa SmartWire.SmartWireError && occursin("40000", emsg(e)) &&
          occursin("rolled back, not committed", emsg(e)),
          "1 $sql answered ROLLBACK: 40000, got $(e === nothing ? "success" : emsg(e))")
    check(!c.in_tx && !c.tx_failed && !c.closed, "1 $sql: the transaction is over, the connection open")
    check(is42(c), "1 $sql: the session works")
    SmartWire.close(c)
end

# 2. Controls: a ROLLBACK statement, and "COMMIT; ROLLBACK" (the ROLLBACK tag
# answers the ROLLBACK statement), and a normal COMMIT, all succeed.
f = fake(Dict{String,Any}("COMMIT; ROLLBACK" => vcat(tagf("COMMIT"), tagf("ROLLBACK"), frame('Z')),
                          "COMMIT" => vcat(tagf("COMMIT"), frame('Z')),
                          "COMMIT; /* a /* b */ */ ROLLBACK" => vcat(tagf("COMMIT"), tagf("ROLLBACK"), frame('Z'))))
c = conn(f)
for sql in ("ROLLBACK", "COMMIT; ROLLBACK", "COMMIT", "COMMIT; /* a /* b */ */ ROLLBACK")
    SmartWire.query(c, "BEGIN")
    e = err(() -> SmartWire.query(c, sql))
    check(e === nothing && !c.in_tx, "2 $sql: success, got $(emsg(e))")
end
SmartWire.close(c)

# 3. The link is lost after the server read COMMIT: 08007, never "rolled
# back", and nothing more is written on that socket.
for sql in ("COMMIT", "COMMIT WORK", "INSERT INTO t VALUES (1); COMMIT")
    local f, c, e
    f = fake(Dict{String,Any}(sql => (:close, UInt8[]))); c = conn(f)
    SmartWire.query(c, "BEGIN")
    e = err(() -> SmartWire.query(c, sql))
    check(e isa SmartWire.SmartWireError && occursin("commit outcome unknown", emsg(e)) &&
          occursin("08007", emsg(e)) && !occursin("rolled back", emsg(e)),
          "3 $sql lost: 08007 and no rollback claim, got $(e === nothing ? "success" : emsg(e))")
    check(c.closed, "3 $sql: the connection is closed")
    seen = filter(x -> startswith(x, "seen "), f.events)
    check(last(seen) == "seen $sql", "3 $sql: nothing sent after the COMMIT: $(f.events)")
end

# 3b. The link is lost after the INSERT tag of "INSERT; COMMIT": the COMMIT
# statement has no answer yet, so the outcome is unknown too.
sql = "INSERT INTO t VALUES (1); COMMIT"
f = fake(Dict{String,Any}(sql => (:close, tagf("INSERT 0 1")))); c = conn(f)
SmartWire.query(c, "BEGIN")
e = err(() -> SmartWire.query(c, sql))
check(e isa SmartWire.SmartWireError && occursin("08007", emsg(e)), "3b: 08007, got $(emsg(e))")

# 3c. Control: a lost link during a statement that is not a COMMIT is not
# "commit outcome unknown".
f = fake(Dict{String,Any}("INSERT INTO t VALUES (1)" => (:close, UInt8[]))); c = conn(f)
SmartWire.query(c, "BEGIN")
e = err(() -> SmartWire.query(c, "INSERT INTO t VALUES (1)"))
check(e isa SmartWire.SmartWireError && !occursin("08007", emsg(e)), "3c: no 08007, got $(emsg(e))")

# 4. The COMMIT tag arrived, then the link was lost: committed.
f = fake(Dict{String,Any}("COMMIT" => (:close, tagf("COMMIT")))); c = conn(f)
SmartWire.query(c, "BEGIN")
e = err(() -> SmartWire.query(c, "COMMIT"))
check(e === nothing, "4 a single COMMIT with its tag is committed: success, got $(emsg(e))")
check(c.closed && !c.in_tx, "4 the connection is closed, no transaction left")
sql = "COMMIT; SELECT 42"
f = fake(Dict{String,Any}(sql => (:close, tagf("COMMIT")))); c = conn(f)
SmartWire.query(c, "BEGIN")
e = err(() -> SmartWire.query(c, sql))
check(e isa SmartWire.SmartWireError && !occursin("08007", emsg(e)) &&
      occursin("committed", emsg(e)) && !occursin("not committed", emsg(e)),
      "4 COMMIT; SELECT: the error says that the COMMIT completed, got $(emsg(e))")

# 5. statement_heads: the first word of each statement.
H = SmartWire.statement_heads
check(H("COMMIT") == ["COMMIT"], "5 single")
check(H(" insert into t values ('a;b'); commit work ;") == ["INSERT", "COMMIT"], "5 quote with ;")
check(H("-- x; y\nCOMMIT; /* a /* ; */ ; */ ROLLBACK") == ["COMMIT", "ROLLBACK"], "5 comments, nested")
check(H("SELECT \"a;b\"; ;; COMMIT") == ["SELECT", "COMMIT"], "5 quoted identifier, empty statements")
check(H("SELECT 'open") === nothing, "5 unterminated quote")
# (review N2) The body of a procedure is one unit: tag k still answers
# statement k.
proc = "CREATE OR REPLACE PROCEDURE p() RETURNS INT LANGUAGE NZPLSQL AS BEGIN_PROC " *
       "DECLARE s varchar; BEGIN s := 'it''s; x'; -- don't\n RETURN 1; END; end_proc; COMMIT"
check(H(proc) == ["CREATE", "COMMIT"], "5 BEGIN_PROC body: $(repr(H(proc)))")
check(H("CREATE PROCEDURE p() AS BEGIN_PROC BEGIN END;") === nothing, "5 BEGIN_PROC with no END_PROC")
# (review N3) One comment grammar: first_keyword_is nests as statement_heads.
check(SmartWire.first_keyword_is("/* a /* b */ */ COMMIT", "COMMIT"), "5 nested comment before COMMIT")
check(!SmartWire.first_keyword_is("/* a /* b */ COMMIT", "COMMIT"), "5 unterminated nested comment")

if failures == 0
    println("ok commit_text_253")
else
    println(stderr, "$failures check(s) failed")
    exit(1)
end
