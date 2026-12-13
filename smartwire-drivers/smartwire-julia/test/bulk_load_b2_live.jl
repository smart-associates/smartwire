# Live check for batch B2 (the bulk load: load_rows, load_csv) on a real appliance.
# Test objects are ICX_JULIA_B2_*; all are dropped at the end, and the script checks
# that none is left.
#  1. load_rows: 3 rows of every kind into a new table; the values load back.
#  2. load_rows into an existing table with VARCHAR and NVARCHAR: NULL, the empty
#     string, a backslash, the delimiter, CR, LF and the NULL marker text load back.
#  3. load_csv with a header and a quoted line break.
#  4. One bad row: max_errors 0 fails and loads nothing; max_errors 1 counts it.
#     The connection works after the failure.
#  5. A load in the caller's transaction rolls back with the transaction.
#  6. A plain lower-case name with U+00DF loads into the upper-case table.
# Hosts: SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
# SMARTWIRE_TEST_DB. Tiny files only. Not run by CI. NPS 7.2 restarts when a client
# closes mid-query: nothing here kills a running statement.
# Run: julia --project=. test/bulk_load_b2_live.jl
include("../src/SmartWire.jl")
using .SmartWire
using Dates
const SW = SmartWire
hosts = filter(!isempty, split(get(ENV, "SMARTWIRE_TEST_HOSTS", ""), ","))
isempty(hosts) && (println("set SMARTWIRE_TEST_HOSTS"); exit(2))
const DB = get(ENV, "SMARTWIRE_TEST_DB", "")
isempty(DB) && (println("set SMARTWIRE_TEST_DB"); exit(2))
fails = 0
function check(ok, what)
    global fails += ok ? 0 : 1
    println(ok ? "ok   " : "FAIL ", what); flush(stdout)
end
threw(f) = try f(); nothing catch e; e end
emsg(e) = e === nothing ? "no error" : e isa SW.SmartWireError ? "$(e.msg) [$(e.sqlstate)]" : sprint(showerror, e)
conn(h; kw...) = SW.connect(host=String(h), database=DB, user=ENV["SMARTWIRE_TEST_USER"],
                            password=ENV["SMARTWIRE_TEST_PASSWORD"]; kw...)
qry(c, sql) = SW.query(c, sql)
nn(x) = ismissing(x) ? nothing : x            # query gives missing for NULL
count_rows(c, t) = parse(Int, string(qry(c, "SELECT COUNT(*) FROM $t").rows[1][1]))
const NAMES = ["ICX_JULIA_B2_NEW", "ICX_JULIA_B2_EX", "ICX_JULIA_B2_CSV", "ICX_JULIA_B2_M", "ICX_JULIA_B2_TX",
               "ICX_JULIA_B2_STRAßE"]
left(c) = [String(r[1]) for r in qry(c, "SELECT TABLENAME FROM _V_TABLE WHERE TABLENAME LIKE 'ICX_JULIA_B2%'").rows]

