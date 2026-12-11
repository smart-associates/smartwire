# Test for #1063 (contract docs/session-settings.md 9.11): JSON, JSONB and
# JSONPATH values have no fixed wire encoding on NPS 11.2. The driver decodes
# them as UTF-8 and, when the bytes are not valid UTF-8, as LATIN9. It never
# raises 22021 for these types under the default (auto). The connect option
# json_encoding forces one decoder: utf8 is strict (22021 under the
# decode-error rule), latin9 always decodes as LATIN9.
# Run: julia --project=. test/json_encoding_1063_test.jl
include("../src/SmartWire.jl")
using .SmartWire
include("fake_nps_816.jl")
@async (sleep(120); println(stderr, "FAILED: watchdog"); exit(1))
const SW = SmartWire
threw(f) = try f(); nothing catch e; e end

const L9 = UInt8[0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0x63, 0x61, 0x66, 0xE9, 0x20, 0xA4, 0x22, 0x7D]
const L9_TEXT = "{\"a\":\"café €\"}"
const U8_TEXT = "{\"a\":\"é ż\"}"
const U8 = Vector{UInt8}(codeunits(U8_TEXT))
const BOTH = UInt8[0xC3, 0xA9]          # LATIN9 "Ã©" and UTF-8 "é"

# ---- 1. dbos_decode (table path) ---------------------------------------------
function one(t, bytes, json)
    payload = vcat(reinterpret(UInt8, [htol(UInt16(length(bytes) + 2))]), bytes)
    d = SW.DbosDesc(0, 0, 1, Int32[t], Int32[length(bytes)], Int32[0], Int32[0], Bool[false])
    body = vcat(reinterpret(UInt8, [hton(Int32(length(payload)))]), payload)
    SW.dbos_decode(d, body, 1, :latin9, json)[1]
end
for (t, name) in [(SW.T_JSON, "JSON"), (SW.T_JSONB, "JSONB"), (SW.T_JSONPATH, "JSONPATH")]
    check(one(t, L9, :auto) == L9_TEXT, "$name auto: LATIN9 bytes decode as LATIN9")
    check(one(t, U8, :auto) == U8_TEXT, "$name auto: UTF-8 bytes decode as UTF-8")
    check(one(t, BOTH, :auto) == "é", "$name auto: bytes valid in both read as UTF-8 (server limit)")
    check(one(t, BOTH, :latin9) == "Ã©", "$name latin9: forced LATIN9")
    check(one(t, U8, :utf8) == U8_TEXT, "$name utf8: valid UTF-8 reads")
    e = threw(() -> one(t, L9, :utf8))
    check(e isa SW.CharDecodeError && occursin(name, e.what), "$name utf8: LATIN9 bytes throw ($(repr(e)))")
    check(one(t, UInt8[0xFF, 0xC0], :auto) == "ÿÀ", "$name auto: any byte string decodes, never an error")
end
# NCHAR and NVARCHAR stay strict whatever json_encoding says.
for t in (SW.T_NCHAR, SW.T_NVARCHAR), j in (:auto, :latin9)
    check(threw(() -> one(t, L9, j)) isa SW.CharDecodeError, "type $t stays strict UTF-8 under json_encoding $j")
end

# ---- 2. The option ---------------------------------------------------------------
check(SW.parse_json_encoding(" AUTO ") === :auto && SW.parse_json_encoding("UTF-8") === :utf8 &&
      SW.parse_json_encoding("Latin9") === :latin9, "the spellings of json_encoding")
e = threw(() -> SW.connect(host="127.0.0.1", port=1, database="D", user="u", json_encoding="ebcdic"))
check(e isa SW.SmartWireError && occursin("json_encoding", e.msg) && occursin("nothing was sent", e.msg),
      "an unknown json_encoding fails before any I/O ($(repr(e)))")

# ---- 3. Through the driver: table path and text-row path ----------------------
function xdesc(t)
    b = zeros(UInt8, 36 + 36)
    put!(o, v) = (b[o+1:o+4] = i32(v))
    put!(32, 1)
    put!(36, t); put!(40, 40); put!(48, 0); put!(52, 0); put!(64, 0)
    msg('X', b)
end
vary(bytes) = (v = vcat(reinterpret(UInt8, [htol(UInt16(length(bytes) + 2))]), bytes);
               isodd(length(v)) ? vcat(v, [0x00]) : v)
yrow(bytes) = (rec = vary(bytes); msg('Y', vcat(i32(length(rec)), rec)))
tdesc(cols...) = msg('T', vcat(UInt8[0, length(cols)],
    reduce(vcat, [vcat(cstr(n), i32(o), UInt8[0, 0], i32(-1), [0x00]) for (n, o) in cols])))
rawrow(v) = msg('D', vcat(UInt8[0x80], i32(length(v) + 4), Vector{UInt8}(v)))

f = fake_nps() do f, s, sql
    if sql == "BEGIN" || sql == "COMMIT" || sql == "ROLLBACK"
        write(s, vcat(tagmsg(sql), ready()))
    elseif sql == "table"
        write(s, vcat(tdesc(("J", 2652)), xdesc(SW.T_JSON), yrow(L9), yrow(U8), tagmsg("SELECT 2"), ready()))
    elseif startswith(sql, "text ")
        oid = parse(Int, split(sql)[2])
        write(s, vcat(tdesc(("J", oid)), rawrow(L9), rawrow(U8), tagmsg("SELECT 2"), ready()))
    else
        write(s, vcat(rowdesc("x"), datarow(1), tagmsg("SELECT 1"), ready()))
    end
    flush(s)
end

c = fake_conn(f)
check(SW.json_encoding(c) == "auto", "the default is auto")
check(SW.query(c, "table").rows == [[L9_TEXT], [U8_TEXT]], "auto, table path: a LATIN9 row and a UTF-8 row")
for oid in (2652, 2653, 2654)
    check(SW.query(c, "text $oid").rows == [[L9_TEXT], [U8_TEXT]], "auto, text-row path, OID $oid")
end
# A text-row value of another type stays strict UTF-8 (#1002).
e = threw(() -> SW.query(c, "text 2530"))
check(e isa SW.SmartWireError && e.sqlstate == "22021", "a text row of another type stays strict ($(repr(e)))")
SW.close(c)

c = fake_conn(f; json_encoding="latin9")
check(SW.query(c, "table").rows[1] == [L9_TEXT] && SW.query(c, "text 2652").rows[1] == [L9_TEXT],
      "latin9: both paths decode as LATIN9")
check(SW.query(c, "table").rows[2] != [U8_TEXT], "latin9: UTF-8 bytes read as LATIN9 characters (forced)")
SW.close(c)

c = fake_conn(f; json_encoding="utf8")
SW.query(c, "BEGIN")
for q in ("table", "text 2652")
    local e = threw(() -> SW.query(c, q))
    check(e isa SW.SmartWireError && e.sqlstate == "22021" && occursin("JSON", e.msg),
          "utf8, $q: LATIN9 bytes give 22021 ($(repr(e)))")
    check(c.in_tx && !c.tx_failed && !c.closed, "utf8, $q: the decode-error rule keeps the transaction")
end
check(SW.query(c, "SELECT 1").rows == [["1"]], "the connection is in step")
SW.query(c, "COMMIT")
SW.close(c)
close(f.srv)

if failures > 0
    println(stderr, "$failures failure(s)")
    exit(1)
end
println("all ok")
