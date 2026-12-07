# Test for #134 phase 2: a TLS session without forward secrecy (TLS 1.2 with RSA key exchange,
# the NPS 7.2 shape) logs ONE @warn per connection, and
# require_forward_secrecy=true refuses it before any authentication byte.
# Offline: test/fake_tls_nps.py (Python ssl) answers the NPS handshake, then
# offers TLS 1.2 with only AES256-SHA256 (RSA key exchange) or only
# ECDHE-RSA-AES256-GCM-SHA384, and counts the application bytes after TLS.
#
# Run: julia --project=. test/forward_secrecy_134_test.jl  (needs python3 and openssl)
include("../src/SmartWire.jl")
using .SmartWire
using Logging
using Test: TestLogger

failures = 0
function check(ok::Bool, msg::String)
    global failures
    ok && return
    failures += 1
    println(stderr, "FAILED: $msg")
end

const HELPER = joinpath(@__DIR__, "fake_tls_nps.py")
const FS_LINE = "TLS session without forward secrecy"

# Returns (error_or_nothing, [warning messages], server cipher, bytes after TLS).
function run_session(cipher::String; kw...)
    proc = open(`python3 -I $HELPER --cipher $cipher`, "r")
    first = readline(proc)
    startswith(first, "PORT ") || error("helper did not start: $first")
    port = parse(Int, split(first)[2])
    logger = TestLogger(min_level=Logging.Warn)
    err = nothing
    with_logger(logger) do
        try
            c = SmartWire.connect(; host="127.0.0.1", port=port, database="D", user="u",
                                  password="p", security_level=2, kw...)
            SmartWire.close(c)
        catch e
            err = e
        end
    end
    # A refused or failed connect may leave the socket open: the helper ends
    # after at most 5 s of silence.
    res = readline(proc)
    wait(proc)
    parts = split(res)
    cipher_seen = length(parts) >= 2 ? String(parts[2]) : ""
    after = length(parts) >= 3 ? something(tryparse(Int, parts[3]), -1) : -1
    msgs = [string(r.message) for r in logger.logs if r.level == Logging.Warn]
    return err, msgs, cipher_seen, after
end

# 1. RSA key exchange, default: one warning naming protocol and cipher; goes on.
err, msgs, neg, after = run_session("AES256-SHA256")
fs = filter(m -> occursin(FS_LINE, m), msgs)
check(neg == "AES256-SHA256", "rsa: server negotiated '$neg'")
check(length(fs) == 1, "rsa default: exactly one warning expected, got $msgs")
check(!isempty(fs) && occursin("TLSv1.2 AES256-SHA256", fs[1]),
      "rsa default: warning must name protocol and cipher: $fs")
check(after > 0, "rsa default: the driver must go on with the handshake ($err)")
check(!(err isa SmartWire.SmartWireError && occursin("forward secrecy", sprint(showerror, err))),
      "rsa default: must not refuse, got $err")
println("ok #134 rsa default: one warning, connection continues")

# 2. RSA key exchange, require_forward_secrecy: refusal, no byte after TLS.
err, msgs, neg, after = run_session("AES256-SHA256"; require_forward_secrecy=true)
emsg = err === nothing ? "" : sprint(showerror, err)
check(err isa SmartWire.SmartWireError && occursin("forward secrecy", emsg) &&
      occursin("protocol TLSv1.2, cipher AES256-SHA256", emsg),
      "rsa required: must refuse naming protocol and cipher, got $emsg")
check(neg == "AES256-SHA256" && after == 0,
      "rsa required: no byte may follow the TLS handshake, got $neg $after")
println("ok #134 rsa require_forward_secrecy: refused, 0 bytes sent after TLS")

# 3. ECDHE: no warning; the option does not block it.
for req in (false, true)
    local err, msgs, neg, after = run_session("ECDHE-RSA-AES256-GCM-SHA384"; require_forward_secrecy=req)
    check(neg == "ECDHE-RSA-AES256-GCM-SHA384", "ecdhe: server negotiated '$neg'")
    check(!any(m -> occursin(FS_LINE, m), msgs), "ecdhe req=$req: no warning expected, got $msgs")
    check(after > 0, "ecdhe req=$req: the driver must go on ($err)")
    println("ok #134 ecdhe require_forward_secrecy=$req: no warning, connection continues")
