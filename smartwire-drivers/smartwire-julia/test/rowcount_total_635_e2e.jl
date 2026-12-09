# Live #635: execute of a multi-statement text gives the total. It creates the
# table SW635_JL_T and drops it at the end.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=SWTEST \
#     julia --project=. test/rowcount_total_635_e2e.jl
include("../src/SmartWire.jl")
using .SmartWire

env(k) = get(ENV, k, "")
hosts = filter(!isempty, split(env("SMARTWIRE_TEST_HOSTS"), ","))
if isempty(hosts) || env("SMARTWIRE_TEST_USER") == "" || env("SMARTWIRE_TEST_PASSWORD") == ""
    println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD (and SMARTWIRE_TEST_DB)")
    exit(2)
end
db = env("SMARTWIRE_TEST_DB") == "" ? "SWTEST" : env("SMARTWIRE_TEST_DB")
failures = 0
for (i, h) in enumerate(hosts)
    global failures
    c = SmartWire.connect(host=String(h), database=db, user=env("SMARTWIRE_TEST_USER"), password=env("SMARTWIRE_TEST_PASSWORD"))
    SmartWire.execute(c, "DROP TABLE SW635_JL_T IF EXISTS")
    SmartWire.execute(c, "CREATE TABLE SW635_JL_T (id INT, v INT) DISTRIBUTE ON (id)")
    n = SmartWire.execute(c, "INSERT INTO SW635_JL_T SELECT 1,0 UNION ALL SELECT 2,0 UNION ALL SELECT 3,0; UPDATE SW635_JL_T SET v=9 WHERE id<3; SELECT 1")
    ok = n == 5
    ok || (failures += 1)
    println(ok ? "  ok   " : "  FAIL ", "host$i: execute gave $n (want 5)")
    SmartWire.execute(c, "DROP TABLE SW635_JL_T IF EXISTS")
    SmartWire.close(c)
end
exit(failures == 0 ? 0 : 1)
