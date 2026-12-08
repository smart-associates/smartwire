# Regression test for #115: the 'l' and 'e' external-table handlers read a
# server-sent NUL-terminated file name. Without a cap a hostile server makes
# the client buffer bytes until EOF or memory exhaustion. The driver must
# refuse at MAX_EXT_NAME bytes. The helper only throws: run_query sends the
# cancel and then closes the connection (#237 review; recover_stream_237_test
# checks that through the query path).
include(joinpath(@__DIR__, "..", "src", "SmartWire.jl"))
using .SmartWire
using Sockets
const SW = SmartWire
cap = SW.MAX_EXT_NAME
fails = 0
function conn_with(payload::Vector{UInt8})
    srv = listen(ip"127.0.0.1", 0); port = getsockname(srv)[2]
    t = @async begin s = accept(srv); write(s, payload); flush(s); sleep(5); Base.close(s) end
    sock = connect(ip"127.0.0.1", port)
    c = SW.Connection(sock, C_NULL, C_NULL, "h", "d", "u", nothing, nothing, false)
    (c, srv)
end
for (f, head) in ((SW.ext_load_file, zeros(UInt8, 4)),
                  (SW.ext_receive_log, vcat(reinterpret(UInt8, [hton(Int32(2))]), UInt8['/', 0x00])))
    c, srv = conn_with(vcat(head, fill(UInt8('A'), cap * 8)))
    try
        f(c); println(stderr, "FAILED: $f returned"); global fails += 1
    catch e
        if e isa SW.SmartWireError && occursin("longer than", e.msg)
            println("ok $f: refused at the cap")
        else
            println(stderr, "FAILED: $f: $e"); global fails += 1
        end
    end
    Base.close(srv)
end
c, srv = conn_with(vcat(fill(UInt8('B'), cap - 1), UInt8[0x00]))
n = SW.read_ext_cname(c)
length(n) == cap - 1 ? println("ok: name of MAX_EXT_NAME-1 bytes accepted") :
    (println(stderr, "FAILED: boundary"); global fails += 1)
exit(fails == 0 ? 0 : 1)
