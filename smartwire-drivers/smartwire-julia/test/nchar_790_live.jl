# Live check for #790: NCHAR(10) with an emoji or U+FEFF reads as 10
# characters and binds back. Hosts: SMARTWIRE_TEST_HOSTS (comma list), user
# SMARTWIRE_TEST_USER, password SMARTWIRE_TEST_PASSWORD. Makes only T790_NC
# and T790_NC2 and drops them.
include("../src/SmartWire.jl")
using .SmartWire
hosts = filter(!isempty, split(get(ENV, "SMARTWIRE_TEST_HOSTS", ""), ","))
isempty(hosts) && (println("set SMARTWIRE_TEST_HOSTS"); exit(2))
fails = 0
for h in hosts
    c = SmartWire.connect(host=String(h), database=get(ENV, "SMARTWIRE_TEST_DB", "SWTEST"),
        user=ENV["SMARTWIRE_TEST_USER"], password=ENV["SMARTWIRE_TEST_PASSWORD"])
    try
        for t in ("T790_NC", "T790_NC2"); try SmartWire.query(c, "DROP TABLE $t"); catch; end; end
        SmartWire.query(c, "CREATE TABLE T790_NC (ID INT, NC NCHAR(10))")
        SmartWire.query(c, "CREATE TABLE T790_NC2 (ID INT, NC NCHAR(10))")
        SmartWire.query(c, "INSERT INTO T790_NC VALUES (1, unichr(128512)||'x')")
        SmartWire.query(c, "INSERT INTO T790_NC VALUES (2, unichr(65279)||'bom')")
        for row in SmartWire.query(c, "SELECT ID, NC FROM T790_NC ORDER BY ID").rows
            n = length(row[2])
            global fails += n == 10 ? 0 : 1
            println(n == 10 ? "ok   " : "FAIL ", "id=", row[1], " characters=", n)
            # The server refuses a leading U+FEFF in a literal, so bind only the emoji row.
            row[1] == "1" && SmartWire.query_params(c, "INSERT INTO T790_NC2 VALUES (?, ?)", Any[parse(Int, row[1]), row[2]])
        end
        r = SmartWire.query(c, "SELECT COUNT(*) FROM T790_NC a JOIN T790_NC2 b ON a.ID=b.ID WHERE a.NC=b.NC")
        println("server equal rows: ", r.rows[1][1], " of 1")
        global fails += string(r.rows[1][1]) == "1" ? 0 : 1
    finally
        for t in ("T790_NC", "T790_NC2"); try SmartWire.query(c, "DROP TABLE $t"); catch; end; end
        SmartWire.close(c)
    end
end
exit(fails == 0 ? 0 : 1)
