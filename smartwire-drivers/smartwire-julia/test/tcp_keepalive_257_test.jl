# Test for #257: connect() turns TCP keepalive on by default (idle 60 s,
# interval 15 s, count 4); tcp_keepalive=false leaves it off; the three
# values are options. The test connects to a loopback listener and reads
# the options back from the driver's own socket right after the driver set
# them (the handshake then fails: the listener is silent).
# Run: julia --project=. test/tcp_keepalive_257_test.jl
include("../src/SmartWire.jl")
using .SmartWire, Sockets

failures = 0
function check(ok::Bool, msg::String)
    global failures
    ok && return
    failures += 1
    println(stderr, "FAILED: $msg")
end

getopt(fd, level, opt) = (v = Ref{Cint}(0); l = Ref{Cuint}(4);
    @ccall(getsockopt(fd::Cint, level::Cint, opt::Cint, v::Ptr{Cint}, l::Ptr{Cuint})::Cint); v[])
readback(s) = (fd = reinterpret(Cint, Base._fd(s));
    (getopt(fd, 1, 9), getopt(fd, 6, 4), getopt(fd, 6, 5), getopt(fd, 6, 6)))

# Record what the real socket holds right after the driver's helper ran.
seen = Any[]
SmartWire._KEEPALIVE_OBSERVER[] = sock -> push!(seen, readback(sock))

function run_connect(; kw...)
    srv = listen(ip"127.0.0.1", 0)
    port = getsockname(srv)[2]
    @async (c = accept(srv); sleep(0.3); close(c))
    try
        SmartWire.connect(; host="127.0.0.1", port=port, database="X", user="u", password="p", kw...)
    catch
    end
    close(srv)
end

if Sys.islinux()
    run_connect()
    check(seen == [(1, 60, 15, 4)], "default connect must hold keepalive on 60/15/4, got $seen")
    empty!(seen)
    run_connect(tcp_keepalive_idle=30, tcp_keepalive_interval=5, tcp_keepalive_count=2)
    check(seen == [(1, 30, 5, 2)], "custom values must read back 30/5/2, got $seen")
else
    println("skip option read-back: Linux only")
end
empty!(seen)
run_connect(tcp_keepalive=false)
check(isempty(seen), "tcp_keepalive=false must not set keepalive, got $seen")

err = try SmartWire.connect(host="127.0.0.1", port=1, database="X", user="u", tcp_keepalive_idle=0); nothing catch e; e end
check(err isa SmartWire.SmartWireError && occursin("tcp_keepalive_idle", err.msg), "idle=0 must be refused, got $(repr(err))")

for kw in (:tcp_keepalive_interval => 0, :tcp_keepalive_count => 0, :tcp_keepalive_count => 2^40, :tcp_keepalive_idle => 2^40)
    local err = try SmartWire.connect(host="127.0.0.1", port=1, database="X", user="u"; [kw]...) ; nothing catch e; e end
    check(err isa SmartWire.SmartWireError && occursin(String(first(kw)), err.msg), "$kw must be refused with SmartWireError, got $(repr(err))")
end
# A throwing helper must not leak the socket.
let srv = listen(ip"127.0.0.1", 0), port = getsockname(srv)[2], sock = Ref{Any}(nothing)
    SmartWire._KEEPALIVE_OBSERVER[] = s -> (sock[] = s; error("boom"))
    @async accept(srv)
    err = try SmartWire.connect(host="127.0.0.1", port=port, database="X", user="u"); nothing catch e; e end
    check(err !== nothing && sock[] !== nothing && !isopen(sock[]), "socket must be closed when set_keepalive! throws")
    close(srv)
end

failures == 0 || exit(1)
println("ok #257 TCP keepalive: on by default 60/15/4, off with tcp_keepalive=false")
