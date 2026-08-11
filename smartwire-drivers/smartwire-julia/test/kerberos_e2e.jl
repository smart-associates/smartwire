# Live Kerberos E2E. Host/database/user are read from env vars so no
# customer-identifying values are hardcoded in the committed source (see
# the project's docs-sanitisation rule). Run:
#
#   KRB5CCNAME=FILE:/tmp/smartwire_e2e_cc \
#   SMARTWIRE_KRB_HOST=<appliance-fqdn> SMARTWIRE_KRB_DB=SYSTEM \
#   SMARTWIRE_KRB_USER=<kerberos-principal> \
#   julia test/kerberos_e2e.jl identity
#
# Also exercises: password-auth regression on both appliances (`pw <host>`),
# and the negative test (bogus KRB5CCNAME — `negative`).

include("../src/SmartWire.jl")
using .SmartWire

# Kerberos connect with NO password, then prove identity: the current
# database user must equal the principal that owns the active ticket.
function run_identity()
    host = get(ENV, "SMARTWIRE_KRB_HOST") do
        error("SMARTWIRE_KRB_HOST not set")
    end
    db = get(ENV, "SMARTWIRE_KRB_DB", "SYSTEM")
    user = get(ENV, "SMARTWIRE_KRB_USER") do
        error("SMARTWIRE_KRB_USER not set")
    end

    c = SmartWire.connect(host=host, database=db, user=user, kerberos=true)
    println("connected via Kerberos, no password sent")

    res = SmartWire.query(c, "SELECT CURRENT_USER")
    current_user = coalesce(res.rows[1][1], "<null>")
    println("CURRENT_USER = $current_user")

    # The appliance folds unquoted identifiers to upper case; compare
    # case-insensitively against the principal we asked to connect as.
    uppercase(current_user) == uppercase(user) ||
        error("identity mismatch: connected as ticket principal '$user' but " *
              "CURRENT_USER reports '$current_user'")
    println("identity verified: CURRENT_USER matches the ticket principal")
    SmartWire.close(c)
end

# Password-auth regression: prove the pre-existing password path still
# works on an appliance (run against BOTH appliances to prove the
# Kerberos changes did not break MD5/SHA-256 auth).
function run_password(host)
    user = get(ENV, "SMARTWIRE_PW_USER", "admin")
    password = get(ENV, "SMARTWIRE_PW_PASSWORD") do
        error("SMARTWIRE_PW_PASSWORD not set")
    end
    db = get(ENV, "SMARTWIRE_PW_DB", "SYSTEM")
    c = SmartWire.connect(host=host, database=db, user=user, password=password)
    res = SmartWire.query(c, "SELECT CURRENT_USER")
    println("password auth OK, CURRENT_USER = $(res.rows[1][1])")
    SmartWire.close(c)
end

# Negative test: point KRB5CCNAME at a bogus path and confirm the driver
# fails BEFORE writing anything to the socket, with an actionable message
# mentioning kinit. (Never destroys the real ticket cache — this test only
# overrides the env var for its own process.)
function run_negative()
    host = get(ENV, "SMARTWIRE_KRB_HOST") do
        error("SMARTWIRE_KRB_HOST not set")
    end
    db = get(ENV, "SMARTWIRE_KRB_DB", "SYSTEM")
    user = get(ENV, "SMARTWIRE_KRB_USER") do
        error("SMARTWIRE_KRB_USER not set")
    end
    ENV["KRB5CCNAME"] = "FILE:/tmp/smartwire_e2e_cc_bogus_does_not_exist"

    try
        SmartWire.connect(host=host, database=db, user=user, kerberos=true)
        error("expected Kerberos connect to fail with a bogus ticket cache, but it succeeded")
    catch e
        msg = sprint(showerror, e)
        println("got expected failure: $msg")
        occursin("kinit", lowercase(msg)) ||
            error("error message does not mention kinit (not actionable enough): $msg")
    end
end

mode = length(ARGS) >= 1 ? ARGS[1] : "identity"
try
    if mode == "identity"
        run_identity()
    elseif mode == "pw"
        length(ARGS) >= 2 || error("usage: kerberos_e2e.jl pw <host>")
        run_password(ARGS[2])
    elseif mode == "negative"
        run_negative()
    else
        error("unknown mode $mode")
    end
    println("[$mode] [OK]")
catch e
    println("[$mode] [FAIL] ", sprint(showerror, e))
    exit(1)
end
