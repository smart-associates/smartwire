# Regression test for #51: local_data_dir must refuse a symlink or a hard link
# at the final path component and must check the OPENED file. Offline: a
# loopback TCP socket plays the appliance and a temp directory plays
# local_data_dir. Run: julia --project=. test/local_data_dir_51_test.jl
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

# One conversation. `script(conn)` plays the appliance; `body(c)` runs the driver
# call. Returns (error_or_nothing, bytes_the_server_got, connection).
function session(dir, script, body)
    server = listen(Sockets.localhost, 0)
    port = getsockname(server)[2]
    got = UInt8[]
    t = @async begin
        conn = accept(server)
        script(conn)
        flush(conn)
        append!(got, read(conn))      # until the client closes
        close(conn)
    end
    sock = Sockets.connect(Sockets.localhost, port)
    c = SmartWire.Connection(sock, C_NULL, C_NULL, "h", "SYSTEM", "u", dir, nothing, false)
    err = nothing
    try
        body(c)
    catch e
        err = e
    end
    try close(sock) catch end
    timedwait(() -> istaskdone(t), 10.0)
    close(server)
    (err, got, c)
end

# #656: these cases set unload_overwrite, so the link and containment guards
# still fire on an existing name. Without it, the #656 refusal of an existing
# file comes first (unload_datestyle_466_test covers that refusal).
function unload(dir, path; overwrite=true)
    pl = Vector{UInt8}(path)
    (err, _, c) = session(dir, conn -> begin
            write(conn, zeros(UInt8, 26), pk(length(pl) + 1), pl, 0x00)
            read(conn, 4)
            write(conn, zeros(UInt8, 4), pk(1), pk(7), Vector{UInt8}("PAYLOAD"), pk(3))
        end, c -> begin
            c.unload_overwrite = overwrite
            io = SmartWire.ext_unload_init(c)
            SmartWire.ext_unload_data(c, io)
        end)
    (err, c)
end

function load(dir, path)
    session(dir, conn -> begin
            write(conn, pk(0), Vector{UInt8}(path), 0x00, pk(1))
            read(conn, 4)
            # the block size. (#266) After an EXTAB_ERROR frame the rest of the
            # server's answer is read by run_query, not by ext_load_file.
            write(conn, pk(1), pk(4096))
        end, c -> begin
            SmartWire.ext_load_file(c)
            # (#266) A failed load records its reason; run_query raises it at
            # 'Z'. Raise it here, as run_query does.
            c.ext_refused === nothing || throw(SmartWire.SmartWireError(c.ext_refused))
        end)
end

slurp(f) = read(f, String)

base = mktempdir()
root = realpath(mkpath(joinpath(base, "root")))
outside = mkpath(joinpath(base, "outside"))
secret = joinpath(outside, "secret.txt")
write(secret, "SECRET")

# ---- controls: plain file and FIFO inside the root still work ----------------
(err, c) = unload(root, joinpath(root, "plain.dat"))
check(err === nothing && c.ext_refused === nothing && slurp(joinpath(root, "plain.dat")) == "PAYLOAD",
      "unload to a plain file inside root must work: $err $(c.ext_refused)")
println("ok #51 control: unload to a plain file")

write(joinpath(root, "in.dat"), "HELLO")
(err, got, _) = load(root, joinpath(root, "in.dat"))
check(err === nothing && got == vcat(pk(1), pk(5), Vector{UInt8}("HELLO"), pk(3)),
      "load of a plain file inside root must work: $err")
println("ok #51 control: load of a plain file")

if !Sys.iswindows()
    fifo = joinpath(root, "out.fifo")
    run(`mkfifo $fifo`)
    # the reader is a separate process: opening a FIFO for write blocks until it exists
    out = joinpath(base, "fifo.got")
    p = run(pipeline(`cat $fifo`, stdout=out), wait=false)
    sleep(1)   # #656: the open fails at once without a reader, so let cat open first
    (err, c) = unload(root, fifo)
    wait(p)
    check(err === nothing && c.ext_refused === nothing && slurp(out) == "PAYLOAD",
          "unload to a FIFO inside root must work: $err $(c.ext_refused)")
    println("ok #51 control: unload to a FIFO")
end

# ---- symlink at the final component, pointing outside ------------------------
function symlink_cases(tag)
    link = joinpath(root, "link_$tag.dat")
    symlink(secret, link)
    (err, got, _) = load(root, link)
    check(err !== nothing && length(got) >= 4 && got[1:4] == pk(2) &&
          !occursin("SECRET", String(copy(got))),
          "$tag: load through a final symlink must send EXTAB_ERROR and no data: $err")
    (err, c) = unload(root, link)
    check(c.ext_refused !== nothing && occursin("symbolic link", c.ext_refused),
          "$tag: unload through a final symlink must be refused: $(c.ext_refused)")
    check(slurp(secret) == "SECRET", "$tag: unload through a final symlink must not write the target")
    victim = joinpath(outside, "victim_$tag.txt")
    symlink(victim, joinpath(root, "dangling_$tag.dat"))
    (_, c) = unload(root, joinpath(root, "dangling_$tag.dat"))
    check(c.ext_refused !== nothing && !ispath(victim),
          "$tag: unload through a dangling symlink must not create the target")
    println("ok #51 $tag: final symlinks refused")
    link
end
link = symlink_cases("nofollow")

# ---- hard link to a file outside -----------------------------------------------
hard = joinpath(root, "hard.dat")
hard_ok = try
    hardlink = ccall(:link, Cint, (Cstring, Cstring), secret, hard) == 0
    hardlink
