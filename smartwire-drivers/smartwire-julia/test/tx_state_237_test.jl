# Test for #237 (the #153 defect class): transaction state, empty SQL and
# multi-statement results.
#
# NPS sends ReadyForQuery 'Z' with NO transaction-status byte. After an error
# inside a transaction, NPS answers every later statement with a NOTICE and the
# tag "*ABORT STATE*" (no error), and it answers COMMIT with the tag "COMMIT"
# while it rolls back. The driver must keep the state itself: every statement
# after the error throws (SQLSTATE 25P02), and COMMIT throws ("rolled back, not
# committed", SQLSTATE 40000). Empty or blank SQL is refused before the send.
# A multi-statement string gives one result per statement (query_multi), and
# query never mixes rows of two statements under one column list.
#
# Offline: a loopback fake appliance answers with the frames that NPS 7.2 and
# NPS 11.2 sent live (captured 2026-12-08), and it keeps the NPS transaction
# rules, so a COMMIT that reads as success here would also lose data on NPS.
# Run: julia --project=. test/tx_state_237_test.jl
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
# Server frames: type, 4-byte marker, int32 length (body only), body.
frame(t::Char, body::Vector{UInt8}=UInt8[]) = vcat(UInt8[UInt8(t), 0, 0, 0, 0], i32(length(body)), body)
tagf(t) = frame('C', cstr(t))
rowdesc(name) = frame('T', vcat(UInt8[0, 1], cstr(name), i32(23), UInt8[0, 4], i32(-1), [0x00]))
datarow(v) = frame('D', vcat(UInt8[0x80], i32(length(v) + 4), Vector{UInt8}(v)))

# A fake appliance with the NPS transaction rules. `seen` lists every SQL
# text that reached the server; `stored` is the committed table content.
mutable struct Fake
    port::Int
    seen::Vector{String}
    in_tx::Bool
    aborted::Bool
    pending::Vector{String}   # rows inserted in the open transaction
    stored::Vector{String}    # committed rows
    commit_fails::Bool        # answer the next COMMIT with an error
end

function answer(f::Fake, sql::String)
    push!(f.seen, sql)
    out = UInt8[]
    stmts = filter(!isempty, strip.(split(sql, ';')))
    if isempty(stmts)
        # live: "" and "   " give 'I' (length 1, one NUL) then 'Z'; ";" gives 'Z'
        isempty(strip(sql)) && append!(out, frame('I', [0x00]))
        return vcat(out, frame('Z'))
    end
    for st in stmts
        u = uppercase(st)
        if startswith(u, "SET ")
            append!(out, tagf("SET VARIABLE")); continue
        end
        if f.aborted
            if startswith(u, "ROLLBACK") || startswith(u, "COMMIT")
                append!(out, frame('N', cstr(startswith(u, "COMMIT") ?
                    "NOTICE:  transaction is aborted, COMMIT ignored; now accepting queries\n" :
                    "NOTICE:  transaction block ended, now accepting queries\n")))
                append!(out, tagf(startswith(u, "COMMIT") ? "COMMIT" : "ROLLBACK"))
                f.in_tx = false; f.aborted = false; empty!(f.pending)
            else
                append!(out, frame('N', cstr("NOTICE:  current transaction is aborted, queries ignored until end of transaction block\n")))
                append!(out, tagf("*ABORT STATE*"))
            end
            continue
        end
        if startswith(u, "BEGIN")
            f.in_tx = true; append!(out, tagf("BEGIN"))
        elseif startswith(u, "COMMIT") && f.commit_fails
            f.commit_fails = false
            append!(out, frame('E', cstr("ERROR:  commit failed\n")))
            break
        elseif startswith(u, "COMMIT")
            append!(f.stored, f.pending); empty!(f.pending)
            f.in_tx = false; append!(out, tagf("COMMIT"))
        elseif startswith(u, "ROLLBACK")
            empty!(f.pending); f.in_tx = false; append!(out, tagf("ROLLBACK"))
        elseif occursin("NOSUCH", u) || occursin("1/0", u)
            append!(out, frame('E', cstr("ERROR:  relation does not exist SWTEST.ADMIN.NOSUCH\n")))
            f.in_tx && (f.aborted = true)
            break    # live: the server runs nothing after the failed statement
        elseif startswith(u, "INSERT")
            push!(f.in_tx ? f.pending : f.stored, st)
            append!(out, tagf("INSERT 0 1"))
        elseif (m = match(r"^SELECT (\d+) AS (\w+)$", u)) !== nothing
            append!(out, frame('P', UInt8[0]))
            append!(out, vcat(rowdesc(m.captures[2]), datarow(m.captures[1]), tagf("SELECT")))
        elseif u == "SELECT COUNT(*)"
            append!(out, vcat(rowdesc("COUNT"), datarow(string(length(f.stored))), tagf("SELECT")))
        else
            append!(out, tagf(split(u)[1]))
        end
    end
    vcat(out, frame('Z'))
end

