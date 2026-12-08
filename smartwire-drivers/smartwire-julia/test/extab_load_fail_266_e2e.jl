# Live #266: a failed local-file load on a real appliance. The driver must
# send the 12-byte EXTAB_ERROR frame, read 'x', the log-file exchange 'e',
# 'E' and 'Z', and keep the session. The error carries the local reason and
# the server text. Short statements only; the driver never closes a socket
# here. It creates the table SW266_JL_T in the test database and drops it at
# the end.
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=SWTEST \
#     julia --project=. test/extab_load_fail_266_e2e.jl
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
function check(ok::Bool, what::String)
    global failures
    println(ok ? "  ok   " : "  FAIL ", what)
    ok || (failures += 1)
end
err(thunk) = try thunk(); nothing catch e; e end
emsg(e) = e isa SmartWire.SmartWireError ? e.msg : string(e)
count_rows(c) = SmartWire.query(c, "SELECT COUNT(*) FROM SW266_JL_T").rows[1][1]

missing_file = joinpath(mktempdir(), "sw266_missing.dat")
load_sql(f) = "INSERT INTO SW266_JL_T SELECT * FROM EXTERNAL '$f' (a INT) " *
              "USING (REMOTESOURCE 'odbc' DELIMITER '|')"

for h in hosts
    println("== ", h)
    open_conn(; kw...) = SmartWire.connect(; host=String(h), database=db, user=env("SMARTWIRE_TEST_USER"),
                                           password=env("SMARTWIRE_TEST_PASSWORD"), kw...)
    c = open_conn()
    try
        SmartWire.query(c, "DROP TABLE SW266_JL_T IF EXISTS")
        SmartWire.query(c, "CREATE TABLE SW266_JL_T (a INT)")

        # 1. A load from a missing file, autocommit.
        t0 = time()
        e = err(() -> SmartWire.query(c, load_sql(missing_file)))
        check(e isa SmartWire.SmartWireError && occursin("No such file or directory", emsg(e)) &&
              occursin("Transaction rolled back by client", emsg(e)),
              "1 the error has the local reason and the server text: $(emsg(e))")
        check(!c.closed, "1 the connection stays open")
        check(SmartWire.query(c, "SELECT 7 AS a").rows == [["7"]], "1 the same session runs the next query")
        check(count_rows(c) == "0", "1 no row stored")
        check(time() - t0 < 5, "1 no wait for a deadline ($(round(time() - t0; digits=1)) s)")

        # 2. Inside a transaction: the transaction is failed, ROLLBACK ends it.
        SmartWire.query(c, "BEGIN")
        SmartWire.execute(c, "INSERT INTO SW266_JL_T VALUES (1)")
        e = err(() -> SmartWire.query(c, load_sql(missing_file)))
        check(e isa SmartWire.SmartWireError, "2 the failed load throws in the transaction")
        e = err(() -> SmartWire.query(c, "SELECT 1"))
        check(e isa SmartWire.SmartWireError && occursin("25P02", emsg(e)), "2 the next statement throws 25P02")
        SmartWire.query(c, "ROLLBACK")
        check(count_rows(c) == "0", "2 the row of the failed transaction is not stored")

        # 3. A load refused by local_data_dir: the same frame, the session kept.
        root = mktempdir()
        c2 = open_conn(local_data_dir=root)
        try
            e = err(() -> SmartWire.query(c2, load_sql("/etc/hostname")))
            check(e isa SmartWire.SmartWireError && occursin("refused", emsg(e)) &&
                  occursin("Transaction rolled back by client", emsg(e)),
                  "3 the refused load: local reason and server text: $(emsg(e))")
            check(!c2.closed && SmartWire.query(c2, "SELECT 8 AS a").rows == [["8"]],
                  "3 the session works after the refused load")
        finally
            SmartWire.close(c2)
        end

        # 4. Control: a good load still works.
        good = joinpath(mktempdir(), "sw266_good.dat")
        write(good, "1\n2\n3\n")
        check(SmartWire.execute(c, load_sql(good)) == 3, "4 a good load stores 3 rows")
    finally
        try SmartWire.query(c, "DROP TABLE SW266_JL_T IF EXISTS") catch end
        SmartWire.close(c)
    end
end

if failures == 0
    println("ok extab_load_fail_266_e2e")
else
    println("$failures check(s) failed")
    exit(1)
end
