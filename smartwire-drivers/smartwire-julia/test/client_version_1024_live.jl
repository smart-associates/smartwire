# Live check for #1024: the driver announces CLIENT_VERSION 'Release 12.0.5.0'
# as its first session statement. NPS 11.2 then sends JSON, JSONB and
# JSONPATH values (before, it refused them: "Client does not support JSON
# datatype"). NPS 7.2 has no JSON types: there the check is that the login
# still works and that the server keeps the version.
# Hosts: SMARTWIRE_TEST_HOSTS (comma list), user SMARTWIRE_TEST_USER, password
# SMARTWIRE_TEST_PASSWORD, database SMARTWIRE_TEST_DB (required). Makes only
# I1024_JSON (NPS 11 and later) and drops it. Small queries only.
# Run: julia --project=. test/client_version_1024_live.jl
include("../src/SmartWire.jl")
using .SmartWire
hosts = filter(!isempty, split(get(ENV, "SMARTWIRE_TEST_HOSTS", ""), ","))
isempty(hosts) && (println("set SMARTWIRE_TEST_HOSTS"); exit(2))
const DB = get(ENV, "SMARTWIRE_TEST_DB", "")
isempty(DB) && (println("set SMARTWIRE_TEST_DB"); exit(2))
fails = 0
function check(ok, what)
    global fails += ok ? 0 : 1
    println(ok ? "ok   " : "FAIL ", what); flush(stdout)
end
conn(h) = SmartWire.connect(host=String(h), database=DB, user=ENV["SMARTWIRE_TEST_USER"],
                            password=ENV["SMARTWIRE_TEST_PASSWORD"])
drop(c) = try SmartWire.query(c, "DROP TABLE I1024_JSON") catch end

for h in hosts
    println("== host ", findfirst(==(h), hosts))
    c = conn(h)
    json = false
    try
        v = SmartWire.query(c, "SELECT VERSION()").rows[1][1]
        m = match(r"Release (\d+)", v)
        major = m === nothing ? 0 : parse(Int, m.captures[1])
        println("   server major release ", major)
        json = major >= 11
        if json
            r = SmartWire.query(c, "SELECT '{\"a\":1}'::JSON AS J, '{\"b\":2}'::JSONB AS JB, " *
                                   "'\$.a'::JSONPATH AS JP")
            check(length(r.rows) == 1 && occursin("\"a\"", r.rows[1][1]) &&
                  occursin("\"b\"", r.rows[1][2]) && occursin("a", r.rows[1][3]),
                  "text row JSON, JSONB, JSONPATH = $(repr(r.rows)), types $(repr(r.columns))")
            # One column per table: each JSON type has a fixed size near 64 KB,
            # and a row of NPS holds at most 64 KB.
            # The values hold a character outside LATIN9 (ż): NPS then keeps
            # the UTF-8 bytes. See utf8_strict_1002_live.jl for the LATIN9 case.
            for (t, v, want) in [("JSON", "{\"a\":\"café ż €\"}", "café ż €"),
                                 ("JSONB", "{\"b\":[1,2],\"c\":\"ż\"}", "ż"),
                                 ("JSONPATH", "\$.\"ż\"[0]", "ż")]
                drop(c)
                SmartWire.query(c, "CREATE TABLE I1024_JSON (K INT, V $t)")
                SmartWire.query_params(c, "INSERT INTO I1024_JSON VALUES (1, ?)", [v])
                r = SmartWire.query(c, "SELECT V FROM I1024_JSON")
                check(length(r.rows) == 1 && occursin(want, r.rows[1][1]),
                      "table $t = $(repr(r.rows)), type $(repr(r.columns))")
            end
        else
            r = SmartWire.query(c, "SELECT 1 AS ONE")
            check(r.rows == [["1"]], "NPS 7: the login with CLIENT_VERSION works")
        end
        check(!c.closed && !c.tx_failed, "the connection is healthy")
    catch e
        global fails += 1
        println("FAIL unexpected error: ", sprint(showerror, e))
    finally
        c.closed && (c = conn(h))
        if json
            drop(c)
            r = SmartWire.query(c, "SELECT COUNT(*) FROM _V_TABLE WHERE TABLENAME = 'I1024_JSON'")
            check(r.rows == [["0"]], "the table is dropped")
        end
        SmartWire.close(c)
    end
end
println(fails == 0 ? "all ok" : "$fails failure(s)")
exit(fails == 0 ? 0 : 1)
