# Test for #986 (the standard-library part): typed values, cursors,
# prepared statements, the transaction do-block, notices, and one call at a
# time from several Tasks. The DBInterface.jl and Tables.jl methods have
# their own test (test/interfaces/interfaces_986_test.jl).
# Run: julia --project=. test/dbapi_986_test.jl
include("../src/SmartWire.jl")
using .SmartWire
using Dates, Test
include("fake_nps_816.jl")

@async (sleep(240); println(stderr, "FAILED: watchdog"); exit(1))
const SW = SmartWire
threw(f) = try f(); nothing catch e; e end

# ---- 1. typed values -----------------------------------------------------------
for (oid, text, want) in [(20, "-9223372036854775808", typemin(Int64)), (21, "-32768", Int16(-32768)),
                          (23, "2147483647", Int32(2147483647)), (2500, "-128", Int8(-128)),
                          (700, "1.5", 1.5f0), (701, "-2.25e-5", -2.25e-5), (701, "NaN", NaN),
                          (701, "Infinity", Inf), (16, "true", true), (16, "f", false),
                          (1082, "2026-12-11", Date(2026, 12, 11)),
                          (1082, "0044-03-15 BC", Date(-43, 3, 15)),
                          (1083, "23:59:59.123456", Time(23, 59, 59) + Nanosecond(123_456_000)),
                          (1184, "2026-12-11 10:20:30.125", DateTime(2026, 12, 11, 10, 20, 30, 125)),
                          (1114, "2026-12-11 10:20:30", DateTime(2026, 12, 11, 10, 20, 30)),
                          (17, "\x00\xff", UInt8[0x00, 0xff]), (2568, "ab", UInt8[0x61, 0x62]),
                          (1043, "café", "café"), (2530, "ż", "ż"), (2652, "{\"a\":1}", "{\"a\":1}"),
                          (1186, "1 day 02:00:00", "1 day 02:00:00"), (99999, "x", "x")]
    got = SW.typed_value(oid, text)
    ok = want isa AbstractFloat && isnan(want) ? (got isa Float64 && isnan(got)) :
         (got == want && typeof(got) == typeof(want))
    check(ok, "OID $oid $(repr(text)) gives $(repr(want)) ($(repr(got)))")
end
check(SW.typed_value(23, missing) === missing, "NULL stays missing")
d = SW.typed_value(1700, "12345678901234567890123456789012345678")
check(d isa SW.Decimal && string(d) == "12345678901234567890123456789012345678",
      "NUMERIC(38) is exact ($(repr(d)))")
d = SW.typed_value(1700, "-0.100")
check(d isa SW.Decimal && string(d) == "-0.100" && Rational(d) == -1//10 && Float64(d) == -0.1,
      "NUMERIC -0.100 is exact and converts ($(repr(d)))")
check(SW.parse_decimal("0.10") == SW.parse_decimal("0.1") &&
      hash(SW.parse_decimal("0.10")) == hash(SW.parse_decimal("0.1")), "Decimal == and hash")
# A text that does not parse as its type throws: never a wrong value.
for (oid, text) in [(23, "abc"), (23, "99999999999"), (16, "yes"), (1082, "11/12/2026"),
                    (1700, "1e5"), (1700, "1" ^ 40), (1083, "25h")]
    e = threw(() -> SW.typed_value(oid, text))
    check(e isa SW.SmartWireError, "OID $oid $(repr(text)) throws ($(repr(e)))")
end
# A DateTime holds milliseconds: a TIMESTAMP with microseconds throws.
e = threw(() -> SW.typed_value(1184, "2026-12-11 10:20:30.123456"))
check(e isa SW.SmartWireError && occursin("millisecond", e.msg), "TIMESTAMP with microseconds throws")

# ---- 2. Cursor ------------------------------------------------------------------
r = SW.Result([("ID", Int32(23)), ("NAME", Int32(1043)), ("?COLUMN?", Int32(1700)), ("?COLUMN?", Int32(16))],
              [Union{String,Missing}["1", "a", "1.50", "true"], Union{String,Missing}["2", missing, "-2", "false"]], -1)
cur = SW.Cursor(r)
check(cur.names == [:ID, :NAME, Symbol("?COLUMN?"), Symbol("?COLUMN?_2")], "unique names ($(cur.names))")
check(eltype(cur.columns[1]) == Int32 && eltype(cur.columns[2]) == Union{String,Missing} &&
      eltype(cur.columns[3]) == SW.Decimal && eltype(cur.columns[4]) == Bool,
      "column types: missing only where a NULL is ($(eltype.(cur.columns)))")
rows = collect(cur)
check(length(rows) == 2 && rows[1].ID === Int32(1) && rows[2].NAME === missing &&
      rows[1][3] == SW.parse_decimal("1.5") && rows[2][:ID] === Int32(2) && length(rows[1]) == 4,
      "rows: property and index access")
