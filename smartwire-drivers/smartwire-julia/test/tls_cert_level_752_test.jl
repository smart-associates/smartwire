# Regression test for #752: a certificate check (ssl_verify ca/full or
# ssl_root_cert) needs a TLS session. Level 1 is refused before any network
# I/O, with a configuration error and no "on-path attacker" text. Level 0 asks
# for TLS (level 2 on the wire); before, it sent 0 and the server answered 'N'.
# Offline: a loopback TCP server answers 'N' and records the level asked.
# Run: julia --project=. test/tls_cert_level_752_test.jl
include("../src/SmartWire.jl")
using .SmartWire
using Sockets

# #889: the missing path is inside a fresh temporary directory, so no other
# process on a shared host can have created it.
const MISSING_PEM = joinpath(mktempdir(), "pin752.pem")

failures = 0
function check(ok::Bool, msg::String)
    global failures
    ok && return
    failures += 1
    println(stderr, "FAILED: $msg")
end

be32(b) = (Int(b[1]) << 24) | (Int(b[2]) << 16) | (Int(b[3]) << 8) | Int(b[4])

# Returns (error_or_nothing, level asked or -1 when the client never connected).
function session(; kw...)
    srv = listen(ip"127.0.0.1", 0)
    port = Int(getsockname(srv)[2])
    lvl = Channel{Int}(1)
    @async begin
        try
            s = accept(srv)
            try
                for _ in 1:2
                    n = be32(read(s, 4)); read(s, n - 4); write(s, UInt8('N'))
                end
                n = be32(read(s, 4)); body = read(s, n - 4)
                put!(lvl, be32(body[3:6]))
                write(s, UInt8('N'))
                sleep(0.5)
            finally
                close(s)
            end
        catch
        end
    end
    err = nothing
    try
        SmartWire.connect(; host="127.0.0.1", port=port, database="D", user="u",
                          password="p", kw...)
    catch e
        err = e
    end
    timedwait(() -> isready(lvl), 1.0)
    a = isready(lvl) ? take!(lvl) : -1
    close(srv)
    return err, a
end

for kw in ((ssl_verify="ca",), (ssl_verify=" FULL ",), (ssl_root_cert=MISSING_PEM,))
    err, a = session(; security_level=1, kw...)
    msg = err === nothing ? "" : sprint(showerror, err)
    check(occursin("needs TLS, but security_level=1 allows only cleartext", msg) &&
          !occursin("on-path", msg), "level 1 $kw: configuration error expected, got $msg")
    check(a == -1, "level 1 $kw: the refusal must come before any network I/O")
    println("ok #752 level 1 + $kw: refused before any I/O")
    err, a = session(; security_level=0, kw...)
    check(a == 2, "level 0 $kw: must ask for TLS (level 2), asked $a")
    println("ok #752 level 0 + $kw: asks for TLS")
end
err, a = session(; security_level=0)
check(a == 0, "control: level 0 stays 0, asked $a")
println("ok #752 control: level 0 without a certificate check is unchanged")

failures == 0 || exit(1)
