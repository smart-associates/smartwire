# Test for #1002: NCHAR, NVARCHAR, JSON, JSONB and JSONPATH values and the
# values of text-format rows ('D') are UTF-8 on the wire. Bytes that are not
# valid UTF-8 must fail the call with SQLSTATE 22021 and the column name. The
# driver reads the whole answer first (no cancel, no close under a running
# query: NPS 7.2 restarts), so the connection stays usable. Never a
# replacement character, and never the invalid bytes in a String in silence.
# Coordinator rule (decode-error rule): a decode error does not mark the
# transaction failed, unless the server also sent an error. A row that a
# stream dropped after its early end never raises.
# The unknown dbos type 18 decodes through char_varchar_encoding, like CHAR
# and VARCHAR (NPS sends untyped literals in the database encoding).
# Run: julia --project=. test/utf8_strict_1002_test.jl
include("../src/SmartWire.jl")
using .SmartWire
include("fake_nps_816.jl")

@async (sleep(180); println(stderr, "FAILED: watchdog"); exit(1))

# '€uro Š ž œ Ÿ' in LATIN9: not valid UTF-8.
const L9 = UInt8[0xA4, 0x75, 0x72, 0x6F, 0x20, 0xA6, 0x20, 0xB8, 0x20, 0xBD, 0x20, 0xBE]
const AS_L9 = "€uro Š ž œ Ÿ"
const CAFE = "café ż €"
const BAD_SEQS = [(L9, "LATIN9 bytes"), (UInt8[0xC0, 0x80], "overlong"),
                  (UInt8[0xED, 0xA0, 0x80], "surrogate"), (UInt8[0x61, 0xE2, 0x82], "cut sequence"),
                  (UInt8[0xFF], "byte FF")]

# ---- 1. dbos_decode: each UTF-8 type -----------------------------------------
function one(t, bytes, enc; flen=length(bytes))
    payload = vcat(reinterpret(UInt8, [htol(UInt16(length(bytes) + 2))]), bytes)
    d = SmartWire.DbosDesc(0, 0, 1, Int32[t], Int32[flen], Int32[0], Int32[0], Bool[false])
    body = vcat(reinterpret(UInt8, [hton(Int32(length(payload)))]), payload)
    SmartWire.dbos_decode(d, body, 1, enc)[1]
end
const WIDE = [(SmartWire.T_NCHAR, "NCHAR"), (SmartWire.T_NVARCHAR, "NVARCHAR"),
              (SmartWire.T_JSON, "JSON"), (SmartWire.T_JSONB, "JSONB"),
              (SmartWire.T_JSONPATH, "JSONPATH")]
# (#1063) JSON, JSONB and JSONPATH follow contract 9.11 since the owner
# decision: test/json_encoding_1063_test.jl. NCHAR and NVARCHAR stay strict.
const STRICT = WIDE[1:2]
for (t, name) in STRICT, enc in (:latin9, :latin1, :utf8), (bad, why) in BAD_SEQS
    local e = try one(t, bad, enc); nothing catch x; x end
    check(e isa SmartWire.CharDecodeError && e.col == 1 && occursin(name, e.what),
          "$name under $enc: $why throws CharDecodeError ($(repr(e)))")
end
for (t, name) in WIDE
    u = Vector{UInt8}(codeunits(CAFE))
    want = t == SmartWire.T_NCHAR ? CAFE * "  " : CAFE
    got = one(t, u, :latin9; flen=(t == SmartWire.T_NCHAR ? length(CAFE) + 2 : length(u)))
    check(got == want, "$name: valid UTF-8 reads unchanged ($(repr(got)))")
    check(one(t, UInt8[0xEF, 0xBF, 0xBD], :latin9; flen=1) == "�", "$name: a real U+FFFD is data")
end
# The unknown type 18 decodes through char_varchar_encoding.
check(one(SmartWire.T_UNKNOWN, L9, :latin9) == AS_L9, "type 18 under latin9 gives $AS_L9")
e = try one(SmartWire.T_UNKNOWN, L9, :utf8); nothing catch x; x end
check(e isa SmartWire.CharDecodeError && e.what == "", "type 18 under utf8: LATIN9 bytes throw ($(repr(e)))")

