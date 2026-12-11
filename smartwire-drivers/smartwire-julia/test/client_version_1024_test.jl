# Test for #1024 (owner decision): the first session statement after login is
# SET CLIENT_VERSION = 'Release 12.0.5.0'. NPS 11.2 decides from the client
# version whether the client can read JSON, JSONB and JSONPATH; with no
# version it refuses a JSON column. The value is the same in every driver.
# A failed SET fails the connect: the session must never run with a client
# version that the driver did not set.
# Run: julia --project=. test/client_version_1024_test.jl
include("../src/SmartWire.jl")
using .SmartWire
include("fake_nps_816.jl")

@async (sleep(120); println(stderr, "FAILED: watchdog"); exit(1))

const WANT = "SET CLIENT_VERSION = 'Release 12.0.5.0'"
check(SmartWire.CLIENT_VERSION == "Release 12.0.5.0", "the client version is Release 12.0.5.0")
check(SmartWire.CLIENT_VERSION_SQL == WANT, "the statement text is $WANT")

f = fake_nps() do f, s, sql
    write(s, vcat(rowdesc("x"), datarow(1), tagmsg("SELECT 1"), ready()))
    flush(s)
end
c = fake_conn(f)
check(!isempty(f.seen) && f.seen[1] == WANT,
      "the first statement after login is $WANT (seen: $(repr(f.seen)))")
check(count(==(WANT), f.seen) == 1, "the driver sends it once")
check(length(f.seen) >= 2 && f.seen[2] == "set nz_encoding to 'utf8'",
      "the encoding statement follows it ($(repr(f.seen)))")
SmartWire.close(c)
close(f.srv)

# The server refuses the SET: connect fails and names the statement. A small
# fake of its own, because fake_nps answers every SET with success.
srv = listen(Sockets.localhost, 0)
port = Int(getsockname(srv)[2])
@async begin
    s = accept(srv)
    h = read(s, 4)
    while true
        n = be32(h)
        body = read(s, n - 4)
        ((Int(body[1]) << 8) | Int(body[2])) == 0x03E8 && break
        write(s, UInt8('N')); flush(s)
        h = read(s, 4)
    end
    write(s, vcat(UInt8['R'], i32(0), msg('K', vcat(i32(FAKE_PID), i32(FAKE_KEY))), ready())); flush(s)
    buf = UInt8[]
    while (i = findfirst(==(0x00), buf)) === nothing
        append!(buf, readavailable(s))
    end
    write(s, vcat(errmsg("ERROR:  'CLIENT_VERSION' is not a valid option name"), ready())); flush(s)
    try read(s) catch end
    close(s)
end
e = try
    SmartWire.connect(host="127.0.0.1", port=port, database="D", user="u", password="p",
                      tcp_keepalive=false)
    nothing
catch x
    x
end
check(e isa SmartWire.SmartWireError && occursin("CLIENT_VERSION", e.msg),
      "a refused SET CLIENT_VERSION fails the connect ($(repr(e)))")
close(srv)

if failures > 0
    println(stderr, "$failures failure(s)")
    exit(1)
end
println("all ok")