function serve(f::Fake, s)
    h = read(s, 4)
    while true                    # handshake frames until CLIENT_DONE (0x03E8)
        body = read(s, be32(h) - 4)
        ((Int(body[1]) << 8) | Int(body[2])) == 0x03E8 && break
        write(s, UInt8('N')); flush(s)
        h = read(s, 4)
    end
    write(s, vcat(UInt8['R'], i32(0), frame('K', vcat(i32(7), i32(9))), frame('Z'))); flush(s)
    buf = UInt8[]
    while true
        i = findfirst(==(0x00), buf)
        if i === nothing
            more = try readavailable(s) catch; UInt8[] end
            isempty(more) && return
            append!(buf, more); continue
        end
        sql = String(buf[6:i-1]); buf = buf[i+1:end]
        write(s, answer(f, sql)); flush(s)
    end
end

function fake()
    srv = listen(ip"127.0.0.1", 0)
    f = Fake(Int(getsockname(srv)[2]), String[], false, false, String[], String[], false)
    @async while true
        s = try accept(srv) catch; break end
        @async serve(f, s)
    end
    f
end

conn(f) = SmartWire.connect(host="127.0.0.1", port=f.port, database="D", user="u", password="p")
err(thunk) = try thunk(); nothing catch e; e end
emsg(e) = e isa SmartWire.SmartWireError ? e.msg : string(e)
user_seen(f) = filter(s -> !startswith(lowercase(s), "set "), f.seen)

@async (sleep(60); println(stderr, "FAILED: watchdog"); exit(1))

# 1. The issue's steps: begin; failing select; insert; select; commit.
f = fake(); c = conn(f)
SmartWire.query(c, "begin")
e = err(() -> SmartWire.query(c, "select * from SW237_JL_nosuch"))
check(e isa SmartWire.SmartWireError, "1: the failing select must throw, got $e")
e = err(() -> SmartWire.execute(c, "insert into SW237_JL_T values (1,'a')"))
check(e isa SmartWire.SmartWireError && occursin("25P02", emsg(e)),
      "1: an insert in the failed transaction must throw 25P02, got $e")
e = err(() -> SmartWire.query(c, "select 99 as a"))
check(e isa SmartWire.SmartWireError && occursin("25P02", emsg(e)),
      "1: a select in the failed transaction must throw 25P02, got $e")
check(!any(s -> occursin("insert", s) || occursin("99", s), user_seen(f)),
      "1: statements of a failed transaction must not be sent: $(user_seen(f))")
e = err(() -> SmartWire.query(c, "commit"))
check(e isa SmartWire.SmartWireError && occursin("40000", emsg(e)) && occursin("rolled back", emsg(e)),
      "1: COMMIT of a failed transaction must throw 40000 (rolled back), got $e")
check(last(user_seen(f)) == "ROLLBACK",
      "1: the driver must send ROLLBACK in place of the COMMIT: $(user_seen(f))")
# the transaction is over: the session works again, and the row is not stored
check(SmartWire.query(c, "select 7 as a").rows == [["7"]],
      "1: after the failed COMMIT the session must work again")
check(SmartWire.query(c, "select count(*)").rows == [["0"]], "1: no row is stored")

# 2. ROLLBACK is let through in a failed transaction and ends it.
SmartWire.query(c, "begin")
err(() -> SmartWire.query(c, "select 1/0"))
SmartWire.query(c, "rollback")
check(SmartWire.query(c, "select 8 as a").rows == [["8"]], "2: ROLLBACK must end the failed transaction")

# 3. A failed transaction the driver did not see (the "*ABORT STATE*" tag) is
# never a success: the fake aborts the transaction behind the driver's back.
SmartWire.query(c, "begin")
f.aborted = true
e = err(() -> SmartWire.query(c, "insert into SW237_JL_T values (2,'b')"))
check(e isa SmartWire.SmartWireError && occursin("25P02", emsg(e)),
      "3: the tag *ABORT STATE* must throw 25P02, got $e")
e = err(() -> SmartWire.query(c, "commit"))
check(e isa SmartWire.SmartWireError && occursin("40000", emsg(e)), "3: the COMMIT after *ABORT STATE* must throw 40000, got $e")
check(SmartWire.query(c, "select count(*)").rows == [["0"]], "3: no row is stored")

# 4. An error in a multi-statement string that opens a transaction.
e = err(() -> SmartWire.query(c, "begin; select * from SW237_JL_nosuch; select 5 as a"))
check(e isa SmartWire.SmartWireError, "4: the failing statement must throw, got $e")
e = err(() -> SmartWire.query(c, "select 5 as a"))
check(e isa SmartWire.SmartWireError && occursin("25P02", emsg(e)), "4: the transaction that BEGIN opened is failed, got $e")
SmartWire.query(c, "rollback")

# 5. A good transaction still commits, and its count is right.
SmartWire.query(c, "begin")
check(SmartWire.execute(c, "insert into SW237_JL_T values (3,'c')") == 1, "5: insert count 1")
SmartWire.query(c, "commit")
check(SmartWire.query(c, "select count(*)").rows == [["1"]], "5: the committed row is stored")

