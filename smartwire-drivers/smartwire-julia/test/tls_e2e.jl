# Live TLS: security_level 2 (prefer) and 3 (require) on both generations.
include("../src/SmartWire.jl")
using .SmartWire
fail = false
# Hosts come from the environment so no lab address is committed.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" julia tls_e2e.jl
hosts_env = get(ENV, "SMARTWIRE_TEST_HOSTS", "")
if isempty(hosts_env)
    println("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances")
    exit(2)
end
for host in String.(split(hosts_env, ",")), lvl in [2, 3]
    try
        c = SmartWire.connect(host=host, database="DEVELOPMENT",
                            user="admin", password="password", security_level=lvl)
        res = SmartWire.query(c, "SELECT 1")
        SmartWire.close(c)
        println("[$host] security_level=$lvl -> SELECT 1 = $(res.rows[1][1])")
    catch e
        println("[$host] security_level=$lvl -> [FAIL] ", sprint(showerror, e))
        global fail = true
    end
end
exit(fail ? 1 : 0)
