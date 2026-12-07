#!/usr/bin/env julia
# Live #134 phase 2: forward-secrecy warning and require_forward_secrecy.
# For each host: connect at security_level 3 without the option (count the
# warnings, run SELECT 1), then with require_forward_secrecy=true. A host
# that gave the warning must refuse with the option; a host without the
# warning must connect with the option. Light queries only.
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=SWTEST \
#   [SMARTWIRE_TEST_EXPECT="nofs,fs"] julia --project=. test/forward_secrecy_e2e.jl
include(joinpath(@__DIR__, "..", "src", "SmartWire.jl"))
using .SmartWire
using Logging
using Test: TestLogger

hosts = split(get(ENV, "SMARTWIRE_TEST_HOSTS", ""), ',', keepempty=false)
user = get(ENV, "SMARTWIRE_TEST_USER", "")
password = get(ENV, "SMARTWIRE_TEST_PASSWORD", "")
db = get(ENV, "SMARTWIRE_TEST_DB", "SWTEST")
expect = split(get(ENV, "SMARTWIRE_TEST_EXPECT", ""), ',', keepempty=false)
if isempty(hosts) || isempty(user) || isempty(password)
    println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD")
    exit(2)
end

failed = 0
for (i, h) in enumerate(hosts)
    global failed
    host = String(h)
    logger = TestLogger(min_level=Logging.Warn)
    value = with_logger(logger) do
        try
            c = SmartWire.connect(; host=host, database=db, user=user, password=password,
                                  security_level=3)
            v = SmartWire.query(c, "SELECT 1").rows[1][1]
            SmartWire.close(c)
            v
        catch e
            "error: " * sprint(showerror, e)
        end
    end
    warnings = count(r -> occursin("TLS session without forward secrecy", string(r.message)),
                     logger.logs)
    fs = warnings == 0
    println("host $i: default -> SELECT 1 = $value, forward-secrecy warnings = $warnings")
    (string(value) == "1" && warnings <= 1) || (failed += 1)
    if i <= length(expect) && expect[i] != (fs ? "fs" : "nofs")
        println("host $i: FAILED expected $(expect[i])")
        failed += 1
    end
    try
        c = SmartWire.connect(; host=host, database=db, user=user, password=password,
                              security_level=3, require_forward_secrecy=true)
        v = SmartWire.query(c, "SELECT 1").rows[1][1]
        SmartWire.close(c)
        println("host $i: require_forward_secrecy -> connected, SELECT 1 = $v")
        fs || (failed += 1)
    catch e
        msg = sprint(showerror, e)
        println("host $i: require_forward_secrecy -> refused: $msg")
        (!fs && occursin("forward secrecy", msg)) || (failed += 1)
    end
end
println(failed == 0 ? "PASS" : "FAIL ($failed)")
exit(failed == 0 ? 0 : 1)
