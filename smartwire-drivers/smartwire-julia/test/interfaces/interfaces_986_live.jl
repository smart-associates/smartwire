# Live check for #986: DBInterface.jl and Tables.jl against NPS. Typed values
# of the table path and the text row path, prepared statements with typed
# parameters, executemany, the transaction do-block (commit and rollback),
# executemultiple, a stream cursor, notices, several Tasks on one connection,
# and DataFrames when the package is in the load path.
# Hosts: SMARTWIRE_TEST_HOSTS (comma list), user SMARTWIRE_TEST_USER, password
# SMARTWIRE_TEST_PASSWORD, database SMARTWIRE_TEST_DB (required). Makes only
# I986_TYPES and drops it. Small queries only; no cancel or timeout (NPS 7.2).
# Run: julia --project=test/interfaces test/interfaces/interfaces_986_live.jl
using SmartWire, DBInterface, Tables, Dates
const SW = SmartWire
const HAVE_DF = Base.find_package("DataFrames") !== nothing
HAVE_DF && @eval using DataFrames
hosts = filter(!isempty, split(get(ENV, "SMARTWIRE_TEST_HOSTS", ""), ","))
isempty(hosts) && (println("set SMARTWIRE_TEST_HOSTS"); exit(2))
const DB = get(ENV, "SMARTWIRE_TEST_DB", "")
isempty(DB) && (println("set SMARTWIRE_TEST_DB"); exit(2))
fails = 0
function check(ok, what)
    global fails += ok ? 0 : 1
    println(ok ? "ok   " : "FAIL ", what); flush(stdout)
end
conn(h) = DBInterface.connect(SW.Connection, String(h), ENV["SMARTWIRE_TEST_USER"],
                              ENV["SMARTWIRE_TEST_PASSWORD"]; database=DB)
drop(c) = try SW.query(c, "DROP TABLE I986_TYPES") catch end
count_rows(c) = Tables.columntable(DBInterface.execute(c, "SELECT COUNT(*) AS N FROM I986_TYPES")).N[1]

const D1 = Date(2026, 12, 11)
const TS1 = DateTime(2026, 12, 11, 10, 20, 30, 125)
const T1 = Time(23, 59, 58) + Microsecond(123456)
const DEC1 = SW.parse_decimal("-12345.678")

