# A small loopback fake appliance for the #816 and #817 tests. It does the
# login (with BackendKeyData 'K'), answers each query with a function of the
# test, and records every CancelRequest that arrives on a second connection.
# Include it after `include("../src/SmartWire.jl"); using .SmartWire`.
using Sockets

# (#986) No test reads the session files of the real machine: an empty value
# switches the machine file and the user file off (contract section 4).
ENV["SMARTWIRE_SESSION_MACHINE_FILE"] = ""
ENV["SMARTWIRE_SESSION_USER_FILE"] = ""

const FAKE_PID = Int32(816)
const FAKE_KEY = Int32(0x0816BEEF)

be32(b) = (Int(b[1]) << 24) | (Int(b[2]) << 16) | (Int(b[3]) << 8) | Int(b[4])
i32(v) = reinterpret(UInt8, [hton(Int32(v))])
msg(t::Char, body::Vector{UInt8}=UInt8[]) =
    vcat(UInt8[UInt8(t), 0xFF, 0xFF, 0xFF, 0xFF], i32(length(body)), body)
cstr(s) = vcat(Vector{UInt8}(s), [0x00])
tagmsg(t) = msg('C', cstr(t))
ready() = msg('Z')
errmsg(t) = msg('E', cstr(t * "\n"))
# A row descriptor with one INT8 column (PG OID 20) per name.
rowdesc(names...) = msg('T', vcat(UInt8[0, length(names)],
    reduce(vcat, [vcat(cstr(n), i32(20), UInt8[0, 8], i32(-1), [0x00]) for n in names])))
# A PG-style text row: every value present.
function datarow(vals...)
    n = length(vals)
    bm = zeros(UInt8, cld(n, 8))
    for i in 1:n
        bm[(i-1)÷8+1] |= 0x80 >> ((i-1) % 8)
    end
    msg('D', vcat(bm, reduce(vcat, [vcat(i32(length(string(v)) + 4), Vector{UInt8}(string(v))) for v in vals])))
end

mutable struct FakeNps
    srv::Sockets.TCPServer
    port::Int
    handler::Function          # (fake, socket, sql) -> nothing
    seen::Vector{String}
    cancels::Int
    eof::Bool                  # the main connection was closed by the client
    main::Union{TCPSocket,Nothing}
    on_cancel::Function        # (fake) -> nothing, runs after a CancelRequest
end

send(f::FakeNps, data) = f.main === nothing ? false :
    (try write(f.main, data); flush(f.main); true catch; false end)

function fake_main_conn(f::FakeNps, s, head)
    h = head
    while true
        n = be32(h)
        body = read(s, n - 4)
        op = (Int(body[1]) << 8) | Int(body[2])
        op == 0x03E8 && break
        write(s, UInt8('N')); flush(s)
        h = read(s, 4)
    end
    write(s, vcat(UInt8['R'], i32(0), msg('K', vcat(i32(FAKE_PID), i32(FAKE_KEY))), ready())); flush(s)
    f.main = s
    buf = UInt8[]
    while true
        i = findfirst(==(0x00), buf)
        if i === nothing
            more = try readavailable(s) catch; UInt8[] end
            if isempty(more)
                f.eof = true; f.main = nothing
                return
            end
            append!(buf, more)
            continue
        end
        sql = String(buf[6:i-1])
        buf = buf[i+1:end]
        push!(f.seen, sql)
        if startswith(lowercase(sql), "set ")
            write(s, vcat(tagmsg("SET VARIABLE"), ready())); flush(s)
        else
            f.handler(f, s, sql)
        end
    end
end

function fake_nps(handler::Function; on_cancel::Function = f -> nothing)
    srv = listen(ip"127.0.0.1", 0)
    f = FakeNps(srv, Int(getsockname(srv)[2]), handler, String[], 0, false, nothing, on_cancel)
    @async while true
        s = try accept(srv) catch; break end
        @async try
            head = read(s, 4)
            if length(head) == 4 && be32(head) == 16
                rest = read(s, 12)
                if be32(rest[1:4]) == 80877102
                    f.cancels += 1
                    f.on_cancel(f)
                end
                close(s)
            elseif length(head) == 4
                fake_main_conn(f, s, head)
            end
        catch e
            e isa Base.IOError || e isa EOFError || @warn "fake appliance" exception = e
        end
    end
    f
end

fake_conn(f::FakeNps; kw...) = SmartWire.connect(host="127.0.0.1", port=f.port, database="D",
                                          user="u", password="p", tcp_keepalive=false; kw...)

failures = 0
function check(ok::Bool, what::String)
    global failures
    if ok
        println("ok   ", what); flush(stdout)
    else
        failures += 1
        println(stderr, "FAILED: ", what)
    end
end
