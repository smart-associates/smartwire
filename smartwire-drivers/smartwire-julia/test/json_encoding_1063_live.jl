# Live check for #1063 (contract 9.11): JSON, JSONB and JSONPATH on NPS 11.2.
# A JSON value whose characters all exist in LATIN9 comes in LATIN9; any
# other value comes in UTF-8. With json_encoding=auto both read as their
# text, in the table path and in the text-row path, and nothing throws.
# json_encoding=utf8 gives 22021 for the LATIN9 value and keeps the
# transaction. NPS 7.2 has no JSON types: the host is skipped.
# Hosts: SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
# SMARTWIRE_TEST_DB (required). Makes only I1063_J and I1063_JB and drops them.
# Run: julia --project=. test/json_encoding_1063_live.jl
include("../src/SmartWire.jl")
using .SmartWire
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
conn(h; kw...) = SW.connect(host=String(h), database=DB, user=ENV["SMARTWIRE_TEST_USER"],
                            password=ENV["SMARTWIRE_TEST_PASSWORD"]; kw...)
drop(c) = for t in ("I1063_J", "I1063_JB")
    try SW.query(c, "DROP TABLE " * t) catch end
end
const L9 = "{\"a\":\"café €\"}"        # every character exists in LATIN9
const U8 = "{\"a\":\"é ż\"}"           # 'ż' does not exist in LATIN9

for (hi, h) in enumerate(hosts)
    println("== host ", hi)
    c = conn(h)
    v = SW.query(c, "SELECT VERSION()").rows[1][1]
    m = match(r"Release (\d+)", v)
    if m === nothing || parse(Int, m.captures[1]) < 11
        println("   skipped: no JSON types before NPS 11 (", v, ")")
        SW.close(c)
        continue
    end
    try
        drop(c)
        # One table for each type: NPS refuses a record with both (size limit).
        SW.query(c, "CREATE TABLE I1063_J (K INT, J JSON)")
        SW.query(c, "CREATE TABLE I1063_JB (K INT, B JSONB)")
        for t in ("I1063_J", "I1063_JB")
            SW.query_params(c, "INSERT INTO $t VALUES (1, ?)", [L9])
            SW.query_params(c, "INSERT INTO $t VALUES (2, ?)", [U8])
        end
        r = SW.query(c, "SELECT J FROM I1063_J ORDER BY K")
        b = SW.query(c, "SELECT B FROM I1063_JB ORDER BY K")
        check(r.rows[1][1] == L9, "auto, table path, JSON stored in LATIN9: $(repr(r.rows[1][1]))")
        check(r.rows[2][1] == U8, "auto, table path, JSON stored in UTF-8: $(repr(r.rows[2][1]))")
        check(occursin("café €", b.rows[1][1]) && occursin("é ż", b.rows[2][1]), "auto, table path, JSONB: $(repr(b.rows[1][1])) $(repr(b.rows[2][1]))")
        for (name, val) in (("LATIN9", L9), ("UTF-8", U8))
            r = SW.query_params(c, "SELECT CAST(? AS JSON) AS J", [val])
            check(r.rows == [[val]], "auto, text-row path, $name value: $(repr(r.rows)) (OID $(r.columns[1][2]))")
        end
        r = SW.query(c, "SELECT CAST('\$.a' AS JSONPATH) AS P")
        # NPS gives the path back in its own form, with the key quoted.
        check(r.rows == [["\$.\"a\""]], "JSONPATH reads: $(repr(r.rows))")
        SW.close(c)

        c = conn(h; json_encoding="utf8")
        SW.query(c, "BEGIN")
        e = threw(() -> SW.query(c, "SELECT J FROM I1063_J WHERE K = 1"))
        check(e isa SW.SmartWireError && e.sqlstate == "22021" && occursin("JSON", e.msg),
              "utf8: the LATIN9 value gives 22021: $(e === nothing ? "no error" : e.msg)")
        check(c.in_tx && !c.tx_failed && SW.query(c, "SELECT J FROM I1063_J WHERE K = 2").rows == [[U8]],
              "utf8: the transaction is not marked failed, and the UTF-8 value reads")
        SW.query(c, "COMMIT")
        SW.close(c)

        c = conn(h; json_encoding="latin9")
        check(SW.query(c, "SELECT J FROM I1063_J WHERE K = 1").rows == [[L9]], "latin9: the LATIN9 value reads")
    catch e
        global fails += 1
        println("FAIL unexpected error: ", sprint(showerror, e))
    finally
        c.closed && (c = conn(h))
        drop(c)
        r = SW.query(c, "SELECT COUNT(*) FROM _V_TABLE WHERE TABLENAME IN ('I1063_J', 'I1063_JB')")
        check(r.rows == [["0"]], "the table is dropped")
        SW.close(c)
    end
end
println(fails == 0 ? "all ok" : "$fails failure(s)")
exit(fails == 0 ? 0 : 1)