nt = SW.columntable(cur)
check(nt isa NamedTuple && keys(nt) == (:ID, :NAME, Symbol("?COLUMN?"), Symbol("?COLUMN?_2")) &&
      nt.ID == Int32[1, 2], "columntable is a NamedTuple of columns")
t = SW.columntable(r; typed=false)
check(t.ID == ["1", "2"] && eltype(t.ID) == String, "typed=false keeps the text")
e = threw(() -> rows[1].NOPE)
check(e isa ArgumentError, "an unknown column throws")
empty = SW.Cursor(SW.Result([("N", Int32(20))], Vector{Union{String,Missing}}[], -1))
check(length(empty) == 0 && eltype(empty.columns[1]) == Int64, "an empty result keeps its column type")
check(SW.Cursor(SW.Result(Tuple{String,Int32}[], Vector{Union{String,Missing}}[], 3)).update_count == 3,
      "a cursor keeps the count")

# ---- 3. literals of typed values -----------------------------------------------
check(SW.render_params("SELECT ?, ?, ?, ?", [Date(2026, 1, 2), DateTime(2026, 1, 2, 3, 4, 5, 6),
                                             Time(1, 2, 3), SW.parse_decimal("-1.50")]) ==
      "SELECT '2026-01-02', '2026-01-02 03:04:05.006', '01:02:03',  -1.50",
      "Date, DateTime, Time and Decimal render as literals")
e = threw(() -> SW.render_params("SELECT ?", [Date(0, 1, 1)]))
check(e isa SW.SmartWireError, "a Date before year 1 is refused")
# A TIME of NPS holds microseconds: a Time with nanoseconds has no exact
# literal, and the driver must refuse it, not round it.
e = threw(() -> SW.render_params("SELECT ?", [Time(1, 2, 3) + Nanosecond(1)]))
check(e isa SW.SmartWireError && occursin("nanosecond", e.msg), "a Time with nanoseconds is refused")
check(SW.render_params("SELECT ?", [Time(1, 2, 3) + Microsecond(4)]) == "SELECT '01:02:03.000004'",
      "a Time with microseconds renders exactly")

# ---- 4. through the driver (fake appliance) -------------------------------------
const REFUSE_ROLLBACK = Ref(false)
f = fake_nps() do f, s, sql
    if sql == "ROLLBACK" && REFUSE_ROLLBACK[]
        write(s, vcat(errmsg("ERROR:  rollback refused by the test"), ready()))
    elseif sql in ("BEGIN", "COMMIT", "ROLLBACK")
        write(s, vcat(tagmsg(sql), ready()))
    elseif sql == "notice"
        write(s, vcat(msg('N', cstr("NOTICE:  hello\n")), rowdesc("x"), datarow(1), tagmsg("SELECT 1"), ready()))
    elseif sql == "fail"
        write(s, vcat(errmsg("ERROR:  Relation does not exist TESTDB.ADMIN.NO_SUCH"), ready()))
    elseif startswith(sql, "echo ")
        k = parse(Int, sql[6:end])
        # Answer in two parts with a pause, so that a second reader on the
        # socket would take bytes of this answer.
        a = vcat(rowdesc("k"), datarow(k), tagmsg("SELECT 1"), ready())
        write(s, a[1:10]); flush(s); sleep(0.01); write(s, a[11:end])
    elseif sql == "typed"
        t = msg('T', vcat(UInt8[0, 2], cstr("N"), i32(1700), UInt8[0, 0], i32(-1), [0x00],
                          cstr("D"), i32(1082), UInt8[0, 0], i32(-1), [0x00]))
        write(s, vcat(t, datarow("1.25", "2026-12-11"), datarow("-3", "2000-01-01"), tagmsg("SELECT 2"), ready()))
    else
        write(s, vcat(rowdesc("x"), datarow(1), tagmsg("SELECT 1"), ready()))
    end
    flush(s)
end
c = fake_conn(f)
user_seen() = filter(q -> !startswith(lowercase(q), "set "), f.seen)

# prepare: checked once, nothing sent for a bad text
n0 = length(f.seen)
e = threw(() -> SW.prepare(c, "SELECT 'abc"))
check(e isa SW.SmartWireError && length(f.seen) == n0, "prepare refuses an unterminated literal, sends nothing")
st = SW.prepare(c, "SELECT ? AS a, ? AS b")
check(st.nparams == 2, "prepare counts the placeholders")
e = threw(() -> SW.query(st, [1]))
check(e isa SW.SmartWireError && length(f.seen) == n0, "a wrong parameter count sends nothing")
e = threw(() -> SW.query(st, (a=1, b=2)))
check(e isa SW.SmartWireError && occursin("named", e.msg) && length(f.seen) == n0,
      "named parameters are refused, nothing sent")
SW.query(st, (7, "O'Brien"))
check(f.seen[end] == "SELECT  7 AS a, 'O''Brien' AS b", "a Tuple binds injection-safe ($(f.seen[end]))")

