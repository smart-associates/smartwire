#!/usr/bin/env julia
# Live proof of external-table path containment (GH #5), both generations.
#
# Negative-paired: an allowed unload must still work, and a path outside the
# allowlist must be REFUSED with nothing written. The traversal and
# sibling-sharing-the-prefix cases are explicit, because a naive string-prefix
# check passes both.
#
#   SMARTWIRE_TEST_HOSTS="a,b" julia --project=. test/exttab_contain_e2e.jl
include(joinpath(@__DIR__, "..", "src", "SmartWire.jl"))
using .SmartWire

hosts = split(get(ENV, "SMARTWIRE_TEST_HOSTS", ""), ',', keepempty=false)
if isempty(hosts)
    println("set SMARTWIRE_TEST_HOSTS"); exit(2)
end
failures = 0

for host_ss in hosts
    host = String(host_ss)
    tag = replace(host, "." => "_")
    allowed = "/tmp/sw_allowed_$(getpid())_$tag"
    sibling = allowed * "evil"          # shares the prefix, is NOT inside
    mkpath(allowed); mkpath(sibling)
    inside = joinpath(allowed, "unload.dat")

    c = SmartWire.connect(host=host, database="DEVELOPMENT", user="admin",
                          password="password", local_data_dir=allowed)
    try SmartWire.query(c, "DROP TABLE jl_contain_t") catch end
    SmartWire.query(c, "CREATE TABLE jl_contain_t (i int, v varchar(10))")
    SmartWire.query(c, "INSERT INTO jl_contain_t VALUES (1, 'a')")

    unload(p) = "CREATE EXTERNAL TABLE '$p' USING (REMOTESOURCE 'odbc' DELIMITER '|' " *
                "ENCODING 'internal') AS SELECT i, v FROM jl_contain_t"

    try
        SmartWire.query(c, unload(inside))
        if isfile(inside) && filesize(inside) > 0
            println("[$host] [OK] unload inside local_data_dir -> written normally")
        else
            println("[$host] [FAIL] unload inside -> no data written"); global failures += 1
        end
    catch e
        println("[$host] [FAIL] unload inside -> $e"); global failures += 1
    end

    for (label, path) in [("outside local_data_dir", "/tmp/sw_escape_$(getpid()).dat"),
                          ("sibling sharing the prefix", joinpath(sibling, "unload.dat")),
                          ("..-traversal", joinpath(allowed, "..", "sw_trav_$(getpid()).dat"))]
        isfile(path) && rm(path)
        try
            SmartWire.query(c, unload(path))
            println("[$host] [FAIL] $label -> the unload was ALLOWED"); global failures += 1
        catch e
            msg = sprint(showerror, e)
            if occursin("outside the configured local_data_dir", msg)
                if isfile(path)
                    println("[$host] [FAIL] $label -> refused but file created"); global failures += 1
                else
                    println("[$host] [OK] $label -> refused, nothing written")
                end
            else
                println("[$host] [FAIL] $label -> wrong error: $msg"); global failures += 1
            end
        end
    end

    # the connection must still be in sync after refusals
    try
        r = SmartWire.query(c, "SELECT 1")
        if !isempty(r.rows) && string(r.rows[1][1]) == "1"
            println("[$host] [OK] connection still in sync after refusals")
        else
            println("[$host] [FAIL] connection desynced"); global failures += 1
        end
    catch e
        println("[$host] [FAIL] connection unusable after refusals -> $e"); global failures += 1
    end

    try SmartWire.query(c, "DROP TABLE jl_contain_t") catch end
    SmartWire.close(c)
    rm(allowed, recursive=true, force=true); rm(sibling, recursive=true, force=true)
end

println(failures == 0 ? "\nall checks passed" : "\n$failures CHECK(S) FAILED")
exit(failures == 0 ? 0 : 1)
