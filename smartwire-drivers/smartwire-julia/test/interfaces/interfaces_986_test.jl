# Test for #986: DBInterface.jl and Tables.jl on SmartWire, in package mode
# (the package extension loads at `using SmartWire, DBInterface, Tables`).
# test/interfaces/include_mode_986_test.jl checks include mode.
# Run from smartwire-julia:
#   julia --project=test/interfaces -e 'using Pkg; Pkg.instantiate()'
#   julia --project=test/interfaces test/interfaces/interfaces_986_test.jl
using SmartWire, DBInterface, Tables, Dates
include(joinpath(@__DIR__, "..", "fake_nps_816.jl"))

@async (sleep(300); println(stderr, "FAILED: watchdog"); exit(1))
const SW = SmartWire
threw(f) = try f(); nothing catch e; e end

check(Base.get_extension(SW, :SmartWireInterfacesExt) !== nothing, "the package extension is loaded")

typed_answer() = vcat(msg('T', vcat(UInt8[0, 3], cstr("ID"), i32(23), UInt8[0, 0], i32(-1), [0x00],
                                    cstr("AMT"), i32(1700), UInt8[0, 0], i32(-1), [0x00],
                                    cstr("D"), i32(1082), UInt8[0, 0], i32(-1), [0x00])),
                      datarow("1", "1.25", "2026-12-11"), datarow("2", "-3", "2000-01-01"))
f = fake_nps() do f, s, sql
    if sql in ("BEGIN", "COMMIT", "ROLLBACK")
        write(s, vcat(tagmsg(sql), ready()))
    elseif sql == "typed"
        write(s, vcat(typed_answer(), tagmsg("SELECT 2"), ready()))
    elseif sql == "big"
        write(s, vcat(rowdesc("n"), reduce(vcat, [datarow(k) for k in 1:5000]), tagmsg("SELECT 5000"), ready()))
    elseif sql == "multi"
        write(s, vcat(rowdesc("a"), datarow(1), tagmsg("SELECT 1"),
                      rowdesc("b"), datarow(2), datarow(3), tagmsg("SELECT 2"), ready()))
    elseif startswith(sql, "INSERT")
        write(s, vcat(tagmsg("INSERT 0 1"), ready()))
    else
        write(s, vcat(rowdesc("x"), datarow(1), tagmsg("SELECT 1"), ready()))
    end
    flush(s)
end

# connect: positional form and keyword form
c = DBInterface.connect(SW.Connection, "127.0.0.1", "u", "p"; database="D", port=f.port,
                        tcp_keepalive=false)
check(c isa SW.Connection && !c.closed, "DBInterface.connect positional form")
c2 = DBInterface.connect(SW.Connection; host="127.0.0.1", user="u", password="p", database="D",
                         port=f.port, tcp_keepalive=false)
check(c2 isa SW.Connection, "DBInterface.connect keyword form")
DBInterface.close!(c2)
check(c2.closed, "DBInterface.close! closes the connection")
v = DBInterface.connect(cc -> (cc isa SW.Connection), SW.Connection, "127.0.0.1", "u", "p";
                        database="D", port=f.port, tcp_keepalive=false)
check(v === true, "DBInterface.connect do-block form")

# execute: a Tables.jl table with typed columns
cur = DBInterface.execute(c, "typed")
check(Tables.istable(cur) && Tables.columnaccess(cur) && Tables.rowaccess(cur), "the cursor is a Tables.jl table")
ct = Tables.columntable(cur)
check(ct.ID == Int32[1, 2] && ct.AMT == [SW.parse_decimal("1.25"), SW.parse_decimal("-3")] &&
      ct.D == [Date(2026, 12, 11), Date(2000, 1, 1)], "Tables.columntable gives typed columns")
rt = Tables.rowtable(cur)
check(length(rt) == 2 && rt[2].ID === Int32(2) && rt[1].D == Date(2026, 12, 11), "Tables.rowtable gives typed rows")
sch = Tables.schema(cur)
check(sch.names == (:ID, :AMT, :D) && sch.types == (Int32, SW.Decimal, Date), "Tables.schema ($(sch))")
check([r.ID for r in cur] == Int32[1, 2], "the cursor iterates rows with property access")
check(Tables.columntable(SW.query(c, "typed")).ID == Int32[1, 2], "a Result of SmartWire.query is a table too")
ct = Tables.columntable(DBInterface.execute(c, "typed"; typed=false))
check(ct.ID == ["1", "2"], "typed=false keeps the text")

