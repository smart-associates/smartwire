# Live check for #488, #466 and #450: SET DATESTYLE is refused and a date
# stays ISO; two unloads (a relative and an absolute name) give the rows
# once; tcp_keepalive="no" connects. Creates only SW466_JL and drops it.
#   SMARTWIRE_TEST_HOSTS=a,b SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
#     julia --project=. test/unload_datestyle_466_e2e.jl
include("../src/SmartWire.jl")
using .SmartWire

hosts = filter(!isempty, split(get(ENV, "SMARTWIRE_TEST_HOSTS", ""), ","))
isempty(hosts) && (println("SKIP: set SMARTWIRE_TEST_HOSTS"); exit(2))
fail = false
for (i, host) in enumerate(hosts)
    dir = realpath(mktempdir())
    try
        c = SmartWire.connect(host=String(host), database=get(ENV, "SMARTWIRE_TEST_DB", "SWTEST"),
                              user=ENV["SMARTWIRE_TEST_USER"], password=ENV["SMARTWIRE_TEST_PASSWORD"],
                              local_data_dir=dir, tcp_keepalive="no")
        refused = try SmartWire.query(c, "SET DATESTYLE TO 'GERMAN'"); false
                  catch e; e isa SmartWire.SmartWireError && occursin("DATESTYLE", e.msg) end
        refused || error("SET DATESTYLE was not refused")
        d = string(SmartWire.query(c, "SELECT DATE '2024-03-04'").rows[1][1])
        startswith(d, "2024-03-04") || error("date after the refusal: $d")
        try SmartWire.query(c, "DROP TABLE SW466_JL") catch end
        SmartWire.query(c, "CREATE TABLE SW466_JL (i INTEGER, v VARCHAR(20))")
        try
            for r in ("1,'a'", "2,NULL", "3,'c,d'")
                SmartWire.query(c, "INSERT INTO SW466_JL VALUES ($r)")
            end
            for name in ("rel.txt", joinpath(dir, "abs.txt"))
                for _ in 1:2
                    SmartWire.query(c, "CREATE EXTERNAL TABLE '$name' USING (REMOTESOURCE 'odbc' " *
                        "DELIMITER '|' NULLVALUE 'NULL') AS SELECT * FROM SW466_JL")
                end
                n = length(readlines(joinpath(dir, basename(name))))
                n == 3 || error("$(basename(name)): $n lines, want 3")
            end
        finally
            SmartWire.query(c, "DROP TABLE SW466_JL")
        end
        println("host$i OK")
    catch e
        global fail = true
        println("host$i FAIL ", e isa SmartWire.SmartWireError ? e.msg : sprint(showerror, e))
    end
end
exit(fail ? 1 : 0)
