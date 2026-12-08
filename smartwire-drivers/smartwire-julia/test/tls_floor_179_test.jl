# Test for #179: the driver's TLS context has a TLS 1.2 minimum and OpenSSL
# security level 1, not 0. Both appliances refuse TLS 1.0 and 1.1, and
# neither needs level 0 (measured in #179). The test reads the settings back
# from a context that the driver's own configure_tls_ctx! configured, so it
# does not depend on the crypto policy of the host.
# Run: julia --project=. test/tls_floor_179_test.jl
include("../src/SmartWire.jl")
using .SmartWire

failures = 0
function check(ok::Bool, msg::String)
    global failures
    ok && return
    failures += 1
    println(stderr, "FAILED: $msg")
end

const SSL_CTRL_GET_MIN_PROTO_VERSION = Cint(130)

method = @ccall "libssl".TLS_client_method()::Ptr{Cvoid}
ctx = @ccall "libssl".SSL_CTX_new(method::Ptr{Cvoid})::Ptr{Cvoid}
check(ctx != C_NULL, "SSL_CTX_new failed")
SmartWire.configure_tls_ctx!(ctx)
lvl = @ccall "libssl".SSL_CTX_get_security_level(ctx::Ptr{Cvoid})::Cint
minv = @ccall "libssl".SSL_CTX_ctrl(ctx::Ptr{Cvoid}, SSL_CTRL_GET_MIN_PROTO_VERSION::Cint,
                                    0::Clong, C_NULL::Ptr{Cvoid})::Clong
@ccall "libssl".SSL_CTX_free(ctx::Ptr{Cvoid})::Cvoid
check(lvl == 1, "security level must be 1, got $lvl")
check(minv == 0x0303, "minimum protocol must be TLS 1.2 (0x0303), got $(repr(minv))")
println("ok #179 TLS context: minimum TLS 1.2, security level 1")

# A server that offers only TLS 1.0 or only TLS 1.1 (a rack without
# enable_tls_v12) is refused, and the error names the fix. The fake is
# test/fake_tls_nps.py.
const HELPER = joinpath(@__DIR__, "fake_tls_nps.py")
const FIX = "set enable_tls_v12 = true in postgresql.conf (NPS 7.x) and restart"
for (v, name) in (("1.0", "TLS 1.0"), ("1.1", "TLS 1.1"))
    proc = open(`python3 -I $HELPER --cipher AES256-SHA --tls $v`, "r")
    first = readline(proc)
    startswith(first, "PORT ") || error("helper did not start: $first")
    port = parse(Int, split(first)[2])
    err = nothing
    try
        c = SmartWire.connect(; host="127.0.0.1", port=port, database="D", user="u",
                              password="p", security_level=2)
        SmartWire.close(c)
    catch e
        err = e
    end
    res = readline(proc)
    wait(proc)
    check(startswith(res, "RESULT ERROR"), "$name: the client must not negotiate $name, server: $res")
    msg = err === nothing ? "no error" : sprint(showerror, err)
    check(occursin(FIX, msg), "$name: the error must name the fix, got: $msg")
    println("ok #179 $name-only server refused, the error names the fix")
end

# Non-TLS bytes after 'S' (a plaintext 'E' frame, a proxy, the wrong port):
# OpenSSL says "wrong version number" or "record layer failure". That is not a
# TLS version problem, so the error must not name enable_tls_v12.
let
    proc = open(`python3 -I $HELPER --cipher AES256-SHA256 --tls plain`, "r")
    first = readline(proc)
    startswith(first, "PORT ") || error("helper did not start: $first")
    port = parse(Int, split(first)[2])
    err = nothing
    try
        c = SmartWire.connect(; host="127.0.0.1", port=port, database="D", user="u",
                              password="p", security_level=2)
        SmartWire.close(c)
    catch e
        err = e
    end
    readline(proc)
    wait(proc)
    msg = err === nothing ? "no error" : sprint(showerror, err)
    check(!occursin("enable_tls_v12", msg), "non-TLS answer: the error must not name enable_tls_v12, got: $msg")
    check(occursin("non-TLS bytes after accepting TLS; check the host and port", msg),
          "non-TLS answer: the error must say to check the host and port, got: $msg")
    println("ok #179 non-TLS bytes after S: no enable_tls_v12 text, the error names host and port")
end

exit(failures == 0 ? 0 : 1)