# typed results through the driver
cur = SW.Cursor(SW.query(c, "typed"))
check(cur.columns[1] == [SW.parse_decimal("1.25"), SW.parse_decimal("-3")] &&
      cur.columns[2] == [Date(2026, 12, 11), Date(2000, 1, 1)], "typed columns from the wire")

# transaction: commit
n0 = length(f.seen)
v = SW.transaction(c) do
    SW.query(c, "SELECT 1")
    42
end
check(v == 42 && f.seen[n0+1:end] == ["BEGIN", "SELECT 1", "COMMIT"] && !c.in_tx,
      "transaction: BEGIN, the block, COMMIT; returns the block value ($(f.seen[n0+1:end]))")
# transaction: an exception rolls back and goes on
n0 = length(f.seen)
e = threw(() -> SW.transaction(c) do
    SW.query(c, "SELECT 1")
    error("boom")
end)
check(e isa ErrorException && e.msg == "boom" && f.seen[n0+1:end] == ["BEGIN", "SELECT 1", "ROLLBACK"] &&
      !c.in_tx, "transaction: an exception sends ROLLBACK and goes on ($(f.seen[n0+1:end]))")
# transaction: the ROLLBACK fails too: the error of the block goes on, the failed ROLLBACK is a warning
REFUSE_ROLLBACK[] = true
logger = Test.TestLogger()
e = Base.CoreLogging.with_logger(logger) do
    threw(() -> SW.transaction(c) do
        error("first")
    end)
end
REFUSE_ROLLBACK[] = false
check(e isa ErrorException && e.msg == "first" && !c.tx_block &&
      any(r -> r.level == Base.CoreLogging.Warn && occursin("the ROLLBACK after an error in the block failed", r.message), logger.logs),
      "transaction: a failed ROLLBACK is a warning, and the error of the block goes on ($(typeof(e)))")
c.closed || SW.query(c, "ROLLBACK")
c.closed && (global c = fake_conn(f))
# transaction: a failed statement that the block caught: COMMIT must throw
n0 = length(f.seen)
e = threw(() -> SW.transaction(c) do
    try SW.query(c, "fail") catch end
    :done
end)
check(e isa SW.SmartWireError && occursin("rolled back, not committed", e.msg) &&
      f.seen[n0+1:end] == ["BEGIN", "fail", "ROLLBACK"] && !c.in_tx,
      "transaction: a failed statement makes COMMIT a ROLLBACK that throws ($(f.seen[n0+1:end]))")
# transaction: nested is refused, nothing sent
SW.query(c, "BEGIN")
n0 = length(f.seen)
e = threw(() -> SW.transaction(() -> 1, c))
check(e isa SW.SmartWireError && occursin("already open", e.msg) && length(f.seen) == n0,
      "transaction: a nested call throws and sends nothing")
SW.query(c, "ROLLBACK")
# transaction: the block commits itself
n0 = length(f.seen)
e = threw(() -> SW.transaction(c) do
    SW.query(c, "COMMIT")
end)
check(e isa SW.SmartWireError && occursin("COMMIT or ROLLBACK in the SQL text", e.msg) &&
      f.seen[n0+1:end] == ["BEGIN", "ROLLBACK"] && !c.in_tx,
      "transaction: a COMMIT in the block text is refused before it is sent; the block rolls back ($(f.seen[n0+1:end]))")

# notices
SW.clear_notices!(c)
SW.query(c, "notice")
check(SW.notices(c) == ["NOTICE:  hello"], "notices: the server notice is kept ($(SW.notices(c)))")
for _ in 1:(SW.MAX_NOTICES + 5)
    SW.query(c, "notice")
end
check(length(SW.notices(c)) == SW.MAX_NOTICES, "notices: at most $(SW.MAX_NOTICES) are kept")
SW.clear_notices!(c)
check(isempty(SW.notices(c)), "notices: clear_notices! empties the list")

# StreamCursor: typed NamedTuple rows
got = SW.stream(c, "typed") do s
    collect(SW.StreamCursor(s))
end
check(got == [(N=SW.parse_decimal("1.25"), D=Date(2026, 12, 11)), (N=SW.parse_decimal("-3"), D=Date(2000, 1, 1))],
      "StreamCursor gives typed NamedTuple rows ($(repr(got)))")

# several Tasks share the connection: each call gets its own answer
results = Vector{Any}(nothing, 30)
@sync for k in 1:30
    @async results[k] = try
        SW.query(c, "echo $k").rows[1][1]
    catch e
        e
    end
end
check(all(k -> results[k] == string(k), 1:30), "30 Tasks on one connection: each gets its own answer " *
      "($(count(k -> results[k] == string(k), 1:30)) of 30)")
check(!c.closed, "the connection stays open after the Tasks")
r = SW.query(c, "SELECT 1")
check(r.rows == [["1"]], "the connection is in step after the Tasks")
SW.close(c); close(f.srv)

if failures > 0
    println(stderr, "$failures failure(s)")
    exit(1)
end
println("all ok")
