# Test for #953 part 3: the connect option char_varchar_encoding.
# NPS sends CHAR, VARCHAR and VARFIXEDCHAR bytes in the character set of the
# database, whatever the session nz_encoding is. The option selects the
# decoder: latin9 (default, ISO-8859-15), latin1 (ISO-8859-1) or utf8.
# NCHAR, NVARCHAR and JSON stay UTF-8. An unknown value fails before any
# network I/O. Under utf8, bytes that are not UTF-8 fail the call with
# SQLSTATE 22021 and the column name, after the driver read the whole answer:
# never a cancel or a close mid-query (NPS 7.2 restarts), and never a silent
# NULL, empty string or replacement character.
# Run: julia --project=. test/char_varchar_encoding_953_test.jl
include("../src/SmartWire.jl")
using .SmartWire
include("fake_nps_816.jl")

@async (sleep(120); println(stderr, "FAILED: watchdog"); exit(1))

# '€uro Š ž œ Ÿ' in LATIN9 (ISO-8859-15): 12 bytes, one per character.
const L9 = UInt8[0xA4, 0x75, 0x72, 0x6F, 0x20, 0xA6, 0x20, 0xB8, 0x20, 0xBD, 0x20, 0xBE]
const AS_L9 = "€uro Š ž œ Ÿ"
const AS_L1 = "¤uro ¦ ¸ ½ ¾"
const CAFE = "café ż €"        # its UTF-8 bytes in a VARCHAR (database in UTF-8)

# ---- 1. The spellings (case-insensitive) and an unknown value --------------
for (v, want) in [("latin9", :latin9), ("LATIN-9", :latin9), ("iso-8859-15", :latin9),
                  (" Latin9 ", :latin9), ("latin1", :latin1), ("latin", :latin1),
                  ("ISO-8859-1", :latin1), ("utf8", :utf8), ("UTF-8", :utf8)]
    got = try SmartWire.parse_char_encoding(v) catch e; e end
    check(got === want, "spelling $(repr(v)) gives $want (got $(repr(got)))")
end
for v in ["cp1252", "", "utf16", "latin2", "iso-8859-2"]
    local e = try SmartWire.parse_char_encoding(v); nothing catch x; x end
    check(e isa SmartWire.SmartWireError && occursin("char_varchar_encoding", e.msg) &&
          occursin(repr(v), e.msg), "unknown value $(repr(v)) throws and names the option")
end

# ---- 2. An unknown value fails at connect before any network I/O ------------
lsn = listen(ip"127.0.0.1", 0)
lport = Int(getsockname(lsn)[2])
accepted = Ref(0)
@async while true
    s = try accept(lsn) catch; break end
    accepted[] += 1
    close(s)
end
e = try
    SmartWire.connect(host="127.0.0.1", port=lport, database="D", user="u", password="p",
                      tcp_keepalive=false, char_varchar_encoding="cp1252")
    nothing
catch x
    x
end
sleep(0.3)
check(e isa SmartWire.SmartWireError && occursin("char_varchar_encoding", e.msg),
      "connect with an unknown value throws ($(repr(e)))")
check(accepted[] == 0, "connect with an unknown value opens no socket ($(accepted[]) accepted)")
close(lsn)

# ---- 3. dbos_decode: each value, each column type ---------------------------
# A one-column DbosDesc. A fixed CHAR sits at record offset 0; a varying
# field carries a little-endian u16 length that includes its own 2 bytes.
function one(t, bytes, enc; flen=length(bytes))
    fixed = t == SmartWire.T_CHAR
    payload = fixed ? copy(bytes) : vcat(reinterpret(UInt8, [htol(UInt16(length(bytes) + 2))]), bytes)
    d = SmartWire.DbosDesc(0, 0, 1, Int32[t], Int32[flen], Int32[0], Int32[0], Bool[fixed])
    body = vcat(reinterpret(UInt8, [hton(Int32(length(payload)))]), payload)
    SmartWire.dbos_decode(d, body, 1, enc)[1]
end
const NARROW = [(SmartWire.T_CHAR, "CHAR"), (SmartWire.T_VARCHAR, "VARCHAR"),
                (SmartWire.T_VARFIXEDCHAR, "VARFIXEDCHAR")]
for (t, name) in NARROW
    check(one(t, L9, :latin9) == AS_L9, "$name latin9 gives $AS_L9")
    check(one(t, L9, :latin1) == AS_L1, "$name latin1 gives $AS_L1")
    local e = try one(t, L9, :utf8); nothing catch x; x end
    check(e isa SmartWire.CharDecodeError && e.col == 1,
          "$name utf8 with LATIN9 bytes throws, no replacement ($(repr(e)))")
    u = Vector{UInt8}(codeunits(CAFE))
    # A fixed CHAR has n bytes; VARFIXEDCHAR pads to n characters.
    check(one(t, u, :utf8; flen=(t == SmartWire.T_CHAR ? length(u) : length(CAFE))) == CAFE,
          "$name utf8 with UTF-8 bytes gives $CAFE")
