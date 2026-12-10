# Offline test for #466 (an unload replaces the file; a relative name
# resolves against local_data_dir), #488 (SET DATESTYLE is refused before the
# send) and #450 (tcp_keepalive values). A loopback socket plays the appliance.
# Run: julia --project=. test/unload_datestyle_466_test.jl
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

function unload(dir, path; overwrite=false, stamp=false)
    pl = Vector{UInt8}(path)
    (err, _, c) = session(dir, conn -> begin
            write(conn, zeros(UInt8, 26), pk(length(pl) + 1), pl, 0x00)
            read(conn, 4)
            write(conn, zeros(UInt8, 4), pk(1), pk(7), Vector{UInt8}("PAYLOAD"), pk(3))
        end, c -> begin
            overwrite && (c.unload_overwrite = true)
            stamp && (c.unload_timestamp = true)
            io = SmartWire.ext_unload_init(c)
            SmartWire.ext_unload_data(c, io)
        end)
    (err, c)
end

# #466 + #656: with unload_overwrite=true, two unloads into a file with old
# content leave one copy of the data.
for with_root in (true, false)
    r = realpath(mktempdir())
    t = joinpath(r, "out.txt")
    write(t, repeat("OLD-ROW\n", 5))
    for _ in 1:2
        (err, c) = unload(with_root ? r : nothing, t; overwrite=true)
        check(err === nothing && c.ext_refused === nothing, "#466 unload ($with_root): $err $(c.ext_refused)")
    end
    check(read(t, String) == "PAYLOAD", "#466 unload replaces the file (root=$with_root): $(repr(read(t, String)))")
end
# #656 (coordinator rule): even with unload_overwrite and no local_data_dir,
# a symlink is refused and its target keeps its content.
if !Sys.iswindows()
    r = realpath(mktempdir())
    victim = joinpath(r, "victim656.txt"); write(victim, "VICTIM")
    link = joinpath(r, "link656.txt"); symlink(victim, link)
    (err, c) = unload(nothing, link; overwrite=true)
    check(c.ext_refused !== nothing && occursin("symbolic link", c.ext_refused),
          "#656 overwrite through a symlink must be refused: $err $(c.ext_refused)")
    check(read(victim, String) == "VICTIM", "#656 the link target changed: $(repr(read(victim, String)))")
end
# #656 (owner decision): with unload_timestamp, a taken name goes to
# NAME.YYYYMMDD-HHMMSS, then NAME.YYYYMMDD-HHMMSS.2; the old file stays. With
# unload_overwrite too, overwrite wins.
using Logging, Test
for with_root in (true, false)
    r = realpath(mktempdir())
    t = joinpath(r, "ts656.txt"); write(t, "OLD")
    for k in 1:2
        lg = Test.TestLogger()
        (err, c) = Logging.with_logger(lg) do
            unload(with_root ? r : nothing, t; stamp=true)
        end
        check(err === nothing && c.ext_refused === nothing, "#656 stamp (root=$with_root): $err $(c.ext_refused)")
        names = filter(x -> startswith(x, "ts656.txt."), readdir(r))
        check(length(names) == k && all(x -> occursin(r"^ts656\.txt\.\d{8}-\d{6}(\.2)?$", x), names),
              "#656 stamp names (root=$with_root): $names")
        check(any(l -> any(x -> occursin(x, string(l.message)), names), lg.logs), "#656 stamp warning names the file")
        k == 2 && check(any(endswith(".2"), names) || length(unique(first.(names, 25))) == 2, "#656 second stamp: $names")
    end
    check(read(t, String) == "OLD", "#656 stamp keeps the old file")
    (err, c) = unload(with_root ? r : nothing, t; stamp=true, overwrite=true)
    check(read(t, String) == "PAYLOAD", "#656 overwrite wins over the stamp: $(read(t, String))")