# ---- 2. Through the driver (fake appliance) ----------------------------------
# dbos: one NVARCHAR column "NV" as varying field 0.
function xdesc_nv()
    b = zeros(UInt8, 36 + 36)
    put!(o, v) = (b[o+1:o+4] = i32(v))
    put!(32, 1)
    put!(36, SmartWire.T_NVARCHAR); put!(40, 40); put!(48, 0); put!(52, 0); put!(64, 0)
    msg('X', b)
end
vary(bytes) = (v = vcat(reinterpret(UInt8, [htol(UInt16(length(bytes) + 2))]), bytes);
               isodd(length(v)) ? vcat(v, [0x00]) : v)
yrow(bytes) = (rec = vary(bytes); msg('Y', vcat(i32(length(rec)), rec)))
# A text row descriptor with the given (name, oid) columns, and a text row
# with raw bytes per value.
tdesc(cols...) = msg('T', vcat(UInt8[0, length(cols)],
    reduce(vcat, [vcat(cstr(n), i32(o), UInt8[0, 0], i32(-1), [0x00]) for (n, o) in cols])))
function rawrow(vals::AbstractVector{UInt8}...)
    n = length(vals)
    bm = zeros(UInt8, cld(n, 8))
    for i in 1:n
        bm[(i-1)÷8+1] |= 0x80 >> ((i-1) % 8)
    end
    msg('D', vcat(bm, reduce(vcat, [vcat(i32(length(v) + 4), Vector{UInt8}(v)) for v in vals])))
end
const GOOD = Vector{UInt8}(codeunits(CAFE))

f = fake_nps() do f, s, sql
    if sql == "nvarchar bad"
        write(s, vcat(tdesc(("NV", 2530)), xdesc_nv(), yrow(GOOD), yrow(L9), yrow(GOOD),
                      tagmsg("SELECT 3"), ready()))
    elseif sql == "nvarchar good"
        write(s, vcat(tdesc(("NV", 2530)), xdesc_nv(), yrow(GOOD), tagmsg("SELECT 1"), ready()))
    elseif sql == "text bad"
        write(s, vcat(tdesc(("ID", 20), ("J", 2530)), rawrow(b"1", GOOD), rawrow(b"2", L9),
                      tagmsg("SELECT 2"), ready()))
    elseif sql == "text good"
        write(s, vcat(tdesc(("ID", 20), ("J", 2530)), rawrow(b"1", GOOD), tagmsg("SELECT 1"), ready()))
    elseif sql == "text bad then server error"
        write(s, vcat(tdesc(("ID", 20), ("J", 2530)), rawrow(b"2", L9),
                      errmsg("ERROR:  Relation does not exist TESTDB.ADMIN.NO_SUCH"), ready()))
    elseif sql == "stream: good rows, bad row last"
        write(s, vcat(tdesc(("ID", 20), ("J", 2530)), repeat(rawrow(b"1", GOOD), 2500),
                      rawrow(b"2", L9), tagmsg("SELECT 2501"), ready()))
    elseif sql == "BEGIN"
        write(s, vcat(tagmsg("BEGIN"), ready()))
    elseif sql == "COMMIT"
        write(s, vcat(tagmsg("COMMIT"), ready()))
    elseif sql == "ROLLBACK"
        write(s, vcat(tagmsg("ROLLBACK"), ready()))
    else
        write(s, vcat(rowdesc("x"), datarow(1), tagmsg("SELECT 1"), ready()))
    end
    flush(s)
end

c = fake_conn(f)
cancels0 = f.cancels
r = SmartWire.query(c, "nvarchar good")
check(r.rows == [[CAFE]], "dbos NVARCHAR: valid UTF-8 reads unchanged ($(repr(r.rows)))")
r = SmartWire.query(c, "text good")
check(r.rows == [["1", CAFE]], "text row: valid UTF-8 reads unchanged ($(repr(r.rows)))")

e = try SmartWire.query(c, "nvarchar bad"); nothing catch x; x end
check(e isa SmartWire.SmartWireError && e.sqlstate == "22021",
      "dbos NVARCHAR: invalid UTF-8 gives SQLSTATE 22021 ($(repr(e)))")