end
# Default argument: latin9, as before #953.
d1 = SmartWire.DbosDesc(0, 0, 1, Int32[SmartWire.T_CHAR], Int32[12], Int32[0], Int32[0], Bool[true])
check(SmartWire.dbos_decode(d1, vcat(reinterpret(UInt8, [hton(Int32(12))]), L9), 1)[1] == AS_L9,
      "dbos_decode without an encoding decodes latin9")
# Bytes that look valid but are not strict UTF-8: overlong, surrogate, cut.
for (bad, why) in [([0xC0, 0x80], "overlong"), ([0xED, 0xA0, 0x80], "surrogate"),
                   ([0x61, 0xE2, 0x82], "cut sequence")]
    local e = try one(SmartWire.T_VARCHAR, bad, :utf8); nothing catch x; x end
    check(e isa SmartWire.CharDecodeError, "utf8 refuses a $why")
end
# The real U+FFFD bytes are data, not a decode failure.
check(one(SmartWire.T_VARCHAR, UInt8[0xEF, 0xBF, 0xBD], :utf8) == "�",
      "utf8 keeps a real U+FFFD")
# N-types and JSON stay UTF-8 under every value.
u = Vector{UInt8}(codeunits(AS_L9))
for enc in (:latin9, :latin1, :utf8), (t, name) in [(SmartWire.T_NVARCHAR, "NVARCHAR"),
                                                    (SmartWire.T_JSON, "JSON")]
    check(one(t, u, enc) == AS_L9, "$name stays UTF-8 under $enc")
end

# ---- 4. Through the driver (fake appliance) ---------------------------------
# A dbos descriptor 'X' with CHAR(12) fixed at offset 0, then VARCHAR and
# NVARCHAR as varying fields 0 and 1 after the 12 fixed bytes.
function xdesc()
    b = zeros(UInt8, 36 + 3 * 36)
    put!(o, v) = (b[o+1:o+4] = i32(v))
    put!(24, 12); put!(32, 3)
    for (k, (t, sz, off, fixed)) in enumerate([(SmartWire.T_CHAR, 12, 0, 1),
                                               (SmartWire.T_VARCHAR, 20, 0, 0),
                                               (SmartWire.T_NVARCHAR, 20, 1, 0)])
        p = 36 + (k - 1) * 36
        put!(p, t); put!(p + 4, sz); put!(p + 12, off); put!(p + 16, k - 1); put!(p + 28, fixed)
    end
    msg('X', b)
end
vary(bytes) = (v = vcat(reinterpret(UInt8, [htol(UInt16(length(bytes) + 2))]), bytes);
               isodd(length(v)) ? vcat(v, [0x00]) : v)
function yrow(charb, varb, nvarb)
    rec = vcat(charb, vary(varb), vary(nvarb))
    msg('Y', vcat(i32(length(rec)), rec))
end
const NV = Vector{UInt8}(codeunits(AS_L9))
tdesc() = msg('T', vcat(UInt8[0, 3],
    reduce(vcat, [vcat(cstr(n), i32(1043), UInt8[0, 0], i32(-1), [0x00]) for n in ("C", "V", "N")])))

f = fake_nps() do f, s, sql
    if sql == "latin9 rows"
        write(s, vcat(tdesc(), xdesc(), yrow(L9, L9, NV), tagmsg("SELECT 1"), ready()))
    elseif sql == "bad row in the middle"
        good = yrow(Vector{UInt8}(codeunits("café ż €"))[1:12],
                    Vector{UInt8}(codeunits(CAFE)), NV)
        # Row 2 holds LATIN9 bytes in the VARCHAR (column 2) only.
        bad = yrow(Vector{UInt8}(codeunits("abcdefghijkl")), L9, NV)
        write(s, vcat(tdesc(), xdesc(), good, bad, good, tagmsg("SELECT 3"), ready()))
    elseif sql == "two statements, bad in the first"
        bad = yrow(L9, L9, NV)
        write(s, vcat(tdesc(), xdesc(), bad, tagmsg("SELECT 1"),
                      rowdesc("x"), datarow(2), tagmsg("SELECT 1"), ready()))
    elseif sql == "bad in the first, server error in the second"
        write(s, vcat(tdesc(), xdesc(), yrow(L9, L9, NV), tagmsg("SELECT 1"),
                      errmsg("ERROR:  Relation does not exist TESTDB.ADMIN.NO_SUCH"), ready()))
    elseif sql == "bad first row, 2500 good rows"
        good = yrow(Vector{UInt8}(codeunits("abcdefghijkl")), UInt8[0x61], NV)
        write(s, vcat(tdesc(), xdesc(), yrow(L9, L9, NV), repeat(good, 2500),
                      tagmsg("SELECT 2501"), ready()))
    elseif sql == "bad row then server error"
        write(s, vcat(tdesc(), xdesc(), yrow(L9, L9, NV),
                      errmsg("ERROR:  Relation does not exist TESTDB.ADMIN.NO_SUCH"), ready()))
    else
        write(s, vcat(rowdesc("x"), datarow(1), tagmsg("SELECT 1"), ready()))
    end
    flush(s)
