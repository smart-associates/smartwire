# Regression test (#522): with local_data_dir set, a good external-table load
# raised "path refused" at the end, after the server had committed the rows.
# The server sends its load log (.nzlog) for a directory of its own (/tmp by
# default), outside local_data_dir. The driver now writes the log under the
# same base name INSIDE local_data_dir, and skips a log that it cannot write
# with a warning. The load never fails for the log (Go #333 / PR #361 rule).
# Offline: a loopback socket plays the appliance.
# Run: julia --project=. test/logfile_522_test.jl
include("../src/SmartWire.jl")
using .SmartWire
using Sockets
using Logging, Test

failures = 0
function check(ok::Bool, msg::String)
    global failures
    ok && return
    failures += 1
    println(stderr, "FAILED: $msg")
end

pk(v::Integer) = UInt8[(v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF]

# The body of an 'e' message after its type and marker: log directory (NUL
# counted), log file name, type 1 (.nzlog), one chunk, end of stream.
function logbody(dir, name, content)
    d = Vector{UInt8}(dir)
    vcat(pk(length(d) + 1), d, 0x00, Vector{UInt8}(name), 0x00, pk(1),
         pk(length(content)), Vector{UInt8}(content), pk(0))
end

function receive(dir, body)
    server = listen(Sockets.localhost, 0)
    port = getsockname(server)[2]
    t = @async begin
        conn = accept(server)
        write(conn, body); flush(conn)
        read(conn)
        close(conn)
    end
    sock = Sockets.connect(Sockets.localhost, port)
    c = SmartWire.Connection(sock, C_NULL, C_NULL, "h", "SYSTEM", "u", dir, nothing, false)
    err = nothing
    logger = Test.TestLogger()
    try
        Logging.with_logger(logger) do
            SmartWire.ext_receive_log(c)
        end
    catch e
        err = e
    end
    # the stream is in step: the next byte is the one after the log message
    close(sock)
    timedwait(() -> istaskdone(t), 10.0)
    close(server)
    (err, c, logger)
end

base = mktempdir()
root = realpath(mkpath(joinpath(base, "root")))

# 1. The log lands inside local_data_dir; no refusal.
(err, c, _) = receive(root, logbody("/tmp", "SWXD_L.SWTEST", "load log text\n"))
check(err === nothing, "log of a good load: no error, got $err")
check(c.ext_refused === nothing, "log of a good load: no refusal recorded, got $(c.ext_refused)")
check(isfile(joinpath(root, "SWXD_L.SWTEST.nzlog")) &&
      read(joinpath(root, "SWXD_L.SWTEST.nzlog"), String) == "load log text\n",
      "the log is written inside local_data_dir")
check(!isfile("/tmp/SWXD_L.SWTEST.nzlog"), "nothing is written in the server's directory")
println("ok log_written_inside_local_data_dir")

# 2. A log that cannot be written: a warning, no error, no refusal.
mkpath(joinpath(root, "BLOCK.SWTEST.nzlog"))      # a directory with the log's name
(err, c, logger) = receive(root, logbody("/tmp", "BLOCK.SWTEST", "x"))
check(err === nothing, "unwritable log: no error, got $err")
check(c.ext_refused === nothing, "unwritable log: no refusal, got $(c.ext_refused)")
check(any(r -> occursin("log file", string(r.message)), logger.logs),
      "unwritable log: a warning names the log file")
println("ok unwritable_log_is_a_warning")

# 3. A name with a path part cannot leave local_data_dir.
(err, c, _) = receive(root, logbody("/tmp", "../evil", "x"))
check(err === nothing && c.ext_refused === nothing, "path part: no error")
check(isfile(joinpath(root, "evil.nzlog")) && !isfile(joinpath(base, "evil.nzlog")),
      "a log name with a path part stays inside local_data_dir")
println("ok log_name_cannot_escape")

# 4. #656: an existing log file is never replaced, and a symlink with the
# log's name is never followed. The log goes to NAME.2 (then NAME.3), and a
# warning names the new file. The load does not fail.
write(joinpath(root, "OLD.SWTEST.nzlog"), "old log\n")
for (k, txt) in ((2, "new"), (3, "newer"))
    (err, c, logger) = receive(root, logbody("/tmp", "OLD.SWTEST", txt))
    used = joinpath(root, "OLD.SWTEST.nzlog.$k")
    check(err === nothing && c.ext_refused === nothing, "#656 existing log: no error, got $err $(c.ext_refused)")
    check(read(joinpath(root, "OLD.SWTEST.nzlog"), String) == "old log\n", "#656 existing log keeps its content")
    check(isfile(used) && read(used, String) == txt, "#656 the log goes to $used")
    check(any(r -> occursin(used, string(r.message)), logger.logs), "#656 the warning names $used")
end
if !Sys.iswindows()
    plain = realpath(mktempdir())
    victim = joinpath(base, "victim656.txt")
    write(victim, "VICTIM")
    symlink(victim, joinpath(plain, "LNK.SWTEST.nzlog"))
    (err, c, logger) = receive(nothing, logbody(plain, "LNK.SWTEST", "evil"))
    check(err === nothing, "#656 symlink log: no error, got $err")
    check(read(victim, String) == "VICTIM", "#656 a log symlink is not followed: $(repr(read(victim, String)))")
    check(read(joinpath(plain, "LNK.SWTEST.nzlog.2"), String) == "evil", "#656 the log beside a symlink goes to .2")
end
# #656 review: a FIFO with the log's name counts as taken: the log goes to
# NAME.2 and is kept, with and without local_data_dir.
if !Sys.iswindows()
    for ldd in (true, false)
        d = realpath(mktempdir())
        run(`mkfifo $(joinpath(d, "FF.LOGDB.nzlog"))`)
        (err, c, logger) = receive(ldd ? d : nothing, logbody(d, "FF.LOGDB", "kept"))
        two = joinpath(d, "FF.LOGDB.nzlog.2")
        check(err === nothing && c.ext_refused === nothing && isfile(two) && read(two, String) == "kept",
              "#656 a FIFO log name is taken (root=$ldd): $err $(c.ext_refused) $(readdir(d))")
    end
end
println("ok existing_log_not_replaced_656")

failures == 0 || (println(stderr, "$failures FAILED"); exit(1))
println("all ok")