check(e isa SmartWire.SmartWireError && occursin("column 1 (NV)", e.msg) &&
      occursin("NVARCHAR", e.msg) && occursin("UTF-8", e.msg) &&
      !occursin("set char_varchar_encoding", e.msg),
      "dbos NVARCHAR: the message names the column and the type, and no CHAR hint")
check(e isa SmartWire.SmartWireError && isempty(e.results), "dbos NVARCHAR: no partial result")
check(f.cancels == cancels0 && !c.closed, "dbos NVARCHAR: no cancel, the connection stays open")
r = SmartWire.query(c, "SELECT 1")
check(r.rows == [["1"]], "dbos NVARCHAR: the next statement reads its own answer")

e = try SmartWire.query(c, "text bad"); nothing catch x; x end
check(e isa SmartWire.SmartWireError && e.sqlstate == "22021" && occursin("column 2 (J)", e.msg),
      "text row: invalid UTF-8 gives SQLSTATE 22021 and names column 2 ($(repr(e)))")
check(e isa SmartWire.SmartWireError && isempty(e.results), "text row: no partial result")
check(f.cancels == cancels0 && !c.closed, "text row: no cancel, the connection stays open")
r = SmartWire.query(c, "SELECT 1")
check(r.rows == [["1"]], "text row: the next statement reads its own answer")

# A server error keeps its SQLSTATE; the decode failure is in the text.
e = try SmartWire.query(c, "text bad then server error"); nothing catch x; x end
check(e isa SmartWire.SmartWireError && e.sqlstate == "42P01" && occursin("column 2 (J)", e.msg),
      "text row + server error: the server SQLSTATE stays ($(repr(e)))")

# ---- 3. The transaction stays healthy after a decode error -------------------
SmartWire.query(c, "BEGIN")
check(c.in_tx && !c.tx_failed, "BEGIN opens the transaction")
for q in ("text bad", "nvarchar bad")
    local e = try SmartWire.query(c, q); nothing catch x; x end
    check(e isa SmartWire.SmartWireError && e.sqlstate == "22021", "in a transaction, $q gives 22021")
    check(c.in_tx && !c.tx_failed, "in a transaction, $q does not mark the transaction failed")
end
r = SmartWire.query(c, "SELECT 1")
check(r.rows == [["1"]], "in a transaction, the next statement runs (no 25P02)")
n0 = length(f.seen)
SmartWire.query(c, "COMMIT")
check(f.seen[n0+1:end] == ["COMMIT"] && !c.in_tx, "COMMIT goes out as COMMIT, not as a ROLLBACK")
# A server error in the transaction still marks it failed.
SmartWire.query(c, "BEGIN")
e = try SmartWire.query(c, "text bad then server error"); nothing catch x; x end
check(c.in_tx && c.tx_failed, "a server error with a decode error marks the transaction failed")
SmartWire.query(c, "ROLLBACK")

# ---- 4. Streams ---------------------------------------------------------------
# The caller reads all rows: the stream throws 22021 at the bad row.
e = try
    SmartWire.stream(c, "stream: good rows, bad row last") do s
        for _ in s end
    end
    nothing
catch x
    x
end
check(e isa SmartWire.SmartWireError && e.sqlstate == "22021",
      "stream read to the end: throws 22021 ($(repr(e)))")
# The caller ends the stream before the bad row: it never read that row, so
# the end must not throw.
got = 0
e = try
    SmartWire.stream(c, "stream: good rows, bad row last") do s
        for _ in s
            global got += 1
            break
        end
    end
    nothing
catch x
    x
end
check(e === nothing && got == 1, "stream ended before the bad row: no error ($(repr(e)))")
check(f.cancels == cancels0 && !c.closed, "streams: no cancel, the connection stays open")
r = SmartWire.query(c, "SELECT 1")
check(r.rows == [["1"]], "streams: the next statement reads its own answer")
SmartWire.close(c); close(f.srv)

if failures > 0
    println(stderr, "$failures failure(s)")
    exit(1)
end
println("all ok")