for h in hosts
    println("--- appliance ", findfirst(==(h), hosts))
    c = conn(h)
    ver = String(qry(c, "SELECT version() AS version").rows[1][1])
    println("    ", match(r"Release [0-9.]+", ver).match)
    drop_all() = for t in NAMES
        try SW.execute(c, "DROP TABLE \"$t\"") catch end
    end
    drop_all()
    try
        # 1. every kind into a new table
        rows = [(1, 1.5, SW.Decimal(Int128(12345), 2), true, Date(2024, 1, 2), DateTime(2024, 1, 2, 3, 4, 5, 6),
                 Time(7, 8, 9), "a|b\\c", UInt8[0x01, 0x7c, 0x5c]),
                (2, -2.25, SW.Decimal(Int128(-5), 1), false, Date(1999, 12, 31), DateTime(1999, 12, 31),
                 Time(0, 0, 0, 0, 1), "line\nnext\rret", UInt8[0xff]),
                (3, nothing, nothing, nothing, nothing, nothing, nothing, "", nothing)]
        r = SW.load_rows(c, "icx_julia_b2_new", rows; columns=["id", "f", "d", "b", "dt", "ts", "tm", "txt", "bin"])
        check(r.inserted == 3 && r.sent == 3 && r.rejected == 0 && r.created, "1: 3 rows of every kind into a new table: $r")
        types = [String(x[1]) for x in qry(c, "SELECT FORMAT_TYPE FROM _V_RELATION_COLUMN WHERE NAME = 'ICX_JULIA_B2_NEW' ORDER BY ATTNUM").rows]
        println("    types: ", types)
        back = qry(c, "SELECT ID, F, D::VARCHAR(20), B, DT::VARCHAR(20), TS::VARCHAR(30), TM::VARCHAR(20), TXT, " *
                      "BIN, TXT IS NULL, LENGTH(TXT) FROM ICX_JULIA_B2_NEW ORDER BY ID").rows
        println("    back: ", repr(back))
        s1 = [string(nn(x) === nothing ? "NULL" : x) for x in back[1]]
        check(s1[1:8] == ["1", "1.5", "123.45", "true", "2024-01-02", "2024-01-02 03:04:05.006", "07:08:09", "a|b\\c"] &&
              Vector{UInt8}(back[1][9]) == UInt8[0x01, 0x7c, 0x5c],
              "1: row 1 loads back exactly: $s1")
        s2 = [string(nn(x) === nothing ? "NULL" : x) for x in back[2]]
        check(s2[1:8] == ["2", "-2.25", "-0.50", "false", "1999-12-31", "1999-12-31 00:00:00", "00:00:00.000001", "line\nnext\rret"] &&
              Vector{UInt8}(back[2][9]) == UInt8[0xff],
              "1: row 2 (LF and CR in text, microseconds, a high byte) loads back exactly: $(repr(s2))")
        check(all(ismissing, back[3][2:7]) && back[3][8] == "" && ismissing(back[3][9]) && back[3][10] == "false",
              "1: row 3: NULL in every typed column and the empty string in the text column: $(repr(back[3]))")

        # 2. an existing table with VARCHAR and NVARCHAR
        SW.execute(c, "CREATE TABLE ICX_JULIA_B2_EX (ID INTEGER, V VARCHAR(20), N NVARCHAR(20)) DISTRIBUTE ON RANDOM")
        vals = [(1, "€uro", "€ 中文"), (2, "\\N", "NULL"), (3, nothing, "\\\\N"), (4, "", "a|b"),
                (5, "x\\y", "cr\rlf\nend"), (6, "|", "")]
        r = SW.load_rows(c, "icx_julia_b2_ex", vals)
        check(r.inserted == 6 && !r.created, "2: 6 rows into the existing table: $r")
        back = qry(c, "SELECT ID, V, N, V IS NULL, N IS NULL FROM ICX_JULIA_B2_EX ORDER BY ID").rows
        got = [(parse(Int, x[1]), nn(x[2]), nn(x[3])) for x in back]
        check(got == [(Int(v[1]), v[2], v[3]) for v in vals], "2: NULL, '', backslash, delimiter, CR, LF, \\N and NULL text load back exactly: $(repr(got))")

        # 3. load_csv with a header
        dir = mktempdir()
        path = joinpath(dir, "icx.csv")
        write(path, "id,name,amount,day\n1,plain,1.25,2024-01-02\n2,\"two\nlines\",-3,2024-02-03\n\n3,\"q\"\"uote\",,2024-03-04\n4,,0.5,\n")
        r = SW.load_csv(c, "icx_julia_b2_csv", path)
        rm(dir; recursive=true)
        check(r.inserted == 4 && r.created, "3: load_csv with a header: $r")
        types = [String(x[1]) for x in qry(c, "SELECT FORMAT_TYPE FROM _V_RELATION_COLUMN WHERE NAME = 'ICX_JULIA_B2_CSV' ORDER BY ATTNUM").rows]
        println("    csv types: ", types)
        back = qry(c, "SELECT ID, NAME, AMOUNT::VARCHAR(20), DAY::VARCHAR(12) FROM ICX_JULIA_B2_CSV ORDER BY ID").rows
        check([[nn(x) for x in b] for b in back] ==
              [["1", "plain", "1.25", "2024-01-02"], ["2", "two\nlines", "-3.00", "2024-02-03"],
               ["3", "q\"uote", nothing, "2024-03-04"], ["4", nothing, "0.50", nothing]],
              "3: the CSV values load back (quoted line break, doubled quote, NULL): $(repr(back))")

        # 4. one bad row
        SW.execute(c, "CREATE TABLE ICX_JULIA_B2_M (ID INTEGER, V VARCHAR(3)) DISTRIBUTE ON RANDOM")
        e = threw(() -> SW.load_rows(c, "icx_julia_b2_m", [(1, "ok"), (2, "toolong"), (3, "ok")]))
        check(e isa SW.SmartWireError && e.bad_rows !== nothing && length(e.bad_rows) == 1 && e.bad_rows[1].row == 2,
              "4: max_errors 0: one bad row fails the load and names row 2: $(emsg(e))")
        e isa SW.SmartWireError && e.bad_rows !== nothing && println("    bad row: ", e.bad_rows[1])
        check(!occursin("toolong", emsg(e)), "4: the error message holds no field value")
        check(string(qry(c, "SELECT 1").rows[1][1]) == "1" && count_rows(c, "ICX_JULIA_B2_M") == 0,
              "4: the connection works after the failure; no row was loaded")
        r = SW.load_rows(c, "icx_julia_b2_m", [(1, "ok"), (2, "toolong"), (3, "ok")]; max_errors=1)
        check(r.inserted == 2 && r.rejected == 1 && length(r.bad_rows) == 1 && r.bad_rows[1].row == 2,
              "4: max_errors 1: the bad row is counted: $r $(r.bad_rows)")
        check(count_rows(c, "ICX_JULIA_B2_M") == 2, "4: the two good rows are in the table")

        # 5. the caller's transaction rolls back the load
        SW.execute(c, "CREATE TABLE ICX_JULIA_B2_TX (ID INTEGER) DISTRIBUTE ON RANDOM")
        e = threw(() -> SW.transaction(c) do
            rr = SW.load_rows(c, "icx_julia_b2_tx", [(1,), (2,)])
            check(rr.inserted == 2, "5: the load in the transaction inserts 2 rows")
            error("the caller fails")
        end)
        check(e isa ErrorException && count_rows(c, "ICX_JULIA_B2_TX") == 0 && !c.in_tx,
              "5: the rollback of the caller's transaction removes the loaded rows: $(emsg(e))")

        # 5b. a load that fails in the caller's transaction marks it failed
        SW.execute(c, "BEGIN")
        SW.execute(c, "INSERT INTO ICX_JULIA_B2_TX VALUES (9)")
        e = threw(() -> SW.load_rows(c, "icx_julia_b2_m", [(7, "toolong")]))
        check(e isa SW.SmartWireError && c.in_tx && c.tx_failed, "5b: a failed load in the caller's transaction marks it failed: $(emsg(e))")
        e = threw(() -> SW.execute(c, "COMMIT"))
        # COMMIT of a failed transaction throws 40000; the driver rolls it back (#237).
        check(e isa SW.SmartWireError && occursin("not committed", e.msg) && !c.in_tx, "5b: COMMIT then throws, nothing is committed: $(emsg(e))")
        check(count_rows(c, "ICX_JULIA_B2_TX") == 0 && count_rows(c, "ICX_JULIA_B2_M") == 2,
              "5b: the caller's row and the load are both rolled back")

        # 6. a plain lower-case name with U+00DF
        SW.execute(c, "CREATE TABLE icx_julia_b2_straße (ID INTEGER) DISTRIBUTE ON RANDOM")
        r = SW.load_rows(c, "icx_julia_b2_straße", [(1,), (2,), (3,)])
        check(r.inserted == 3 && !r.created && r.table == "\"$(String(qry(c, "SELECT CURRENT_SCHEMA").rows[1][1]))\".\"ICX_JULIA_B2_STRAßE\"",
              "6: a plain lower-case name with U+00DF loads into the upper-case table: $(r.table)")
        check(count_rows(c, "ICX_JULIA_B2_STRAßE") == 3, "6: the rows are in ICX_JULIA_B2_STRAßE")
    catch err
        check(false, "the run stopped: " * sprint(showerror, err))
    finally
        drop_all()
        rest = left(c)
        check(isempty(rest), "no ICX_JULIA_B2_* object is left: $rest")
        SW.close(c)
    end
end
println(fails == 0 ? "all ok" : "$fails failure(s)")
exit(fails == 0 ? 0 : 1)
