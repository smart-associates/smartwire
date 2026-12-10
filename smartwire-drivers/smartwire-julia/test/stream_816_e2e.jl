# Live #816 and #817 on the lab appliances. Tables T816J_* in the test
# database; the test drops them at the end.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=SWTEST \
#     julia --project=. test/stream_816_e2e.jl [small|big-stream|big-query]
# small (default): every host; small queries only (no cross join), safe on
#   NPS 7.2. Checks the stream, an early end with no cancel, the SQLSTATE.
# big-stream / big-query: the FIRST host only; give the NPS 11.2 host. Reads
#   1,000,000 rows and prints the peak memory of the process (maxrss). Run
#   each mode in its own process: maxrss is a peak.
include("../src/SmartWire.jl")
using .SmartWire

# Count each CancelRequest that the driver sends: an early end must send none.
struct CancelCount end
Base.getindex(::CancelCount) = SmartWire.CANCELS_SENT[]
Base.setindex!(::CancelCount, v) = (SmartWire.CANCELS_SENT[] = v)
const CANCELS = CancelCount()

env(k) = get(ENV, k, "")
hosts = filter(!isempty, split(env("SMARTWIRE_TEST_HOSTS"), ","))
if isempty(hosts) || env("SMARTWIRE_TEST_USER") == "" || env("SMARTWIRE_TEST_PASSWORD") == ""
    println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD (and SMARTWIRE_TEST_DB)")
    exit(2)
end
db = env("SMARTWIRE_TEST_DB") == "" ? "SWTEST" : env("SMARTWIRE_TEST_DB")
mode = isempty(ARGS) ? "small" : ARGS[1]
failures = 0
function check(ok, what)
    global failures
    ok || (failures += 1)
    println(ok ? "  ok   " : "  FAIL ", what); flush(stdout)
end
conn(h) = SmartWire.connect(host=String(h), database=db, user=env("SMARTWIRE_TEST_USER"),
                            password=env("SMARTWIRE_TEST_PASSWORD"))
ten = join(["SELECT $i" for i in 1:10], " UNION ALL ")

if mode == "small"
    for (i, h) in enumerate(hosts)
        println("host$i")
        local c = conn(h)
        SmartWire.execute(c, "DROP TABLE T816J_SMALL IF EXISTS")
        SmartWire.execute(c, "CREATE TABLE T816J_SMALL (id INT) DISTRIBUTE ON (id)")
        SmartWire.execute(c, "INSERT INTO T816J_SMALL $ten")
        rows = SmartWire.stream(c, "SELECT id FROM T816J_SMALL ORDER BY id") do s
            check(s.columns[1][1] == "ID", "columns: $(s.columns)")
            collect(s)
        end
        check(rows == [[string(k)] for k in 1:10], "stream: 10 rows in order")
        CANCELS[] = 0
        got = SmartWire.stream(c, "SELECT id FROM T816J_SMALL ORDER BY id") do s
            first(s, 2)
        end
        check(length(got) == 2 && CANCELS[] == 0, "early end: 2 rows, no cancel ($(CANCELS[]))")
        check(SmartWire.query(c, "SELECT COUNT(*) FROM T816J_SMALL").rows == [["10"]],
              "early end: the connection is usable and in step")
        SmartWire.execute(c, "BEGIN")
        s = SmartWire.stream(c, "SELECT id FROM T816J_SMALL ORDER BY id")
        iterate(s); close(s)
        check(CANCELS[] == 0, "early end in a transaction: no cancel")
        SmartWire.execute(c, "COMMIT")
        local e = try SmartWire.query(c, "SELECT * FROM T816J_NO_SUCH"); nothing catch x; x end
        check(e isa SmartWire.SmartWireError && e.sqlstate == "42P01", "query: missing table gives 42P01 ($(e === nothing ? "" : e.msg))")
        e = try SmartWire.stream(c, "SELECT * FROM T816J_NO_SUCH"); nothing catch x; x end
        check(e isa SmartWire.SmartWireError && e.sqlstate == "42P01", "stream: missing table gives 42P01")
        e = try SmartWire.query(c, "SELECT 1/0"); nothing catch x; x end
        check(e isa SmartWire.SmartWireError && e.sqlstate == "22012", "divide by zero gives 22012")
        SmartWire.execute(c, "DROP TABLE T816J_SMALL IF EXISTS")
        SmartWire.close(c)
    end
else
    h = hosts[1]
    c = conn(h)
    SmartWire.execute(c, "DROP TABLE T816J_N1000 IF EXISTS")
    SmartWire.execute(c, "CREATE TABLE T816J_N1000 (x INT8) DISTRIBUTE ON (x)")
    SmartWire.execute(c, "INSERT INTO T816J_N1000 SELECT a.n*100 + b.n*10 + d.n FROM " *
        "($(replace(ten, "SELECT " => "SELECT -1+"))) " *
        "a(n) CROSS JOIN ($(replace(ten, "SELECT " => "SELECT -1+"))) b(n) " *
        "CROSS JOIN ($(replace(ten, "SELECT " => "SELECT -1+"))) d(n)")
    sql = "SELECT a.x*1000+b.x FROM T816J_N1000 a CROSS JOIN T816J_N1000 b"
    GC.gc()
    base = Sys.maxrss() / 2^20
    t0 = time()
    n = 0
    if mode == "big-stream"
        n = SmartWire.stream(c, sql) do s
            m = 0
            for _ in s
                m += 1
            end
            m
        end
    else
        n = length(SmartWire.query(c, sql).rows)
    end
    peak = Sys.maxrss() / 2^20
    check(n == 1_000_000, "$mode: $n rows")
    println("  $mode: maxrss before $(round(base, digits=1)) MB, peak $(round(peak, digits=1)) MB, " *
            "$(round(time() - t0, digits=1)) s")
    if mode == "big-stream"
        # The timeout: the caller's time does not count; a stalled server does.
        CANCELS[] = 0
        k = SmartWire.stream(c, "SELECT x FROM T816J_N1000"; timeout = 30) do s
            m = 0
            for _ in s
                m += 1
                m % 250 == 0 && sleep(1.0)    # 4 s of caller time
            end
            m
        end
        check(k == 1000 && CANCELS[] == 0, "timeout 30 s with 4 s of caller time: no timeout")
        e = try
            SmartWire.stream(c, sql * " CROSS JOIN T816J_N1000 d WHERE a.x+b.x+d.x < 0"; timeout = 0.5) do s
                for _ in s end
            end
            nothing
        catch x
            x
        end
        check(e isa SmartWire.SmartWireError && e.sqlstate == "57014" && CANCELS[] == 1,
              "a slow statement with timeout 0.5 s: 57014 and one cancel ($(repr(e)), cancels $(CANCELS[]))")
        check(SmartWire.query(c, "SELECT 1").rows == [["1"]], "after the timeout the connection is usable")
    end
    SmartWire.execute(c, "DROP TABLE T816J_N1000 IF EXISTS")
    SmartWire.close(c)
end
exit(failures == 0 ? 0 : 1)
