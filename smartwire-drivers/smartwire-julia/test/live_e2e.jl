# Live E2E against both appliance generations: connect+auth, typed
# real-table decode (dbos), NULL, injection-safe params, external tables.
include("../src/SmartWire.jl")
using .SmartWire

function run(host)
    c = SmartWire.connect(host=host, database="DEVELOPMENT",
                        user="admin", password="password")
    try SmartWire.execute(c, "DROP TABLE julia_e2e_t") catch; end

    SmartWire.execute(c, "CREATE TABLE julia_e2e_t (i1 byteint, i8 bigint, " *
        "f8 double precision, num numeric(12,3), big numeric(30,5), b bool, " *
        "d date, t time, ts timestamp, ch char(6), vc varchar(20), " *
        "nvc nvarchar(20), nul int)")
    n = SmartWire.execute(c, "INSERT INTO julia_e2e_t VALUES (7, 9000000000, " *
        "2.25, 1234.567, 1234567890123456789.98765, true, '2026-07-22', " *
        "'13:45:06', '2026-07-22 13:45:06.5', 'ab', 'café €', '数据 €', NULL)")
    n == 1 || error("insert count $n != 1")

    res = SmartWire.query(c, "SELECT * FROM julia_e2e_t")
    row = res.rows[1]
    want = ["7", "9000000000", "2.25", "1234.567", "1234567890123456789.98765",
            "true", "2026-07-22", "13:45:06", "2026-07-22 13:45:06.5",
            "ab    ", "café €", "数据 €"]
    for (i, w) in enumerate(want)
        got = coalesce(row[i], "<null>")
        got == w || error("col$i: want [$w] got [$got]")
    end
    ismissing(row[13]) || error("col13 expected NULL")

    # injection-safe params
    p = SmartWire.query_params(c, "SELECT ?::varchar(40) AS a, ?::int AS b",
                             ["o'brien; DROP TABLE x--", 2026])
    p.rows[1][1] == "o'brien; DROP TABLE x--" || error("param str")
    p.rows[1][2] == "2026" || error("param int")

    # external tables round-trip
    f = "/tmp/julia_exttab_$(replace(host, "." => "_")).dat"
    rm(f, force=true)
    SmartWire.execute(c, "CREATE EXTERNAL TABLE '$f' USING (REMOTESOURCE 'odbc' " *
        "DELIMITER '|' ENCODING 'internal') AS SELECT i8, nvc FROM julia_e2e_t")
    try SmartWire.execute(c, "DROP TABLE julia_e2e_dst") catch; end
    SmartWire.execute(c, "CREATE TABLE julia_e2e_dst (i8 bigint, nvc nvarchar(20))")
    SmartWire.execute(c, "INSERT INTO julia_e2e_dst SELECT * FROM EXTERNAL '$f' " *
        "(i8 bigint, nvc nvarchar(20)) USING (REMOTESOURCE 'odbc' DELIMITER '|' " *
        "ENCODING 'internal')")
    back = SmartWire.query(c, "SELECT i8, nvc FROM julia_e2e_dst")
    (back.rows[1][1] == "9000000000" && back.rows[1][2] == "数据 €") ||
        error("exttab: $(back.rows[1])")
    rm(f, force=true)

    SmartWire.execute(c, "DROP TABLE julia_e2e_t")
    SmartWire.execute(c, "DROP TABLE julia_e2e_dst")
    SmartWire.close(c)
end

fail = false
# Hosts come from the environment so no lab address is committed.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" julia live_e2e.jl
hosts_env = get(ENV, "SMARTWIRE_TEST_HOSTS", "")
if isempty(hosts_env)
    println("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances")
    exit(2)
end
for host in String.(split(hosts_env, ","))
    try
        run(host)
        println("[$host] [OK]")
    catch e
        println("[$host] [FAIL] ", sprint(showerror, e))
        global fail = true
    end
end
exit(fail ? 1 : 0)
