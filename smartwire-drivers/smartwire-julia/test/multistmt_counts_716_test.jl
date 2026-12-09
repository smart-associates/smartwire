# Test for #716: when statement k of a multi-statement text fails, the error
# says which statement failed, how many statements ran and their rows, and the
# commit state. The caller reads the message, not the `results` field.
#
# Commit rule: "committed" only when the session was in autocommit before the
# text and still is, and the failure is a normal statement error. "not
# committed" only when a transaction is open or aborted and the text has no
# COMMIT. Text with COMMIT/ROLLBACK/ABORT/END/BEGIN, text that cannot be split,
# a lost connection and a failure of statement 1 keep the plain error.
# Offline: a loopback fake appliance (the frames of tx_state_237_test.jl).
# Run: julia --project=. test/multistmt_counts_716_test.jl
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
    cut::Bool                 # answer one tag, then drop the link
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
        if f.cut && !isempty(out)
            return out    # no 'Z': serve closes the socket
        end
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
    while true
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
        out = answer(f, sql)
        write(s, out); flush(s)
        f.cut && (close(s); return)
    end
end

function fake()
    srv = listen(ip"127.0.0.1", 0)
    f = Fake(Int(getsockname(srv)[2]), String[], false, false, String[], String[], false, false)
    @async while true
        s = try accept(srv) catch; break end
        @async serve(f, s)
    end
    f
end

conn(f) = SmartWire.connect(host="127.0.0.1", port=f.port, database="D", user="u", password="p")
err(thunk) = try thunk(); nothing catch e; e end
emsg(e) = e isa SmartWire.SmartWireError ? e.msg : string(e)
SERVER = "ERROR:  relation does not exist SWTEST.ADMIN.NOSUCH"
# plain: the server text and nothing about counts or commit state
plain(e) = e isa SmartWire.SmartWireError && emsg(e) == SERVER

@async (sleep(60); println(stderr, "FAILED: watchdog"); exit(1))

# 1. Autocommit: statement 3 fails after 1 + 1 rows. The rows are committed.
f = fake(); c = conn(f)
e = err(() -> SmartWire.query_multi(c, "insert into T values (1); insert into T values (2); select * from nosuch"))
m = emsg(e)
check(e isa SmartWire.SmartWireError && length(e.results) == 2, "1: results of 1..2 kept: $e")
check(occursin("statement 3 failed", m) && occursin("statements 1-2 ran (2 rows)", m) &&
      occursin("are committed", m) && occursin("relation does not exist", m),
      "1: names k, count, rows and committed: $m")
check(length(f.stored) == 2, "1: the fake really stored the rows: $(f.stored)")

# 1b. One statement ran: singular words.
e = err(() -> SmartWire.query_multi(c, "insert into T values (3); select * from nosuch"))
check(occursin("statement 2 failed", emsg(e)) && occursin("statement 1 ran (1 row) and is committed", emsg(e)),
      "1b: singular wording: $(emsg(e))")

# 2. Inside a transaction: not committed, aborted. No claim of "committed".
SmartWire.query(c, "begin")
e = err(() -> SmartWire.query_multi(c, "insert into T values (4); insert into T values (5); select * from nosuch"))
m = emsg(e)
check(occursin("statement 3 failed", m) && occursin("(2 rows)", m) &&
      occursin("not committed, the transaction is aborted", m) && !occursin("are committed", m),
      "2: transaction says not committed: $m")
SmartWire.query(c, "rollback")
check(length(f.stored) == 3, "2: the rows of the open transaction are not stored")

# 3. Statement 1 fails: the plain error.
e = err(() -> SmartWire.query_multi(c, "select * from nosuch; insert into T values (6)"))
check(plain(e), "3: first statement failure keeps the plain error: $(emsg(e))")

# 4. No claim for text with COMMIT / ROLLBACK / ABORT / END / BEGIN.
for (i, txt) in enumerate(("insert into T values (7); commit; select * from nosuch",
                           "insert into T values (7); rollback; select * from nosuch",
                           "insert into T values (7); abort; select * from nosuch",
                           "insert into T values (7); end; select * from nosuch",
                           "insert into T values (7); begin; select * from nosuch",
                           "begin; insert into T values (7); select * from nosuch"))
    local e = err(() -> SmartWire.query_multi(c, txt))
    check(plain(e), "4.$i: text with a transaction word keeps the plain error: $(emsg(e)) for $txt")
    c.in_tx && SmartWire.query(c, "rollback")
end

# 5. A text that cannot be split (unterminated quote): the plain error.
e = err(() -> SmartWire.query_multi(c, "insert into T values ('a); select * from nosuch"))
check(plain(e), "5: unsplittable text keeps the plain error: $(emsg(e))")

# 6. COMMIT ignored (the server aborted the transaction behind the driver):
# the error says rolled back, never "committed".
SmartWire.query(c, "begin")
f.aborted = true
e = err(() -> SmartWire.query(c, "commit"))
check(e isa SmartWire.SmartWireError && !occursin("are committed", emsg(e)) &&
      !occursin("statement", emsg(e)), "6: commit ignored: $(emsg(e))")

# 7. The link drops after statement 1: no claim.
f7 = fake(); c7 = conn(f7)
f7.cut = true
e = err(() -> SmartWire.query_multi(c7, "insert into T values (8); insert into T values (9); select * from nosuch"))
check(e !== nothing && !occursin("committed", emsg(e)) && !occursin("statements 1-", emsg(e)),
      "7: a lost link makes no commit claim: $(emsg(e))")

# 8. Success is unchanged.
f8 = fake(); c8 = conn(f8)
rs = SmartWire.query_multi(c8, "insert into T values (1); insert into T values (2)")
check(length(rs) == 2, "8: success gives 2 results")

SmartWire.close(c); SmartWire.close(c8)
if failures == 0
    println("ok multistmt_counts_716")
else
    println(stderr, "$failures check(s) failed")
    exit(1)
end
