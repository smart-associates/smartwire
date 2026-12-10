# Test for #196: every error in upgrade_tls! after SSL_CTX_new or SSL_new must
# free what it created. Each failed setup leaked about 14 KB (one SSL_CTX), so
# a pool that retries a failing TLS connection grew without limit.
#
# Offline: each error path runs many times on a loopback socket, and the
# resident memory (Linux /proc/self/statm) must not grow by the leaked amount.
# Run: julia --project=. test/tls_ctx_free_196_test.jl
include("../src/SmartWire.jl")
using .SmartWire
using Sockets

# #889: the missing path is inside a fresh temporary directory, so no other
# process on a shared host can have created it.
const MISSING_PEM = joinpath(mktempdir(), "ca.pem")

if !isfile("/proc/self/statm")
    println("skip #196: /proc/self/statm is not available on this system")
    exit(0)
end

failures = 0
function check(ok::Bool, msg::String)
    global failures
    ok && return
    failures += 1
    println(stderr, "FAILED: $msg")
end

rss() = parse(Int, split(read("/proc/self/statm", String))[2]) * 4096

srv = listen(ip"127.0.0.1", 0)
port = Int(getsockname(srv)[2])
# The fake server closes each connection at once, so SSL_connect fails.
@async while true
    s = try accept(srv) catch; break end
    close(s)
end

newconn() = SmartWire.Connection(Sockets.connect(ip"127.0.0.1", port), C_NULL, C_NULL,
                                 "h", "d", "u", nothing, nothing, false)

# Runs `f` n times after a warm-up; returns the RSS growth in MB.
function growth(f, n)
    for _ in 1:100; f(); end
    GC.gc()
    r0 = rss()
    for _ in 1:n; f(); end
    GC.gc()
    (rss() - r0) / 2^20
end

c = newconn()
cases = [
    ("an invalid ssl_verify", 3000, () -> try SmartWire.upgrade_tls!(c, "bogus") catch; end),
    ("an unreadable ssl_root_cert", 3000,
     () -> try SmartWire.upgrade_tls!(c, "ca", MISSING_PEM) catch; end),
    ("a failed handshake", 1000, () -> begin
        h = newconn()
        try SmartWire.upgrade_tls!(h, "none") catch; end
        Base.close(h.sock)
    end),
]
# The TLS warning for ssl_verify="none" is printed once per process; print it now.
SmartWire.warn_unverified_tls_once()
for (what, n, f) in cases
    mb = growth(f, n)
    # a leak of one SSL_CTX per error is more than 13 MB per 1000 errors
    check(mb < 8.0, "#196 $what: memory grew by $(round(mb; digits=1)) MB over $n errors")
    mb < 8.0 && println("ok #196 $what: $(n) errors, memory growth $(round(mb; digits=1)) MB")
end
close(srv)

failures == 0 || (println(stderr, "$failures failure(s)"); exit(1))
println("all #196 checks passed")
exit(0)
