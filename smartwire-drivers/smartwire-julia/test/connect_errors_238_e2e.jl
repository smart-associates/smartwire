# Live #238: connect errors say what failed. No table is created.
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=SWTEST \
#     julia --project=. test/connect_errors_238_e2e.jl
include("../src/SmartWire.jl")
using .SmartWire
using Sockets

env(k) = get(ENV, k, "")
hosts = filter(!isempty, split(env("SMARTWIRE_TEST_HOSTS"), ","))
if isempty(hosts) || env("SMARTWIRE_TEST_USER") == "" || env("SMARTWIRE_TEST_PASSWORD") == ""
    println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD (and SMARTWIRE_TEST_DB)")
    exit(2)
end
db = env("SMARTWIRE_TEST_DB") == "" ? "SWTEST" : env("SMARTWIRE_TEST_DB")
user = env("SMARTWIRE_TEST_USER")

failures = 0
function check(ok::Bool, what::String)
    global failures
    println(ok ? "  ok   " : "  FAIL ", what)
    ok || (failures += 1)
end
emsg(e) = e isa SmartWire.SmartWireError ? e.msg : string(e)
attempt(h; kw...) = try
    c = SmartWire.connect(; host=String(h), user=user, kw...)
    v = SmartWire.query(c, "SELECT 1 AS a").rows[1][1]
    SmartWire.close(c)
    v
catch e
    e
end

for h in hosts
    println("== ", h)
    pw = env("SMARTWIRE_TEST_PASSWORD")
    attempt(h; database=db, password=pw, security_level=5)   # compile once; the timing measures the driver
    for bad in (4, 9, -1)
        t0 = time()
        e = attempt(h; database=db, password=pw, security_level=bad)
        check(occursin("security_level must be an integer from 0 to 3", emsg(e)) && time() - t0 < 1.0,
              "security_level=$bad refused at once: $(emsg(e))")
    end
    for ok in 0:3
        check(attempt(h; database=db, password=pw, security_level=ok) == "1", "security_level=$ok connects")
    end
    e = attempt(h; database="NOSUCHDB238", password=pw)
    check(occursin("Database \"NOSUCHDB238\" does not exist", emsg(e)), "wrong database: $(emsg(e))")
    e = attempt(h; database=db, password="wrong-password-238")
    check(occursin("Password authentication failed for user", emsg(e)), "bad password: $(emsg(e))")

    # The reader of the unframed secure-session refusal, against the real
    # server: the internal handshake with level 4 (connect itself refuses it).
    s = Sockets.connect(String(h), 5480)
    c = SmartWire.Connection(s, C_NULL, C_NULL, String(h), db, user, nothing, nothing, false)
    e = try
        SmartWire.connect_session!(c, user, pw, 4, false, "none", nothing, db, false); nothing
    catch e
        e
    finally
        SmartWire.close_now(c)
    end
    check(occursin("Incorrect request type", emsg(e)) && !occursin("malformed", emsg(e)),
          "the server's secure-session refusal is shown: $(emsg(e))")
end

if failures == 0
    println("ok connect_errors_238_e2e")
else
    println("$failures check(s) failed")
    exit(1)
end
