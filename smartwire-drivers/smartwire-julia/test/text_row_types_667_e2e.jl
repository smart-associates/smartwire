# Live #667: no-FROM BOOLEAN and VARBINARY equal the table path. Creates
# SW667_JL_T and drops it.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. julia --project=. test/text_row_types_667_e2e.jl
include("../src/SmartWire.jl")
using .SmartWire

hosts = filter(!isempty, split(get(ENV, "SMARTWIRE_TEST_HOSTS", ""), ","))
user = get(ENV, "SMARTWIRE_TEST_USER", ""); pw = get(ENV, "SMARTWIRE_TEST_PASSWORD", "")
db = get(ENV, "SMARTWIRE_TEST_DB", "SWTEST")
if isempty(hosts) || isempty(user) || isempty(pw)
    println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD"); exit(2)
end
fails = 0
for (i, h) in enumerate(hosts)
    global fails
    c = SmartWire.connect(host=String(h), database=db, user=user, password=pw)
    try
        SmartWire.execute(c, "DROP TABLE SW667_JL_T IF EXISTS")
        SmartWire.execute(c, "CREATE TABLE SW667_JL_T (b boolean, vb varbinary(8)) DISTRIBUTE ON RANDOM")
        SmartWire.execute(c, "INSERT INTO SW667_JL_T VALUES (true, hex_to_binary('00ff')::varbinary(8))")
        t = SmartWire.query(c, "SELECT b, vb FROM SW667_JL_T").rows[1]
        n = SmartWire.query(c, "SELECT true, hex_to_binary('00ff')::varbinary(8)").rows[1]
        ok = t == n && n[1] == "true" && codeunits(n[2]) == UInt8[0x00, 0xff]
        ok || (fails += 1)
        println(ok ? "ok   " : "FAIL ", "host$i: table=", repr(t), " nofrom=", repr(n))
    finally
        try SmartWire.execute(c, "DROP TABLE SW667_JL_T IF EXISTS") catch end
        try SmartWire.close(c) catch end
    end
end
exit(fails == 0 ? 0 : 1)
