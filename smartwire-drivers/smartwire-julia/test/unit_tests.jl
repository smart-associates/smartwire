# Offline unit tests: MD5 (RFC 1321), decimal/date helpers.
include("../src/SmartWire.jl")
using .SmartWire
using Sockets
hex(b) = join(string(x, base=16, pad=2) for x in b)
@assert hex(SmartWire.md5(UInt8[])) == "d41d8cd98f00b204e9800998ecf8427e"
@assert hex(SmartWire.md5(Vector{UInt8}("abc"))) == "900150983cd24fb0d6963f7d28e17f72"
@assert hex(SmartWire.md5(Vector{UInt8}("message digest"))) == "f96b697d7cb7938d525a2f31aaf161d0"
@assert SmartWire.j2date(SmartWire.date2j(2026, 7, 22)) == (2026, 7, 22)
@assert SmartWire.fmt_decimal(Int128(314), 2) == "3.14"
@assert SmartWire.fmt_decimal(Int128(-1234567), 3) == "-1234.567"
@assert SmartWire.fmt_decimal(Int128(5), 3) == "0.005"

# ---- Regression test: "auth error swallowed to a frame letter" ------------
# expect_n (and the other handshake/auth "unexpected frame" sites sharing
# read_error_body with it) used to report only the frame letter on 'E' —
# e.g. "GSS auth: expected 'R' continuation, got 0x45" — throwing away the
# appliance's own ErrorResponse text. Live case: an appliance refusing auth
# for a user pinned to AUTH LOCAL said exactly why, and the driver discarded
# it, costing four rounds of guessing. Uses a real loopback TCPSocket pair so
# the actual byte-reading code (read_byte/read_i32/read_body) is exercised —
# no appliance needed.
function pack_i32_test(v::Integer)
    UInt8[(v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF]
end

# Connection has no short-form constructor, so every field must be passed:
# the trailing three are the GH #5 external-table containment state
# (`local_data_dir = nothing` -- containment off, the default -- and
# `ext_refused = nothing` -- no refusal recorded) and the #29 `closed = false`. Built through one helper so
# a future field lands here once instead of drifting per call site: omitting a
# field is a MethodError that aborts this file before any check below runs.
test_conn(sock::TCPSocket) =
    SmartWire.Connection(sock, C_NULL, C_NULL, "test-host", "SYSTEM", "test-user",
                         nothing, nothing, false)

function write_error_body(sock::TCPSocket, msg::String)
    body = Vector{UInt8}(msg)
    write(sock, pack_i32_test(length(body)))
    write(sock, body)
    flush(sock)
end

let
    server = listen(Sockets.localhost, 0)
    port = getsockname(server)[2]
    server_task = @async begin
        conn = accept(server)
        write(conn, UInt8('E'))
        write_error_body(conn, "authentication method 'GSSAPI' not permitted for user; " *
                                "account is pinned to AUTH LOCAL")
        flush(conn)
        sleep(0.3)   # keep the socket open past the client's read
        close(conn)
    end
    client_sock = Sockets.connect(Sockets.localhost, port)
    c = test_conn(client_sock)
    caught = nothing
    try
        SmartWire.expect_n(c, "USER")
    catch e
        caught = e
    end
    @assert caught isa SmartWire.SmartWireError
    msg = caught.msg
    @assert occursin("AUTH LOCAL", msg) "must contain the server's own wording: $msg"
    @assert occursin("authentication failed", msg) "must say authentication failed: $msg"
    @assert occursin("'E'", msg) "frame letter kept as secondary context: $msg"
    println("ok expect_n_surfaces_server_message: $msg")
    close(server)
    wait(server_task)
end

let
    # A genuinely different unexpected byte has no message body — confirm
    # the old frame-letter report still applies unchanged.
    server = listen(Sockets.localhost, 0)
    port = getsockname(server)[2]
    server_task = @async begin
        conn = accept(server)
        write(conn, UInt8('Z'))
        flush(conn)
        sleep(0.3)
        close(conn)
    end
    client_sock = Sockets.connect(Sockets.localhost, port)
    c = test_conn(client_sock)
    caught = nothing
    try
        SmartWire.expect_n(c, "USER")
    catch e
        caught = e
    end
    @assert caught isa SmartWire.SmartWireError
    @assert occursin("expected 'N'", caught.msg) "non-error frame must keep the old report: $(caught.msg)"
    println("ok expect_n_non_error_frame_keeps_old_letter_report: $(caught.msg)")
    close(server)
    wait(server_task)
end

# ---- Regression test: literal() rejects embedded NUL bytes (issue #4) -----
# The simple-query wire frame is NUL-terminated, so an embedded NUL in a
# bound parameter would truncate the rendered SQL on the wire, potentially
# dropping a trailing authorization predicate. Must raise, not pass through.
let
    caught = nothing
    try
        SmartWire.literal("evil\0 OR 1=1")
    catch e
        caught = e
    end
    @assert caught isa SmartWire.SmartWireError "embedded NUL must be rejected"
    @assert occursin("NUL", caught.msg) "error should mention NUL: $(caught.msg)"
    @assert SmartWire.literal("o'brien; DROP TABLE x--") == "'o''brien; DROP TABLE x--'"
    @assert SmartWire.literal(nothing) == "NULL"
    println("ok literal_rejects_embedded_nul")
end

# ---- Regression test (#46): numbers render with a leading space -----------
let
    @assert SmartWire.literal(-1) == " -1"
    @assert SmartWire.literal(2.5) == " 2.5"
    @assert !occursin("--", "100-" * SmartWire.literal(-1))
    println("ok numeric_literals_have_a_leading_space")
end

# ---- Regression test (#93): non-finite and non-literal Reals are refused ---
let
    for v in (NaN, Inf, -Inf, NaN32, Inf32, -Inf16, big(Inf), pi, 1//3)
        threw = try
            SmartWire.literal(v); false
        catch e
            e isa SmartWire.SmartWireError
        end
        @assert threw "literal($v) must be refused"
    end
    @assert SmartWire.literal(12.5) == " 12.5"
    @assert SmartWire.literal(1.5f0) == " 1.5"
    @assert SmartWire.literal(big(7)) == " 7"
    @assert SmartWire.literal(true) == "true"
    println("ok literal_refuses_non_finite_93")
end

# ---- Regression test (#99): macOS loads GSSAPI only by absolute path ------
let
    mac = SmartWire.Kerberos.gss_candidates(true)
    @assert !isempty(mac)
    for n in mac
        @assert startswith(n, "/") "bare GSSAPI name on macOS: $n"
    end
    @assert "/System/Library/Frameworks/GSS.framework/GSS" in mac
    @assert "libgssapi_krb5.so.2" in SmartWire.Kerberos.gss_candidates(false)
    println("ok gss_candidates_99")
end

# ---- Regression test: a load from a missing client file (issue #29) ------
# The server sends 'l'; the client answers the version exchange. A file that
# cannot be opened must be answered with EXTAB_SOCK_ERROR (int32 2) + message
# + object (each an int16 length and the bytes), never left unanswered (the
# server then waits for ever) and never DONE (reads as an empty file). The
# server then ends the session: the connection must be marked closed and the
# next call must fail at once. Real loopback socket; the server side plays the
# bytes seen live.
let
    missing = "/tmp/sw29_missing_" * string(getpid()) * ".dat"
    server = listen(Sockets.localhost, 0)
    port = getsockname(server)[2]
    got = UInt8[]
    server_task = @async begin
        conn = accept(server)
        write(conn, UInt8[0, 0, 0, 0])               # fixed pad
        write(conn, Vector{UInt8}(missing), 0x00)    # file name, NUL ended
        write(conn, pack_i32_test(1))                # host version
        write(conn, pack_i32_test(0))                # format
        write(conn, pack_i32_test(8192))             # block size
        flush(conn)
        append!(got, read(conn, 4))                  # client version
        append!(got, read(conn, 4))                  # status
        ml = read(conn, 2); append!(got, ml)
        append!(got, read(conn, Int(ml[1]) << 8 | Int(ml[2])))   # message
        ol = read(conn, 2); append!(got, ol)
        append!(got, read(conn, Int(ol[1]) << 8 | Int(ol[2])))   # object
        # the server's own reply, then the end of the session
        write(conn, UInt8('E'), UInt8[0, 0, 0, 0])
        msg = Vector{UInt8}("ERROR: Transaction rolled back by client\0")
        write(conn, pack_i32_test(length(msg)), msg)
        flush(conn)
        close(conn)
    end
    c = test_conn(Sockets.connect(Sockets.localhost, port))
    caught = nothing
    try
        SmartWire.ext_load_file(c)
    catch e
        caught = e
    end
    wait(server_task)
    @assert caught isa SmartWire.SmartWireError "a missing file must raise: $caught"
    @assert occursin("external table load failed", caught.msg) caught.msg
    @assert occursin("No such file or directory", caught.msg) caught.msg
    @assert occursin("Transaction rolled back by client", caught.msg) caught.msg
    @assert c.closed "the connection must be marked closed"
    # got = client version (int32 1), then the exact error frame
    @assert got[1:4] == pack_i32_test(1) "client version"
    frame = got[5:end]
    @assert frame[1:4] == pack_i32_test(2) "status must be EXTAB_SOCK_ERROR (2), not DONE (3): $(frame[1:4])"
    mlen = Int(frame[5]) << 8 | Int(frame[6])
    emsg = String(frame[7:6+mlen])
    @assert occursin("No such file or directory", emsg) emsg
    p = 7 + mlen
    olen = Int(frame[p]) << 8 | Int(frame[p+1])
    @assert String(frame[p+2:p+1+olen]) == missing "object must be the file name"
    @assert length(frame) == p + 1 + olen "no stray bytes after the frame"
    # the next call fails at once, not by a hang
    nxt = nothing
    t0 = time()
    try
        SmartWire.query(c, "SELECT 1")
    catch e
        nxt = e
    end
    @assert nxt isa SmartWire.SmartWireError && occursin("connection is closed", nxt.msg) "next call: $nxt"
    @assert time() - t0 < 2
    println("ok load_missing_file_sends_extab_error_and_closes: $(caught.msg)")
    close(server)
end

# ---- Regression test: server-chosen block size 1..16 MiB (issue #44) -----
# Block size 0 never reaches EOF (a zero-length read looks like "not short"),
# so the load loop spun for ever. 0, negative and over-16-MiB values must be
# answered with EXTAB_SOCK_ERROR (int32 2), no file data, closed connection.
# A control run with 4096 must still send DATA then DONE.
let
    file = "/tmp/sw44_" * string(getpid()) * ".dat"
    write(file, "dummy-data")
    function run_load(bs)
        server = listen(Sockets.localhost, 0)
        port = getsockname(server)[2]
        got = UInt8[]
        server_task = @async begin
            conn = accept(server)
            write(conn, UInt8[0, 0, 0, 0], Vector{UInt8}(file), 0x00)
            write(conn, pack_i32_test(1), pack_i32_test(0), pack_i32_test(bs))
            flush(conn)
            append!(got, read(conn, 4))              # client version
            first = read(conn, 4)
            append!(got, first)
            if first == pack_i32_test(2)
                ml = read(conn, 2); append!(got, ml)
                append!(got, read(conn, Int(ml[1]) << 8 | Int(ml[2])))
                ol = read(conn, 2); append!(got, ol)
                append!(got, read(conn, Int(ol[1]) << 8 | Int(ol[2])))
                write(conn, UInt8('E'), UInt8[0, 0, 0, 0])
                msg = Vector{UInt8}("ERROR: rolled back\0")
                write(conn, pack_i32_test(length(msg)), msg)
                flush(conn)
            elseif first == pack_i32_test(1)
                append!(got, read(conn, 4 + 10 + 4))  # length, data, DONE
            end
            close(conn)
        end
        c = test_conn(Sockets.connect(Sockets.localhost, port))
        caught = nothing
        task = @async try
            SmartWire.ext_load_file(c)
        catch e
            caught = e
        end
        finished = timedwait(() -> istaskdone(task), 10.0) == :ok
        finished || (try Base.close(c.sock) catch end)
        timedwait(() -> istaskdone(server_task), 5.0)
        close(server)
        (finished, caught, got, c)
    end
    for bs in (0, -1, 16 * 1024 * 1024 + 1)
        finished, caught, got, c = run_load(bs)
        @assert finished "block size $bs: the driver must not loop"
        @assert caught isa SmartWire.SmartWireError && occursin("invalid block size", caught.msg) "block size $bs: $caught"
        @assert got[5:8] == pack_i32_test(2) "block size $bs: must answer EXTAB_SOCK_ERROR"
        @assert !occursin("dummy-data", String(copy(got))) "block size $bs: no file data sent"
        @assert c.closed "block size $bs: connection must be closed"
        println("ok block_size_$(bs)_refused")
    end
    finished, caught, got, c = run_load(4096)
    @assert finished && caught === nothing "control block size 4096 must succeed: $caught"
    @assert got[5:end] == vcat(pack_i32_test(1), pack_i32_test(10), Vector{UInt8}("dummy-data"), pack_i32_test(3))
    println("ok control_block_size_4096_sends_data")
    rm(file; force=true)
end

# ---- Regression test: Kerberos strict mutual authentication (issue #42) ----
# A fake GSS context stands in for libgssapi (no KDC or ticket offline).
# AUTH_OK is accepted only after the context is complete with the mutual
# flag; a failed or non-mutual AP-REP in the sendauth path is fatal.
struct FakeCtx
    script::Vector{Any}      # step results, or exceptions to throw
end
function SmartWire.Kerberos.step(c::FakeCtx, ::Vector{UInt8})
    r = popfirst!(c.script)
    r isa Exception && throw(r)
    r
end
SmartWire.Kerberos.close(::FakeCtx) = nothing
const MUTUAL = SmartWire.Kerberos.GSS_C_MUTUAL_FLAG

function krb_run(f, script, server_fn)
    server = listen(Sockets.localhost, 0)
    port = getsockname(server)[2]
    server_task = @async begin
        conn = accept(server)
        server_fn(conn)
        flush(conn)
        sleep(0.2)
        close(conn)
    end
    c = test_conn(Sockets.connect(Sockets.localhost, port))
    caught = nothing
    task = @async try
        f(c, FakeCtx(script))
    catch e
        caught = e
    end
    timedwait(() -> istaskdone(task), 10.0) == :ok || (try Base.close(c.sock) catch end;
                                                     caught = ErrorException("TIMEOUT"))
    timedwait(() -> istaskdone(server_task), 5.0)
    close(server)
    caught
end

let
    read_msg(conn) = (n = reinterpret(UInt32, reverse(read(conn, 4)))[1]; read(conn, Int(n) - 4))
    auth_ok(conn) = (read_msg(conn); write(conn, UInt8('R'), pack_i32_test(0)))
    cont(conn) = (read_msg(conn);
                  write(conn, UInt8('R'), pack_i32_test(8), pack_i32_test(3), Vector{UInt8}("rep"));
                  read_msg(conn);
                  write(conn, UInt8('R'), pack_i32_test(0)))
    tok = Vector{UInt8}("tok")
    e = krb_run(SmartWire.kerberos_gss!, Any[(tok, false, UInt32(0))], auth_ok)
    @assert e isa SmartWire.SmartWireError && occursin("mutual", e.msg) "incomplete context + AUTH_OK must fail: $e"
    e = krb_run(SmartWire.kerberos_gss!, Any[(tok, true, UInt32(0))], auth_ok)
    @assert e isa SmartWire.SmartWireError && occursin("mutual", e.msg) "no mutual flag + AUTH_OK must fail: $e"
    e = krb_run(SmartWire.kerberos_gss!, Any[(tok, true, MUTUAL)], auth_ok)
    @assert e === nothing "complete mutual context + AUTH_OK must pass: $e"
    e = krb_run(SmartWire.kerberos_gss!, Any[(tok, false, UInt32(0)), (Vector{UInt8}("fin"), true, MUTUAL)], cont)
    @assert e === nothing "continue leg completing mutual then AUTH_OK must pass: $e"
    e = krb_run(SmartWire.kerberos_gss!, Any[(tok, false, UInt32(0)), (Vector{UInt8}("fin"), true, UInt32(0))], cont)
    @assert e isa SmartWire.SmartWireError "final leg without mutual flag must fail: $e"
    println("ok gss_strict_mutual_auth")

    # sendauth (code 2): the server sends a forged AP-REP (tag 0x6f)
    function sendauth_server(conn)
        for _ in 1:2
            n = reinterpret(UInt32, reverse(read(conn, 4)))[1]; read(conn, Int(n))
        end
        write(conn, 0x00)
        n = reinterpret(UInt32, reverse(read(conn, 4)))[1]; read(conn, Int(n))
        write(conn, pack_i32_test(0))
        rep = UInt8[0x6f, 0x01, 0x02]
        write(conn, pack_i32_test(length(rep)), rep)
    end
    ap_req_tok = SmartWire.Kerberos.wrap_gss(UInt8[0x6e, 0x01])
    e = krb_run(SmartWire.kerberos_sendauth!,
                Any[(ap_req_tok, false, UInt32(0)), SmartWire.Kerberos.KerberosError("bad AP-REP")], sendauth_server)
    @assert e isa SmartWire.SmartWireError && occursin("not authenticated", e.msg) "failed AP-REP must be fatal: $e"
    e = krb_run(SmartWire.kerberos_sendauth!,
                Any[(ap_req_tok, false, UInt32(0)), (nothing, true, UInt32(0))], sendauth_server)
    @assert e isa SmartWire.SmartWireError && occursin("mutual", e.msg) "non-mutual AP-REP must be fatal: $e"
    e = krb_run(SmartWire.kerberos_sendauth!,
                Any[(ap_req_tok, false, UInt32(0)), (nothing, true, MUTUAL)], sendauth_server)
    @assert e === nothing "verified mutual AP-REP must pass: $e"
    println("ok sendauth_strict_mutual_auth")
end

# ---- Regression test #80: placeholder scanner --------------------------------
let pay = "' OR 1=1 --", safe = "''' OR 1=1 --'"
    for q in ("SELECT * FROM t -- don't\nWHERE status <> 'pending?' AND owner = ?",
              "SELECT /* it's */ * FROM t WHERE a = '?' AND b = ?",
              "SELECT * FROM t WHERE \"o'brien\" = 1 AND c = '?' AND d = ?")
        @assert SmartWire.render_params(q, Any[pay]) == chop(q) * safe q
    end
    @assert SmartWire.render_params("SELECT 1 -- what?\nWHERE a = ?", Any[7]) ==
            "SELECT 1 -- what?\nWHERE a =  7"
    q = "SELECT 'it''s ?', \"a\"\"?\", 'é' FROM t WHERE a = ?"
    @assert SmartWire.render_params(q, Any[7]) == chop(q) * " 7"
    @assert SmartWire.render_params("SELECT a - ? FROM t WHERE b = ?", Any[1, "x"]) ==
            "SELECT a -  1 FROM t WHERE b = 'x'"
    @assert SmartWire.render_params("SELECT 1", Any[]) == "SELECT 1"
    for bad in ("SELECT 'abc WHERE a = ?", "SELECT \"abc WHERE a = ?",
                "SELECT /* abc WHERE a = ?", "SELECT /* /* */ ? */ WHERE a = ?")
        threw = try
            SmartWire.render_params(bad, Any[1]); false
        catch e
            e isa SmartWire.SmartWireError
        end
        @assert threw bad
    end
    println("ok placeholder_scanner_80")
end

# Offline tests that have no step of their own in .github/workflows/ci.yml
# run here, so CI runs them. Each one runs in its own process because each
# one loads its own copy of the module.
for t in ("tx_state_237_test.jl", "connect_errors_238_test.jl")
    Base.run(`$(Base.julia_cmd()) --project=$(dirname(@__DIR__)) $(joinpath(@__DIR__, t))`)
end

println("[OK] unit tests")
