# Test for #238 (the Julia part): connect errors must say what failed.
#
# 1. security_level outside 0..3 (4, 9, -1) or a Bool must throw before any
#    network I/O. Before the fix level 4 reached the server, which answered
#    'E' + "Incorrect request type" with NO length field, and the driver read
#    "Inco" as a length: "malformed server message: length 1231971183".
# 2. The handshake error text arrives in three shapes (live NPS 7.2 and 11.2,
#    2026-12-08): unframed text up to a NUL (secure session, bad password),
#    and framed with a marker and a length (a wrong database name, after the
#    login). The old auth loop took only the bytes already buffered, often ONE
#    byte, so the reason was "" (wrong database) or "P" (bad password).
# 3. An empty server text still says what failed.
#
# Offline: a loopback fake appliance. It sends 'E' first and the rest 0.2 s
# later, as two TCP segments, the way the live appliances did.
# Run: julia --project=. test/connect_errors_238_test.jl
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
cstr(s) = vcat(Vector{UInt8}(s), [0x00])
send(s, b) = (write(s, b); flush(s))

# scenario: what the fake answers. `accepts` counts TCP connections.
mutable struct Fake
    srv::Sockets.TCPServer
    port::Int
    accepts::Int
end

function serve(scenario::String, s)
    h = read(s, 4)
    while true                      # handshake frames until CLIENT_DONE
        body = read(s, be32(h) - 4)
        op = (Int(body[1]) << 8) | Int(body[2])
        op == 0x03E8 && break
        if op == 0x000B && scenario == "secure_session"
            send(s, UInt8['E']); sleep(0.2); send(s, cstr("Incorrect request type"))
            return
        end
        # the length-only shape: [int32 length][text], then the session ends
        if op == 0x000B && scenario == "length_only"
            send(s, UInt8['E']); sleep(0.2); send(s, vcat(i32(23), cstr("Incorrect request type")))
            sleep(0.2); close(s); return
        end
        # the length-only shape with length 0: four zero bytes, then EOF
        if op == 0x000B && scenario == "length_zero"
            send(s, UInt8['E']); sleep(0.2); send(s, zeros(UInt8, 4))
            sleep(0.2); close(s); return
        end
        send(s, UInt8['N'])
        h = read(s, 4)
    end
    if scenario == "wrong_database"
        # live: after the login, 'E' + marker + int32 length + text
        send(s, vcat(UInt8['R'], i32(0))); sleep(0.05)
        send(s, UInt8['E']); sleep(0.2)
        send(s, vcat(zeros(UInt8, 4), i32(50), cstr("FATAL 1:  Database \"NOSUCHDB237\" does not exist.\n")))
    elseif scenario == "bad_password"
        send(s, vcat(UInt8['R'], i32(3)))           # cleartext password
        read(s, 4 + 2)                              # the password frame
        send(s, UInt8['E']); sleep(0.2)
        send(s, cstr("Password authentication failed for user 'u'"))
    elseif scenario == "empty_reason"
        send(s, vcat(UInt8['R'], i32(0))); sleep(0.05)
        send(s, UInt8['E']); sleep(0.2)
        send(s, vcat(zeros(UInt8, 4), i32(1), [0x00]))
    end
    sleep(0.5)
    close(s)
end

function fake(scenario)
    srv = listen(ip"127.0.0.1", 0)
    f = Fake(srv, Int(getsockname(srv)[2]), 0)
    @async while true
        s = try accept(srv) catch; break end
        f.accepts += 1
        @async serve(scenario, s)
    end
    f
end

connerr(f; level=0, password="p") = try
    SmartWire.connect(host="127.0.0.1", port=f.port, database="NOSUCHDB237", user="u",
                      password=password, security_level=level)
    nothing
catch e
    e
end
emsg(e) = e isa SmartWire.SmartWireError ? e.msg : string(e)

@async (sleep(60); println(stderr, "FAILED: watchdog"); exit(1))

# 1. security_level outside 0..3 or a Bool: an error at once, no connection.
f = fake("none")
connerr(f; level=5)    # compile the path once, so the timing below measures the driver
connerr(f; level=false)    # the Bool method too: Julia compiles connect again for that type
for bad in (4, 9, -1, true)
    t0 = time()
    e = connerr(f; level=bad)
    check(e isa SmartWire.SmartWireError && occursin("security_level", emsg(e)) &&
          occursin("0 to 3", emsg(e)), "1: security_level=$bad must throw a clear error, got $(emsg(e))")
    check(time() - t0 < 1.0, "1: security_level=$bad must fail at once")
end
sleep(0.2)
check(f.accepts == 0, "1: an invalid security_level must not open a connection ($(f.accepts) opened)")

# 2a. The server refuses the secure-session request: unframed text.
e = connerr(fake("secure_session"); level=2)
check(occursin("Incorrect request type", emsg(e)) && !occursin("malformed", emsg(e)),
      "2a: the secure-session refusal must show the server text, got $(emsg(e))")

# 2b. A wrong database name: framed text after the login.
e = connerr(fake("wrong_database"))
check(occursin("Database \"NOSUCHDB237\" does not exist", emsg(e)),
      "2b: a wrong database must show the server text, got $(emsg(e))")

# 2c. A bad password: unframed text after the password.
e = connerr(fake("bad_password"))
check(occursin("Password authentication failed for user 'u'", emsg(e)),
      "2c: a bad password must show the whole server text, got $(emsg(e))")

# 2d. The length-only shape (review SHOULD 4), length 0 included: never a
# hang, and the text (or "no reason") is shown.
t0 = time()
e = connerr(fake("length_only"); level=2)
check(occursin("Incorrect request type", emsg(e)), "2d: the length-only text, got $(emsg(e))")
e = connerr(fake("length_zero"); level=2)
check(occursin("the server gave no reason", emsg(e)), "2d: length 0 gives no reason, got $(emsg(e))")
check(time() - t0 < 5.0, "2d: the length-only reads must not hang")

# 3. An empty server text still says what failed.
e = connerr(fake("empty_reason"))
check(e isa SmartWire.SmartWireError && occursin("no reason", emsg(e)) && occursin("NOSUCHDB237", emsg(e)),
      "3: an empty server reason must still name what failed, got $(emsg(e))")

if failures == 0
    println("ok connect_errors_238")
else
    println(stderr, "$failures check(s) failed")
    exit(1)
end
