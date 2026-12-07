# Live #188: an interrupt, SmartWire.cancel from a Timer, and close from
# another task during a running NZPLSQL loop procedure. The driver must cancel
# and drain, not close under the query; the next statement then returns its
# own answer. Light load only: the procedure only counts (no table data). It
# creates one procedure with the prefix SWJL188_ and drops it.
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=SWTEST \
#   [SMARTWIRE_TEST_SPIN=200000] [SMARTWIRE_TEST_SECURITY_LEVEL=3] \
#     julia --project=. test/cancel_drain_188_e2e.jl
include("../src/SmartWire.jl")
using .SmartWire

env(k) = get(ENV, k, "")
hosts = filter(!isempty, split(env("SMARTWIRE_TEST_HOSTS"), ","))
if isempty(hosts) || env("SMARTWIRE_TEST_USER") == "" || env("SMARTWIRE_TEST_PASSWORD") == ""
    println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD (and SMARTWIRE_TEST_DB)")
    exit(2)
end
db = env("SMARTWIRE_TEST_DB") == "" ? "SWTEST" : env("SMARTWIRE_TEST_DB")
spin = env("SMARTWIRE_TEST_SPIN") == "" ? 200000 : parse(Int, env("SMARTWIRE_TEST_SPIN"))
level = env("SMARTWIRE_TEST_SECURITY_LEVEL") == "" ? 0 : parse(Int, env("SMARTWIRE_TEST_SECURITY_LEVEL"))

const PROC = """
CREATE OR REPLACE PROCEDURE SWJL188_SPIN(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS
BEGIN_PROC
DECLARE
  n ALIAS FOR \$1;
  i INTEGER;
BEGIN
  i := 0;
  WHILE i < n LOOP
    i := i + 1;
  END LOOP;
  RETURN i;
END;
END_PROC
"""

passed = 0; failed = 0
function check(ok, label)
    global passed, failed
    ok ? (passed += 1; println("  ok $label")) : (failed += 1; println("  FAIL $label"))
end
is42(c) = try SmartWire.query(c, "SELECT 42").rows == [["42"]] catch; false end
cancel_text(e) = e isa SmartWire.SmartWireError &&
    (occursin("Query was cancelled", e.msg) || occursin("Current transaction block is aborted", e.msg))
run(c, sql) = try SmartWire.query(c, sql) catch e; e end
call = "CALL SWJL188_SPIN($spin)"

for (i, host) in enumerate(hosts)
    println("host $i:")
    conn() = SmartWire.connect(host=String(host), database=db, user=env("SMARTWIRE_TEST_USER"),
                               password=env("SMARTWIRE_TEST_PASSWORD"), security_level=level)
    c = conn()
    SmartWire.query(c, PROC)
    t0 = time(); SmartWire.query(c, call)
    println("  uncancelled CALL took $(round(time() - t0; digits=1)) s")
    try
        # an interrupt after 1 s (as Ctrl-C)
        t = current_task()
        tm = Timer(_ -> (istaskdone(t) || schedule(t, InterruptException(); error=true)), 1.0)
        t0 = time(); res = run(c, call); close(tm)
        check(res isa InterruptException, "interrupt after 1 s: $(typeof(res)) ($(round(time() - t0; digits=1)) s)")
        check(is42(c), "after the interrupt, SELECT 42 = 42 on the same connection")

        # SmartWire.cancel from a Timer after 1 s
        got = Ref{Any}(:none)
        tm = Timer(_ -> (got[] = SmartWire.cancel(c)), 1.0)
        res = run(c, call)
        timedwait(() -> got[] !== :none, 6.0)
        check(got[] === true, "cancel from a Timer returned true")
        check(cancel_text(res), "cancel: statement ended with the server error ($(res isa Exception ? sprint(showerror, res) : res))")
        check(is42(c), "after cancel, SELECT 42 = 42")
    catch e
        check(false, "unexpected error: $(sprint(showerror, e))")
    end

    # close from another task while the CALL runs: cancel and drain first
    c2 = conn()
    qt = @async run(c2, call)
    sleep(1.0)
    SmartWire.close(c2)
    res = fetch(qt)
    check(cancel_text(res), "close from another task: the CALL ended with the cancel error first ($(res isa Exception ? sprint(showerror, res) : res))")

    SmartWire.query(c, "DROP PROCEDURE SWJL188_SPIN(INTEGER)")
    left = SmartWire.query(c, "SELECT objname FROM _v_object_data WHERE objname LIKE 'SWJL188%'")
    check(isempty(left.rows), "cleanup: no SWJL188 objects left ($(length(left.rows)))")
    SmartWire.close(c)
end
println("$passed passed, $failed failed")
exit(failed == 0 ? 0 : 1)
