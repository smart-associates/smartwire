# Regression test for #63: a cleartext 'N' answer to SSL_NEGOTIATE is fatal
# when the caller asked for certificate verification (ssl_verify ca/full or
# ssl_root_cert), at every security_level. Offline: a loopback TCP server plays
# an on-path attacker that answers 'N' to every handshake frame.
# Run: julia --project=. test/ssl_strip_63_test.jl
include("../src/SmartWire.jl")
using .SmartWire
using Sockets

# #889: the missing path is inside a fresh temporary directory, so no other
# process on a shared host can have created it.
const MISSING_PEM = joinpath(mktempdir(), "ca.pem")

failures = 0
function check(ok::Bool, msg::String)
    global failures
    ok && return
    failures += 1
    println(stderr, "FAILED: $msg")
end

be32(b) = (Int(b[1]) << 24) | (Int(b[2]) << 16) | (Int(b[3]) << 8) | Int(b[4])

# Returns (error_or_nothing, bytes of the frame after SSL_NEGOTIATE or nothing).
function strip_session(; kw...)
    srv = listen(ip"127.0.0.1", 0)
    port = Int(getsockname(srv)[2])
    after = Channel{Any}(1)
    @async begin
        s = accept(srv)
        try
            for _ in 1:3
                n = be32(read(s, 4)); read(s, n - 4); write(s, UInt8('N'))
            end
            h = read(s, 4)
            put!(after, length(h) == 4 ? read(s, be32(h) - 4) : nothing)
        catch
            put!(after, nothing)
        finally
            close(s)
        end
    end
    err = nothing
    try
        SmartWire.connect(; host="127.0.0.1", port=port, database="D", user="u",
                          password="p", kw...)
    catch e
        err = e
    end
    # A refused connect does not close its socket, so the fake server can
    # wait for ever: wait at most 5 s. No frame in that time means none sent.
    timedwait(() -> isready(after), 5.0)
    a = isready(after) ? take!(after) : nothing
    close(srv)
    return err, a
end

for kw in ((security_level=2, ssl_verify="ca"),
           (security_level=2, ssl_verify=" FULL "),
           (security_level=0, ssl_root_cert=MISSING_PEM))
    err, a = strip_session(; kw...)
    msg = err === nothing ? "" : sprint(showerror, err)
    check(occursin("certificate verification was requested", msg), "$kw: must refuse 'N', got $msg")
    check(a === nothing || isempty(a), "$kw: no frame may follow the stripped 'N', got $a")
    println("ok #63 'N' refused $kw")
end
err, a = strip_session(security_level=2, ssl_verify="none")
check(a !== nothing && length(a) >= 3 && a[1:3] == UInt8[0x00, 0x03, UInt8('u')],
      "control: USER frame expected, got $a")
println("ok #63 control: level 2 without verification still continues")

# #56: a DBOS field size above 64 KiB is refused at descriptor parse
desc56(fs) = vcat(reinterpret(UInt8, hton.(Int32[0,0,0,0,0,0,0,0,1])), reinterpret(UInt8, hton.(Int32[21,fs,0,0,0,0,0,0,0])))
for fs in (65537, 2147483647, -1)
    e = try SmartWire.dbos_parse(Vector{UInt8}(desc56(fs))); nothing catch ex; ex end
    check(e !== nothing && occursin("field size", sprint(showerror, e)), "field size $fs: must raise, got $e")
end
check(SmartWire.dbos_parse(Vector{UInt8}(desc56(65536))).num_fields == 1, "control: 65536 parses")
println("ok #56 Julia field size bounded")

# #72: the varying index is bounded and every step must move forward
vdesc(idx) = Vector{UInt8}(vcat(reinterpret(UInt8, hton.(Int32[0,0,0,0,0,0,2,0,1])), reinterpret(UInt8, hton.(Int32[16,10,0,idx,0,0,0,0,0]))))
for (idx, want) in ((2147483647, "varying index"), (-1, "varying index"), (1, "varying field length 0"))
    t = @elapsed e = try SmartWire.field_pos(SmartWire.dbos_parse(vdesc(idx)), zeros(UInt8, 4), 1); nothing catch ex; ex end
    check(e !== nothing && occursin(want, sprint(showerror, e)) && t < 2, "#72 idx $idx: want '$want' fast, got $e after $(round(t; digits=2)) s")
end
check(SmartWire.field_pos(SmartWire.dbos_parse(vdesc(1)), UInt8[0,0,4,0,UInt8('a'),UInt8('b')], 1) == 6, "#72 control: one 4-byte field walks to 6")
println("ok #72 Julia varying walk bounded")

# #68: a server length outside 0..1 GiB is refused before any allocation
using Sockets
let srv = listen(Sockets.localhost, 0)
    port = Int(getsockname(srv)[2])
    peer = @async accept(srv)
    sock = connect(Sockets.localhost, port)
    srvside = fetch(peer)
    c = SmartWire.Connection(sock, C_NULL, C_NULL, "h", "d", "u", nothing, nothing, false)
    for (hdr, label) in ((Int32(0x7FFFFFF0), "2 GiB"), (Int32(-1), "negative"))
        write(srvside, hton(hdr)); write(srvside, UInt8[1, 2, 3]); flush(srvside)
        t = @elapsed e = try SmartWire.read_body(c); nothing catch ex; ex end
        check(e !== nothing && occursin("out of range", sprint(showerror, e)) && t < 2, "#68 $label length: must be refused at once, got $e after $(round(t; digits=2)) s")
        readavailable(sock)
    end
    close(sock); close(srvside); close(srv)
end
println("ok #68 Julia read length bounded")

exit(failures == 0 ? 0 : 1)
