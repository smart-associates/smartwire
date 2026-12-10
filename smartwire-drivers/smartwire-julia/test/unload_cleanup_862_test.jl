# Offline test for #862: a failed unload removes the file that the statement
# created by an exclusive create, so the same unload can run again. The name is
# removed only when it still points at the created file; a success keeps the
# file; overwrite mode never removes; an error of a LATER statement keeps the
# file of an earlier one. With and without local_data_dir. A loopback socket
# plays the appliance.
# Run: julia --project=. test/unload_cleanup_862_test.jl
include("../src/SmartWire.jl")
using .SmartWire
using Sockets

failures = 0
function check(ok::Bool, msg::String)
    global failures
    ok && return
    failures += 1
    println(stderr, "FAILED: $msg")
end
pk(v::Integer) = UInt8[(v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF]
frame(t, body) = vcat(UInt8[t, 0xFF, 0xFF, 0xFF, 0xFF], body)

# One unload statement. mode: :ok, :fail (server error), :tag_then_fail (a tag, then an error).
function unload(dir, path, mode; overwrite=false)
    server = listen(Sockets.localhost, 0)
    port = getsockname(server)[2]
    pl = Vector{UInt8}(path)
    t = @async begin
        conn = accept(server)
        read(conn, 1)
        while true                       # the query text: up to its NUL
            read(conn, 1)[1] == 0x00 && break
        end
        write(conn, frame('u', vcat(zeros(UInt8, 26), pk(length(pl) + 1), pl, 0x00)))
        read(conn, 4)
        write(conn, frame('U', vcat(zeros(UInt8, 4), pk(1), pk(4), Vector{UInt8}("a,b\n"), pk(3))))
        if mode == :tag_then_fail
            tag = Vector{UInt8}("INSERT 0 1\0")
            write(conn, frame('C', vcat(pk(length(tag)), tag)))
        end
        if mode != :ok
            txt = Vector{UInt8}("ERROR:  a value holds the delimiter\0")
            write(conn, frame('E', vcat(pk(length(txt)), txt)))
        end
        write(conn, frame('Z', pk(0)))
        flush(conn)
        read(conn)
        close(conn)
    end
    sock = Sockets.connect(Sockets.localhost, port)
    c = SmartWire.Connection(sock, C_NULL, C_NULL, "h", "SYSTEM", "u", dir, nothing, false)
    overwrite && (c.unload_overwrite = true)
    err = nothing
    try
        SmartWire.query(c, "insert into x select * from ext")
    catch e
        err = e
    end
    try close(sock) catch end
    timedwait(() -> istaskdone(t), 10.0)
    close(server)
    (err, c)
end

mktempdir() do d0
    d = realpath(d0)
    for root in (d, nothing)
        tag = root === nothing ? "no local_data_dir" : "local_data_dir set"
        target = joinpath(d, root === nothing ? "out0.csv" : "out1.csv")
        name = root === nothing ? target : basename(target)
        (err, _) = unload(root, name, :fail)
        check(err isa SmartWire.SmartWireError && occursin("delimiter", err.msg) && !occursin("could not remove", err.msg),
              "$tag: the server error stays the error ($(err === nothing ? "none" : sprint(showerror, err)))")
        check(!isfile(target), "$tag: the failed unload removed its file")
        (err, _) = unload(root, name, :ok)
        check(err === nothing && read(target, String) == "a,b\n", "$tag: the same unload works now and keeps the file")
        rm(target)

        # two statements: the first unloads fine and its tag arrives, the second fails
        (err, _) = unload(root, name, :tag_then_fail)
        check(err !== nothing && isfile(target), "$tag: an error of a later statement keeps the earlier unload")
        isfile(target) && rm(target)

        # a swapped name: the cleanup keeps the other file
        c = SmartWire.Connection(Sockets.TCPSocket(), C_NULL, C_NULL, "h", "SYSTEM", "u", nothing, nothing, false)
        write(target, "partial")
        open(target) do io
            SmartWire.unl_record!(c, io)
        end
        mv(target, target * ".orig")      # not a delete: a freed inode can be reused for the new file
        write(target, "someone else")
        note = SmartWire.unl_cleanup!(c)
        check(note === nothing && read(target, String) == "someone else", "$tag: a swapped name is not removed")
        rm(target)

        # a swapped parent directory: the old file goes, the new file stays
        sub = joinpath(d, root === nothing ? "sub0" : "sub1")
        mkdir(sub)
        write(joinpath(sub, "out.csv"), "partial")
        open(joinpath(sub, "out.csv")) do io
            SmartWire.unl_record!(c, io)
        end
        mv(sub, sub * "_moved")
        mkdir(sub)
        write(joinpath(sub, "out.csv"), "someone else")
        SmartWire.unl_cleanup!(c)
        check(read(joinpath(sub, "out.csv"), String) == "someone else" && !isfile(joinpath(sub * "_moved", "out.csv")),
              "$tag: a swapped parent directory: the old file goes, the new file stays")

        # overwrite mode: a failed unload keeps the file
        write(target, "old\n")
        (err, _) = unload(root, name, :fail; overwrite=true)
        check(err !== nothing && isfile(target), "$tag: with unload_overwrite a failed unload keeps the file")
        rm(target)
    end
end

if failures == 0
    println("ok: unload_cleanup_862_test")
else
    println(stderr, "$failures failure(s)")
    exit(1)
end
