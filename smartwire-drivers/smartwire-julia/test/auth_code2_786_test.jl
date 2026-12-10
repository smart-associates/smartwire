# Test for #786: NPS sends auth code 2 (or 7) for a Kerberos user and for a
# user name that does not exist. The error text must name both causes and
# must not hold the password. A loopback fake appliance sends the code.
# Run: julia --project=. test/auth_code2_786_test.jl
include("../src/SmartWire.jl")
using .SmartWire
using Sockets

failures = 0
function check(ok::Bool, what::String)
    global failures
    ok && return
    failures += 1
    println(stderr, "FAILED: $what")
end

be32(b) = (Int(b[1]) << 24) | (Int(b[2]) << 16) | (Int(b[3]) << 8) | Int(b[4])
i32(v) = reinterpret(UInt8, [hton(Int32(v))])

function serve(code, s)
    h = read(s, 4)
    while true                      # handshake frames until CLIENT_DONE
        body = read(s, be32(h) - 4)
        op = (Int(body[1]) << 8) | Int(body[2])
        op == 0x03E8 && break
        write(s, UInt8['N']); flush(s)
        h = read(s, 4)
    end
    write(s, vcat(UInt8['R'], i32(code))); flush(s)
    sleep(0.5)
    close(s)
end

@async (sleep(60); println(stderr, "FAILED: watchdog"); exit(1))

for code in (2, 7)
    srv = listen(ip"127.0.0.1", 0)
    port = Int(getsockname(srv)[2])
    @async begin
        s = try accept(srv) catch; nothing end
        s === nothing || serve(code, s)
    end
    msg = try
        SmartWire.connect(host="127.0.0.1", port=port, database="SWTEST", user="NOUSER786",
                          password="secretpw786")
        "no error"
    catch e
        e isa SmartWire.SmartWireError ? e.msg : string(e)
    end
    close(srv)
    check(occursin("check the user name, or connect with Kerberos", msg), "code $code names both causes: $msg")
    check(occursin("'NOUSER786'", msg) && occursin("code $code", msg), "code $code names the user and the code: $msg")
    check(!occursin("secretpw786", msg), "code $code: no password in the text")
end

if failures == 0
    println("ok: auth_code2_786_test")
else
    println(stderr, "$failures failure(s)")
    exit(1)
end