catch
    false
end
if hard_ok
    (err, got, _) = load(root, hard)
    check(err !== nothing && length(got) >= 4 && got[1:4] == pk(2) && !occursin("SECRET", String(copy(got))),
          "load of a hard link must send EXTAB_ERROR and no data: $err")
    println("ok #51 load: hard link refused")
    (_, c) = unload(root, hard)
    check(c.ext_refused !== nothing && occursin("link count", c.ext_refused),
          "unload to a hard link must be refused: $(c.ext_refused)")
    check(slurp(secret) == "SECRET", "unload to a hard link must not write the outside file")
    println("ok #51 unload: hard link refused")
else
    println(stderr, "SKIP hard link tests")
end

# ---- the wire frame of a refused load: fixed message, the server's file name ----
policy = "external table path refused by client policy"   # the text of the frame before #266
refused = [("final symlink", link), ("outside the root", secret),
           ("..-traversal", joinpath(root, "..", "outside", "secret.txt")),
           ("missing parent", joinpath(root, "nodir", "x.dat"))]
hard_ok && push!(refused, ("hard link", hard))
for (label, path) in refused
    local err, got
    (err, got, _) = load(root, path)
    # (#266) NPS reads exactly 12 bytes after a load request fails: the fixed
    # frame, which carries no path, no root and no errno text.
    want = vcat(pk(2), UInt8[0, 2], Vector{UInt8}("ER"), UInt8[0, 2], Vector{UInt8}("OR"))
    check(got == want, "$label: the refused load must send exactly the fixed 12-byte EXTAB_ERROR frame, got $(String(copy(got)))")
    check(err isa SmartWire.SmartWireError && occursin("refused", err.msg) && !occursin("by client policy", err.msg),
          "$label: the local error keeps the detail: $err")
end
println("ok #51 refused load sends the exact policy frame")

# ---- unset local_data_dir: behaviour unchanged ---------------------------------
(err, got, _) = load(nothing, link)
check(err === nothing && occursin("SECRET", String(copy(got))),
      "with local_data_dir unset a symlink must still be followed: $err")
println("ok #51 unset local_data_dir: unchanged")

# ---- no no-follow flag: the lstat/fstat fallback must still refuse -------------
SmartWire.EXT_NOFOLLOW_OVERRIDE[] = 0
try
    local err, got, c
    symlink_cases("fallback")
    write(joinpath(root, "fbok.dat"), "HELLO")
    (err, got, _) = load(root, joinpath(root, "fbok.dat"))
    check(err === nothing && occursin("HELLO", String(copy(got))), "fallback: a plain file must still load: $err")
    (err, c) = unload(root, joinpath(root, "fbnew.dat"))
    check(err === nothing && c.ext_refused === nothing && slurp(joinpath(root, "fbnew.dat")) == "PAYLOAD",
          "fallback: a new file must still unload: $err $(c.ext_refused)")
    if hard_ok
        (err, got, _) = load(root, hard)
        check(err !== nothing && !occursin("SECRET", String(copy(got))), "fallback: hard link load must be refused")
    end
finally
    SmartWire.EXT_NOFOLLOW_OVERRIDE[] = nothing
end

# ---- #98: a parent directory swapped for a symlink after the check ----------
# checked_ext_path approved root/swap/x; then a co-user replaced root/swap with
# a symlink to `outside`. open_ext_file is called with the approved name, as
# the driver does after the check. The opened descriptor is outside the root:
# the open must be refused for a write and for a load, and no data written.
if Sys.islinux() || Sys.isapple()
    swapdir = joinpath(root, "swap")
    mkpath(swapdir)
    approved = SmartWire.checked_ext_path(SmartWire.Connection(Sockets.TCPSocket(), C_NULL, C_NULL,
                   "h", "SYSTEM", "u", root, nothing, false), joinpath(swapdir, "x98.dat"))
    check(approved == joinpath(root, "swap", "x98.dat"), "#98 setup: the check approves the path: $approved")
    rm(swapdir; recursive=true)
    symlink(outside, swapdir)
    write(joinpath(outside, "in98.dat"), "SECRET98")
    for (label, name, wr) in (("write", "x98.dat", true), ("load", "in98.dat", false))
        local err, c
        (err, _, c) = session(root, conn -> nothing, c -> begin
                io = SmartWire.open_ext_file(c, joinpath(swapdir, name), wr, false)
                wr && (write(io, "LEAK"); flush(io))
                close(io)
            end)
        check(err isa SmartWire.ExtPathRefused && startswith(err.msg, "external-table path refused"),
              "#98 $label through a swapped parent must be refused: $err")
    end
    leaked = joinpath(outside, "x98.dat")
    # #109: not even an empty file may appear outside the root.
    check(!ispath(leaked), "#109 the write open created a file outside the root")
    # The unload entry point: refusal recorded, payload sent to the null device.
    (err, c) = unload(root, joinpath(swapdir, "y98.dat"))
    check(c.ext_refused !== nothing, "#98 unload entry point through the swapped parent is refused: $(c.ext_refused)")
    y = joinpath(outside, "y98.dat")
    check(!ispath(y), "#109 unload: a file was created outside the root")
    rm(swapdir)
    println("ok #98 swapped parent refused after the open (write and load)")
end

rm(base; recursive=true, force=true)
if failures > 0
    println(stderr, "$failures failure(s)")
    exit(1)
end
println("[OK] local_data_dir_51_test")
