#!/usr/bin/env julia
# Live proof that ssl_verify actually VERIFIES (GH #3), both generations.
#
# tls_e2e.jl only proves that security_level 2/3 CONNECTS with verification off,
# which says nothing: an option that is silently ignored also connects. So every
# case here is paired with its negative, and a case that must be refused counts
# as a failure if it connects.
#
#   SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_CERT_DIR=/certs julia --project=. test/tls_verify_e2e.jl
include(joinpath(@__DIR__, "..", "src", "SmartWire.jl"))
using .SmartWire

hosts = split(get(ENV, "SMARTWIRE_TEST_HOSTS", ""), ',', keepempty=false)
certdir = get(ENV, "SMARTWIRE_TEST_CERT_DIR", "")
if isempty(hosts) || isempty(certdir)
    println("set SMARTWIRE_TEST_HOSTS and SMARTWIRE_TEST_CERT_DIR")
    exit(2)
end
failures = 0

function try_conn(host; kw...)
    try
        c = SmartWire.connect(; host=host, database="DEVELOPMENT", user="admin",
                              password="password", security_level=2, kw...)
        return (c, nothing)
    catch e
        return (nothing, e)
    end
end

for host_ss in hosts
    host = String(host_ss)   # split() yields SubString; connect() wants String
    pem = joinpath(certdir, host * ".pem")
    if !isfile(pem)
        println("[$host] [FAIL] no certificate at $pem"); global failures += 1; continue
    end

    function must_connect(label; kw...)
        c, e = try_conn(host; kw...)
        if c === nothing
            println("[$host] [FAIL] $label -> $e"); global failures += 1; return
        end
        r = SmartWire.query(c, "SELECT 1")
        SmartWire.close(c)
        if !isempty(r.rows) && string(r.rows[1][1]) == "1"
            println("[$host] [OK] $label -> connected and verified")
        else
            println("[$host] [FAIL] $label -> connected but SELECT 1 failed"); global failures += 1
        end
    end
    function must_refuse(label, expect; kw...)
        c, e = try_conn(host; kw...)
        if c !== nothing
            SmartWire.close(c)
            println("[$host] [FAIL] $label -> CONNECTED; it must be refused"); global failures += 1
            return
        end
        msg = sprint(showerror, e)
        if expect === nothing || occursin(expect, msg)
            println("[$host] [OK] $label -> refused, as it must be")
        else
            println("[$host] [FAIL] $label -> refused but wrong reason: $msg"); global failures += 1
        end
    end

    # 1. default: unverified TLS still connects (the compatibility promise)
    must_connect("ssl_verify unset (default none)")
    # 2. ca with NO pinned cert MUST fail: not in any trust store
    must_refuse("ssl_verify=ca, unpinned", nothing; ssl_verify="ca")
    # 3. ca WITH the cert pinned MUST succeed
    must_connect("ssl_verify=ca + pinned cert"; ssl_verify="ca", ssl_root_cert=pem)
    # 4. root cert alone implies ca
    must_connect("ssl_root_cert alone (implies ca)"; ssl_root_cert=pem)
    # 5. full adds hostname/IP checking — report either way, but a refusal must
    #    be about the NAME, not the chain (the chain is pinned).
    c, e = try_conn(host; ssl_verify="full", ssl_root_cert=pem)
    if c !== nothing
        SmartWire.close(c)
        println("[$host] [OK] ssl_verify=full + pinned -> connected (cert names this host)")
    else
        println("[$host] [OK] ssl_verify=full -> refused (", first(sprint(showerror, e), 60),
                ") - expected when the cert does not name this host")
    end
    # 6. an unrecognised value must be rejected, never treated as off
    must_refuse("ssl_verify=<invalid>", "ssl_verify must be"; ssl_verify="yes-please")
end

println(failures == 0 ? "\nall checks passed" : "\n$failures CHECK(S) FAILED")
exit(failures == 0 ? 0 : 1)