end

for (opt, want) in [(nothing, AS_L9), ("latin9", AS_L9), ("Latin1", AS_L1)]
    c = opt === nothing ? fake_conn(f) : fake_conn(f; char_varchar_encoding=opt)
    r = SmartWire.query(c, "latin9 rows")
    check(r.rows[1][1] == want && r.rows[1][2] == want,
          "option $(repr(opt)): CHAR and VARCHAR give $want ($(repr(r.rows[1])))")
    check(r.rows[1][3] == AS_L9, "option $(repr(opt)): NVARCHAR stays $AS_L9")
    SmartWire.close(c)
end
c = fake_conn(f; char_varchar_encoding="utf8")
check(SmartWire.char_varchar_encoding(c) == "utf8", "the connection reports its encoding")
cancels0 = f.cancels
e = try SmartWire.query(c, "latin9 rows"); nothing catch x; x end
check(e isa SmartWire.SmartWireError && e.sqlstate == "22021", "utf8: LATIN9 bytes give SQLSTATE 22021 ($(repr(e)))")
check(e isa SmartWire.SmartWireError && occursin("column 1 (C)", e.msg) && occursin("utf8", e.msg),
      "utf8: the message names the column and the encoding")
check(e isa SmartWire.SmartWireError && isempty(e.results), "utf8: no partial result")
e = try SmartWire.query(c, "bad row in the middle"); nothing catch x; x end
check(e isa SmartWire.SmartWireError && e.sqlstate == "22021" && occursin("column 2 (V)", e.msg),
      "utf8: a bad VARCHAR in row 2 of 3 names column 2 ($(repr(e)))")
check(f.cancels == cancels0, "utf8: the driver sent no cancel: it read the answer in full")
check(!c.closed, "utf8: the connection stays open")
r = SmartWire.query(c, "SELECT 1")
check(r.rows == [["1"]], "utf8: the next statement reads its own answer ($(repr(r.rows)))")
e = try SmartWire.query_multi(c, "two statements, bad in the first"); nothing catch x; x end
check(e isa SmartWire.SmartWireError && e.sqlstate == "22021" && isempty(e.results),
      "utf8: a bad value in statement 1 of 2 fails the call ($(repr(e)))")
r = SmartWire.query(c, "SELECT 1")
check(r.rows == [["1"]], "utf8: in step after the two-statement call")
e = try SmartWire.query(c, "bad row then server error"); nothing catch x; x end
check(e isa SmartWire.SmartWireError && e.sqlstate == "42P01" && occursin("NO_SUCH", e.msg) &&
      occursin("column 1 (C)", e.msg),
      "utf8: a server error keeps its SQLSTATE and the decode failure is in the text ($(repr(e)))")
r = SmartWire.query(c, "SELECT 1")
check(r.rows == [["1"]], "utf8: in step after the server error")
e = try SmartWire.query_multi(c, "bad in the first, server error in the second"); nothing catch x; x end
check(e isa SmartWire.SmartWireError && e.sqlstate == "42P01" && isempty(e.results),
      "utf8: the error carries no result of the statement that lost rows ($(repr(e)))")
# A stream reads to the end of the answer, then throws.
e = try
    SmartWire.stream(c, "bad row in the middle") do s
        collect(s)
    end
    nothing
catch x
    x
end
check(e isa SmartWire.SmartWireError && e.sqlstate == "22021", "utf8 stream: the stream throws 22021 ($(repr(e)))")
check(f.cancels == cancels0 && !c.closed, "utf8 stream: no cancel, the connection stays open")
# The rows after the bad one are more than two stream batches: none of them
# may reach the caller, or the caller sees a part of the result as data.
got = 0
e = try
    SmartWire.stream(c, "bad first row, 2500 good rows") do s
        for _ in s
            global got += 1
        end
    end
    nothing
catch x
    x
end
check(e isa SmartWire.SmartWireError && e.sqlstate == "22021" && got == 0,
      "utf8 stream: no row after the bad row reaches the caller ($got rows, $(repr(e)))")
r = SmartWire.query(c, "SELECT 1")
check(r.rows == [["1"]], "utf8 stream: the next statement reads its own answer")
SmartWire.close(c); close(f.srv)

if failures > 0
    println(stderr, "$failures failure(s)")
    exit(1)
end
println("all ok")