# parameters: Tuple and Vector, prepared statement reuse
st = DBInterface.prepare(c, "SELECT ? AS a")
DBInterface.execute(st, (5,)); s1 = f.seen[end]
DBInterface.execute(st, ["O'Brien"]); s2 = f.seen[end]
check(s1 == "SELECT  5 AS a" && s2 == "SELECT 'O''Brien' AS a", "a prepared statement binds each run ($s1 | $s2)")
check(DBInterface.getconnection(st) === c, "getconnection")
n0 = length(f.seen)
e = threw(() -> DBInterface.execute(c, "SELECT ?", (a=1,)))
check(e isa SW.SmartWireError && length(f.seen) == n0, "named parameters are refused, nothing sent")
v = DBInterface.execute(c, "typed") do cur
    length(cur)
end
check(v == 2, "execute do-block form returns the block value")

# stream=true: flat-memory rows, busy while open, usable after
n = DBInterface.execute(c, "big"; stream=true) do cur
    check(Tables.istable(cur) && Tables.schema(cur).types == (Union{Int64,Missing},),
          "the stream cursor is a Tables.jl table with a schema")
    e = threw(() -> DBInterface.execute(c, "SELECT 1"))
    check(e isa SW.SmartWireError && occursin("busy", e.msg), "another statement while the stream is open: busy")
    k = 0
    for r in cur
        k += r.n
    end
    k
end
check(n == sum(1:5000), "stream=true reads every row ($n)")
cur = DBInterface.execute(c, "big"; stream=true)
first_row = first(cur)
DBInterface.close!(cur)
check(first_row.n == 1 && !c.closed, "close! of an open stream drains it; the connection stays open")
check(DBInterface.execute(c, "SELECT 1") |> Tables.columntable |> (t -> t.x) == [1], "in step after the stream")
rt = Tables.rowtable(DBInterface.execute(c, "typed"; stream=true))
check(rt == [(ID=Int32(1), AMT=SW.parse_decimal("1.25"), D=Date(2026, 12, 11)),
             (ID=Int32(2), AMT=SW.parse_decimal("-3"), D=Date(2000, 1, 1))], "Tables.rowtable of a stream")

# executemultiple
curs = DBInterface.executemultiple(c, "multi")
check(length(curs) == 2 && Tables.columntable(curs[1]).a == [1] && Tables.columntable(curs[2]).b == [2, 3],
      "executemultiple gives one cursor per statement")

# executemany: one transaction, every row rendered before the first send
n0 = length(f.seen)
DBInterface.executemany(c, "INSERT INTO t VALUES (?, ?)", ([1, 2, 3], ["a", "b", missing]))
check(f.seen[n0+1:end] == ["BEGIN", "INSERT INTO t VALUES ( 1, 'a')", "INSERT INTO t VALUES ( 2, 'b')",
                           "INSERT INTO t VALUES ( 3, NULL)", "COMMIT"],
      "executemany runs each row in one transaction ($(f.seen[n0+1:end]))")
n0 = length(f.seen)
e = threw(() -> DBInterface.executemany(c, "INSERT INTO t VALUES (?)", ([1, [1, 2]],)))
check(e isa SW.SmartWireError && length(f.seen) == n0, "executemany: a bad value sends nothing")
e = threw(() -> DBInterface.executemany(c, "INSERT INTO t VALUES (?, ?)", ([1, 2], [1])))
check(e isa SW.SmartWireError && length(f.seen) == n0, "executemany: columns of different lengths send nothing")

# transaction
n0 = length(f.seen)
DBInterface.transaction(c) do
    DBInterface.execute(c, "SELECT 1")
end
check(f.seen[n0+1:end] == ["BEGIN", "SELECT 1", "COMMIT"], "DBInterface.transaction commits")
n0 = length(f.seen)
e = threw(() -> DBInterface.transaction(() -> error("boom"), c))
check(e isa ErrorException && f.seen[n0+1:end] == ["BEGIN", "ROLLBACK"] && !c.in_tx,
      "DBInterface.transaction rolls back on an exception")

e = threw(() -> DBInterface.lastrowid(DBInterface.execute(c, "SELECT 1")))
check(e isa SW.SmartWireError && occursin("no last row id", e.msg), "lastrowid says that NPS has none")

DBInterface.close!(c)
check(c.closed, "close!")
close(f.srv)

if failures > 0
    println(stderr, "$failures failure(s)")
    exit(1)
end
println("all ok")