# 6. Empty and blank SQL: refused, nothing sent, the next answers are right.
nseen = length(f.seen)
for blank in ("", "   ", "\n\t ")
    local e = err(() -> SmartWire.query(c, blank))
    check(e isa SmartWire.SmartWireError && occursin("empty", emsg(e)), "6: blank SQL $(repr(blank)) must throw, got $e")
end
check(length(f.seen) == nseen, "6: blank SQL must not be sent: $(f.seen[nseen+1:end])")
check(SmartWire.query(c, "select 1 as a").rows == [["1"]], "6: select 1 after blank SQL")
check(SmartWire.query(c, "select 2 as a").rows == [["2"]], "6: select 2 after blank SQL")
# The server's own 'I' answer (a comment-only text) must keep the stream in step.
f2 = fake(); c2 = conn(f2)
r = SmartWire.query(c2, ";")
check(isempty(r.columns) && isempty(r.rows), "6: ';' gives an empty result")
# run_query is the wire layer below the blank guard: the server answers 'I'.
e = err(() -> SmartWire.run_query(c2, ""))
check(e === nothing, "6: the server's 'I' answer must not fail: $e")
check(SmartWire.query(c2, "select 3 as a").rows == [["3"]], "6: the 'I' answer must be read to 'Z'")

# 7. Multi-statement strings.
r = SmartWire.query(c, "select 1 as a; select 2 as b")
check(r.columns == [("B", Int32(23))] && r.rows == [["2"]],
      "7: query gives the LAST row result, never rows under a mixed column list: $(r.columns) $(r.rows)")
rs = SmartWire.query_multi(c, "select 1 as a; select 2 as b")
check(length(rs) == 2 && rs[1].columns == [("A", Int32(23))] && rs[1].rows == [["1"]] &&
      rs[2].columns == [("B", Int32(23))] && rs[2].rows == [["2"]],
      "7: query_multi gives one result per statement: $rs")
e = err(() -> SmartWire.query_multi(c, "select 1 as a; select 1/0; select 3 as c"))
check(e isa SmartWire.SmartWireError && length(e.results) == 1 && e.results[1].rows == [["1"]],
      "7: an error in the middle throws and keeps the results before it: $e")
check(SmartWire.query(c, "select 4 as a").rows == [["4"]], "7: the connection stays in step")
r = SmartWire.query(c, "insert into SW237_JL_T values (4,'d'); select 9 as a")
check(r.rows == [["9"]] && r.update_count == 1, "7: the row result and the last count: $r")

# 8. The server answers COMMIT itself with an error: the driver sends ROLLBACK,
# so client and server agree that the transaction is over.
SmartWire.query(c, "begin")
f.commit_fails = true
e = err(() -> SmartWire.query(c, "commit"))
check(e isa SmartWire.SmartWireError && occursin("commit failed", emsg(e)) && occursin("rolled back", emsg(e)),
      "8: a failed COMMIT must throw and say rolled back, got $e")
check(last(user_seen(f)) == "ROLLBACK", "8: the driver must send ROLLBACK after the failed COMMIT: $(user_seen(f))")
check(!c.in_tx && !c.tx_failed, "8: no transaction is open after the ROLLBACK")
check(SmartWire.query(c, "select 6 as a").rows == [["6"]], "8: the session works")

# 9. #188 drain: a statement cancelled inside a transaction aborts the
# transaction on NPS. The drain must mark it failed, so the next statement
# throws 25P02 and COMMIT throws 40000 (the Ruby Timeout case of the issue).
srv9 = listen(ip"127.0.0.1", 0)
t9 = @async accept(srv9)
c9 = SmartWire.Connection(connect(ip"127.0.0.1", Int(getsockname(srv9)[2])), C_NULL, C_NULL,
                          "h", "D", "u", nothing, nothing, false)
s9 = fetch(t9)
c9.in_tx = true
write(s9, vcat(frame('E', cstr("ERROR:  Query was cancelled.\n")), frame('Z'))); flush(s9)
why = SmartWire.drain_cancelled!(c9, 2.0; resend=false)
check(why === nothing && c9.tx_failed, "9: the drain must mark the transaction failed: why=$why tx_failed=$(c9.tx_failed)")
e = err(() -> SmartWire.query(c9, "select 1 as a"))
check(e isa SmartWire.SmartWireError && occursin("25P02", emsg(e)), "9: the next statement must throw 25P02, got $e")
close(s9); close(srv9); SmartWire.close_now(c9)

# 10. first_keyword_is: comments, ';' and case; no false match on a prefix.
fk = SmartWire.first_keyword_is
check(fk("  -- x\n /* y */ ; rollback", "ROLLBACK") && fk("Commit Work", "COMMIT") &&
      !fk("commits", "COMMIT") && !fk("commit_x", "COMMIT") && !fk("select 1; commit", "COMMIT") &&
      !fk("-- only a comment", "COMMIT") && !fk("/* open", "COMMIT") && fk("é;commit", "COMMIT") == false,
      "10: first_keyword_is")

SmartWire.close(c); SmartWire.close(c2)
if failures == 0
    println("ok tx_state_237")
else
    println(stderr, "$failures check(s) failed")
    exit(1)
end