for h in hosts
    println("== host ", findfirst(==(h), hosts))
    c = conn(h)
    try
        drop(c)
        DBInterface.execute(c, "CREATE TABLE I986_TYPES (K INT, B1 BYTEINT, S SMALLINT, I INTEGER, " *
            "L BIGINT, R REAL, F DOUBLE PRECISION, N NUMERIC(12,3), BIG NUMERIC(38,0), OK BOOLEAN, " *
            "D DATE, T TIME, TS TIMESTAMP, V VARCHAR(20), NV NVARCHAR(20))")
        # executemany with typed parameters: one transaction
        DBInterface.executemany(c, "INSERT INTO I986_TYPES VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            ([1, 2], [-128, missing], [-32768, 2], [2147483647, 3], [typemin(Int64), 4],
             [1.5f0, missing], [-2.25e-5, 0.1], [DEC1, missing],
             [SW.parse_decimal("12345678901234567890123456789012345678"), missing],
             [true, false], [D1, missing], [T1, missing], [TS1, missing], ["café", missing],
             ["ż €", missing]))
        check(count_rows(c) == 2, "executemany inserted 2 rows")
        cur = DBInterface.execute(c, "SELECT * FROM I986_TYPES ORDER BY K")
        ct = Tables.columntable(cur)
        println("   OIDs: ", cur.oids)
        check(ct.B1[1] === Int8(-128) && ct.B1[2] === missing, "BYTEINT -> Int8 ($(ct.B1))")
        check(ct.S == Int16[-32768, 2] && ct.I == Int32[2147483647, 3] && ct.L == [typemin(Int64), 4],
              "SMALLINT, INTEGER, BIGINT -> Int16, Int32, Int64")
        check(ct.R[1] === 1.5f0 && ct.F == [-2.25e-5, 0.1], "REAL, DOUBLE -> Float32, Float64")
        check(ct.N[1] == DEC1 && string(ct.BIG[1]) == "12345678901234567890123456789012345678",
              "NUMERIC -> exact Decimal ($(ct.N[1]), $(ct.BIG[1]))")
        check(ct.OK == [true, false], "BOOLEAN -> Bool")
        check(ct.D[1] == D1 && ct.T[1] == T1 && ct.TS[1] == TS1,
              "DATE, TIME, TIMESTAMP -> Date, Time, DateTime ($(ct.D[1]), $(ct.T[1]), $(ct.TS[1]))")
        check(ct.V[1] == "café" && ct.NV[1] == "ż €" && ct.V[2] === missing, "VARCHAR, NVARCHAR -> String")
        # The text row path (no FROM) gives the same types.
        t = Tables.columntable(DBInterface.execute(c, "SELECT 1::BYTEINT AS B1, 2::SMALLINT AS S, " *
            "3::INTEGER AS I, 4::BIGINT AS L, 1.5::REAL AS R, 2.5::DOUBLE PRECISION AS F, " *
            "1.25::NUMERIC(5,2) AS N, true AS OK, '2026-12-11'::DATE AS D, " *
            "'2026-12-11 10:20:30.125'::TIMESTAMP AS TS"))
        check(t.B1[1] === Int8(1) && t.S[1] === Int16(2) && t.I[1] === Int32(3) && t.L[1] === Int64(4) &&
              t.R[1] === 1.5f0 && t.F[1] === 2.5 && string(t.N[1]) == "1.25" && t.OK[1] === true &&
              t.D[1] == D1 && t.TS[1] == TS1, "text row path gives the same types ($t)")
        # A prepared statement with typed parameters finds the row.
        st = DBInterface.prepare(c, "SELECT K FROM I986_TYPES WHERE D = ? AND TS = ? AND N = ?")
        check(Tables.columntable(DBInterface.execute(st, (D1, TS1, DEC1))).K == Int32[1],
              "Date, DateTime and Decimal parameters match the stored values")
        # transaction: rollback, then commit
        e = try
            DBInterface.transaction(c) do
                DBInterface.execute(c, "INSERT INTO I986_TYPES (K) VALUES (3)")
                error("rollback please")
            end
            nothing
        catch x
            x
        end
        check(e isa ErrorException && count_rows(c) == 2 && !c.in_tx, "transaction rolled back on the exception")
        DBInterface.transaction(c) do
            DBInterface.execute(c, "INSERT INTO I986_TYPES (K) VALUES (3)")
        end
        check(count_rows(c) == 3 && !c.in_tx, "transaction committed")
        # a failed statement inside the block: COMMIT throws, nothing committed
        e = try
            DBInterface.transaction(c) do
                DBInterface.execute(c, "INSERT INTO I986_TYPES (K) VALUES (4)")
                try DBInterface.execute(c, "SELECT * FROM I986_NO_SUCH_TABLE") catch end
            end
            nothing
        catch x
            x
        end
        check(e isa SW.SmartWireError && occursin("rolled back", e.msg) && count_rows(c) == 3,
              "a failed statement in the block: nothing committed ($(e === nothing ? "no error" : e.msg))")
        # executemultiple
        curs = DBInterface.executemultiple(c, "SELECT 1 AS A; SELECT K FROM I986_TYPES ORDER BY K")
        check(length(curs) == 2 && Tables.columntable(curs[2]).K == Int32[1, 2, 3], "executemultiple")
        # stream cursor
        s = DBInterface.execute(c, "SELECT K, D FROM I986_TYPES ORDER BY K"; stream=true) do cur
            Tables.rowtable(cur)
        end
        check(length(s) == 3 && s[1] == (K=Int32(1), D=D1) && s[3].D === missing, "stream cursor rows ($s)")
        # notices
        SW.clear_notices!(c)
        try DBInterface.execute(c, "COMMIT") catch end
        check(any(n -> occursin("no transaction", n), SW.notices(c)),
              "notices: the server NOTICE is kept ($(SW.notices(c)))")
        # several Tasks on one connection
        got = Vector{Any}(nothing, 8)
        @sync for k in 1:8
            @async got[k] = try
                Tables.columntable(DBInterface.execute(c, "SELECT $k AS V")).V[1]
            catch x
                x
            end
        end
        check(got == Any[Int32(k) for k in 1:8] || got == Any[Int64(k) for k in 1:8] ||
              all(k -> got[k] == k, 1:8), "8 Tasks on one connection get their own answers ($got)")
        if HAVE_DF
            df = DataFrame(DBInterface.execute(c, "SELECT * FROM I986_TYPES ORDER BY K"))
            check(size(df) == (3, 15) && df.N[1] == DEC1 && df.D[1] == D1, "DataFrame from a cursor $(size(df))")
            df2 = DBInterface.execute(c, "SELECT K FROM I986_TYPES ORDER BY K"; stream=true) do cur
                DataFrame(cur)
            end
            check(df2.K == Int32[1, 2, 3], "DataFrame from a stream cursor")
        else
            println("   DataFrames not in the load path: skipped")
        end
        check(!c.closed && !c.in_tx && !c.tx_failed, "the connection is healthy")
    catch e
        global fails += 1
        println("FAIL unexpected error: ", sprint(showerror, e))
    finally
        c.closed && (c = conn(h))
        drop(c)
        r = SW.query(c, "SELECT COUNT(*) FROM _V_TABLE WHERE TABLENAME = 'I986_TYPES'")
        check(r.rows == [["0"]], "the table is dropped")
        DBInterface.close!(c)
    end
end
println(fails == 0 ? "all ok" : "$fails failure(s)")
exit(fails == 0 ? 0 : 1)