end
# #656: by default an unload never replaces an existing file. The statement
# fails with an error that names the path and the option; the old content
# stays. A new file is still created.
for with_root in (true, false)
    r = realpath(mktempdir())
    t = joinpath(r, "keep656.txt")
    write(t, "OLD-ROW\n")
    (err, c) = unload(with_root ? r : nothing, t)
    why = something(c.ext_refused, "")
    check(occursin(t, why) && occursin("unload_overwrite", why),
          "#656 existing file refused (root=$with_root): $err $(repr(c.ext_refused))")
    check(read(t, String) == "OLD-ROW\n", "#656 old content kept (root=$with_root): $(repr(read(t, String)))")
    n = joinpath(r, "new656.txt")
    (err, c) = unload(with_root ? r : nothing, n)
    check(err === nothing && c.ext_refused === nothing && read(n, String) == "PAYLOAD",
          "#656 a new file is created (root=$with_root): $err $(c.ext_refused)")
    # A FIFO is not overwritten by a write, so an existing FIFO stays allowed.
    if !Sys.iswindows()
        f = joinpath(r, "fifo656")
        run(`mkfifo $f`)
        # #656 review: a FIFO with no reader must not hang. The statement fails
        # with a clear reason, and the session stays usable (the drain ran).
        for ow in (false, true)
            t0 = time()
            (err, c) = unload(with_root ? r : nothing, f; overwrite=ow)
            check(time() - t0 < 5 && c.ext_refused !== nothing && occursin("no reader", c.ext_refused),
                  "#656 FIFO with no reader (root=$with_root, overwrite=$ow): $err $(c.ext_refused)")
            check(err === nothing, "#656 FIFO with no reader: the stream must drain: $err")
        end
        # The reader is a separate process: a FIFO open blocks until both ends exist.
        rd = open(`timeout 20 cat $f`)
        sleep(1)   # the open no longer waits for a reader (#656 review): let cat open first
        (err, c) = unload(with_root ? r : nothing, f)
        got = read(rd, String)
        check(err === nothing && c.ext_refused === nothing && got == "PAYLOAD",
              "#656 an existing FIFO is accepted (root=$with_root): $err $(c.ext_refused) $(repr(got))")
    end
end
let r = realpath(mktempdir())
    (err, c) = unload(r, "rel466.txt")
    f = joinpath(r, "rel466.txt")
    check(c.ext_refused === nothing && isfile(f) && read(f, String) == "PAYLOAD",
          "#466 a relative name resolves against local_data_dir: $(c.ext_refused)")
    isfile("rel466.txt") && rm("rel466.txt")
end

# #488: detection, and the refusal before any byte is sent.
for q in ("SET DATESTYLE TO 'GERMAN'", "set datestyle='SQL, DMY'", "  /* c */ Set  DateStyle = ISO",
          "select 1; SET DATESTYLE TO SQL", "SET SESSION DATESTYLE TO 'SQL'", "-- x\nset datestyle to german")
    check(SmartWire.sets_datestyle(q), "#488 not detected: $q")
end
for q in ("select 'SET DATESTYLE TO SQL'", "-- SET DATESTYLE TO SQL\nselect 1", "SET TIME ZONE 'UTC'",
          "select datestyle from t", "select 1 as \"x;set datestyle\"", "SHOW DATESTYLE")
    check(!SmartWire.sets_datestyle(q), "#488 false refusal: $q")
end
let
    (err, got, _) = session(nothing, conn -> nothing, c -> SmartWire.query(c, "SET DATESTYLE TO 'GERMAN'"))
    check(err isa SmartWire.SmartWireError && occursin("#488", err.msg) && isempty(got),
          "#488 query refuses SET DATESTYLE, nothing sent: $err $(length(got)) bytes")
end

# #450: tcp_keepalive values.
for v in ("no", "NO", "off", "false", "0", " Off ", false)
    check(SmartWire.parse_keepalive(v) === false, "#450 $(repr(v)) is off")
end
for v in ("yes", "On", "TRUE", "1", true)
    check(SmartWire.parse_keepalive(v) === true, "#450 $(repr(v)) is on")
end
for v in ("maybe", "2", "", "nein")
    ok = try SmartWire.parse_keepalive(v); false catch e; e isa SmartWire.SmartWireError end
    check(ok, "#450 $(repr(v)) refused")
end
# The connect entry point refuses a bad value before any I/O (port 1 is never dialled).
let ok = try SmartWire.connect(host="127.0.0.1", port=1, database="d", user="u", tcp_keepalive="maybe"); false
         catch e; e isa SmartWire.SmartWireError && occursin("tcp_keepalive", e.msg) end
    check(ok, "#450 connect refuses tcp_keepalive=\"maybe\" before any I/O")
end

println(failures == 0 ? "unload_datestyle_466_test: all passed" : "unload_datestyle_466_test: $failures failed")
exit(failures == 0 ? 0 : 1)