end

# 4. The pure rule (OpenSSL key-exchange NIDs).
check(SmartWire.forward_secret("TLSv1.3", SmartWire.NID_KX_ANY), "TLS 1.3 is forward secret")
check(SmartWire.forward_secret("TLSv1.2", SmartWire.NID_KX_ECDHE), "ECDHE is forward secret")
check(SmartWire.forward_secret("TLSv1.2", SmartWire.NID_KX_DHE), "DHE is forward secret")
check(!SmartWire.forward_secret("TLSv1.2", SmartWire.NID_KX_RSA), "RSA kx is not forward secret")
println("ok #134 forward_secret rule")


# 5. Cleartext (amendments 1 and 2): the option needs a TLS session. A
# loopback fake answers 'N' (no TLS) to SSL_NEGOTIATE at every level and
# records the level asked. Returns (error, level asked, bytes after 'N', eof).
using Sockets
const CLEAR = "require_forward_secrecy needs a TLS session, but the server declined TLS " *
              "(or the security level allows cleartext); the connection was closed before authentication."
be32(b) = (Int(b[1]) << 24) | (Int(b[2]) << 16) | (Int(b[3]) << 8) | Int(b[4])
function decline_session(; kw...)
    srv = listen(Sockets.ip"127.0.0.1", 0)
    port = Int(getsockname(srv)[2])
    out = Channel{Any}(1)
    acc = @async begin
        s = accept(srv)
        try
            for _ in 1:2
                n = be32(read(s, 4)); read(s, n - 4); write(s, UInt8('N'))
            end
            n = be32(read(s, 4)); body = read(s, n - 4)
            level = be32(body[3:6])
            write(s, UInt8('N'))
            # Read until EOF, or until the client sent its next frame (>= 4 bytes).
            got = UInt8[]; saw_eof = false
            expired = Ref(false)
            t = Timer(_ -> (expired[] = true; close(s)), 5)
            while length(got) < 4
                b = try readavailable(s) catch; UInt8[] end
                if isempty(b)
                    saw_eof = !expired[]
                    break
                end
                append!(got, b)
            end
            close(t)
            put!(out, (level, length(got), saw_eof))
        catch e
            put!(out, (-1, -1, false))
        finally
            close(s)
        end
    end
    err = nothing
    try
        c = SmartWire.connect(; host="127.0.0.1", port=port, database="D", user="u",
                              password="p", kw...)
        SmartWire.close(c)
    catch e
        err = e
    end
    timedwait(() -> isready(out), 8.0)
    res = isready(out) ? take!(out) : (nothing, nothing, false)   # nothing: no connection
    close(srv)
    return err, res
end

for level in (0, 2)
    err, (lv, after, eof) = decline_session(security_level=level, require_forward_secrecy=true)
    check(err isa SmartWire.SmartWireError && err.msg == CLEAR, "cleartext level $level: refusal expected, got $err")
    check(after == 0 && eof, "cleartext level $level: EOF before any login byte expected, got $after bytes, eof=$eof")
    check(lv == 2, "cleartext level $level: the option must ask for TLS (level 2), asked $lv")
    println("ok #134 cleartext level $level + require_forward_secrecy: refused, EOF before any login byte")
end
err, (lv, _, _) = decline_session(security_level=1, require_forward_secrecy=true)
check(err isa SmartWire.SmartWireError && err.msg == CLEAR, "level 1: refusal expected, got $err")
check(lv === nothing, "level 1: the refusal must come before any network I/O, got level $lv")
println("ok #134 level 1 (only unsecured) + require_forward_secrecy: refused before any I/O")
err, (lv, after, _) = decline_session(security_level=0)
check(lv == 0 && after >= 4, "cleartext without the option: unchanged, got level $lv, $after bytes ($err)")
println("ok #134 cleartext without the option: unchanged")
err, msgs, cipher, after = run_session("ECDHE-RSA-AES256-GCM-SHA384"; security_level=0, require_forward_secrecy=true)
check(cipher == "ECDHE-RSA-AES256-GCM-SHA384" && after > 0,
      "level 0 + option, TLS offered: must connect over TLS, got '$cipher' $after ($err)")
println("ok #134 level 0 + require_forward_secrecy, TLS offered: connects over TLS")

exit(failures == 0 ? 0 : 1)
