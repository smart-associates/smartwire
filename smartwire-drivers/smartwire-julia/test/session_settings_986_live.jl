# Live check for #986 (contract docs/session-settings.md): every active
# 'set' row of the catalog applies on a real appliance, and SHOW gives the
# value back. A priority above the user limit closes the connection with
# the name of the setting. The query timeout cancels a slow statement and
# the connection stays in step: this part runs only on NPS 11 and later,
# because a cancel test must never run on NPS 7.2.
# Hosts: SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER,
# SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (required). Makes no object.
# Run: julia --project=. test/session_settings_986_live.jl
include("../src/SmartWire.jl")
using .SmartWire
const SW = SmartWire
hosts = filter(!isempty, split(get(ENV, "SMARTWIRE_TEST_HOSTS", ""), ","))
isempty(hosts) && (println("set SMARTWIRE_TEST_HOSTS"); exit(2))
const DB = get(ENV, "SMARTWIRE_TEST_DB", "")
isempty(DB) && (println("set SMARTWIRE_TEST_DB"); exit(2))
fails = 0
function check(ok, what)
    global fails += ok ? 0 : 1
    println(ok ? "ok   " : "FAIL ", what); flush(stdout)
end
threw(f) = try f(); nothing catch e; e end
conn(h; kw...) = SW.connect(host=String(h), database=DB, user=ENV["SMARTWIRE_TEST_USER"],
                            password=ENV["SMARTWIRE_TEST_PASSWORD"]; kw...)

# One value for each active 'set' row, and the texts that SHOW may give.
const VALUES = Dict(
    "time_zone" => ("Europe/Warsaw", ("europe/warsaw",)),
    "client_application_name" => ("I986 x'y\\z", ("i986 x'y\\z",)),
    "client_workstation_name" => ("ws-986", ("ws-986",)),
    "client_user_id" => ("uid-986", ("uid-986",)),
    "client_accounting_string" => ("acct-986", ("acct-986",)),
    "priority" => ("LOW", ()),
    "inlist_threshold" => ("7", ("is 7",)),
    "show_deleted_records" => ("on", ("is on", "is true")),
    "serializable" => ("on", ("is on", "is true")),
    "max_query_restarts" => ("3", ("is 3",)),
    "enable_hashjoin" => ("off", ("is off", "is false")),
    "enable_mergejoin" => ("off", ("is off", "is false")),
    "enable_nestloop" => ("off", ("is off", "is false")),
    "enable_seqscan" => ("off", ("is off", "is false")),
    "enable_jit_stats" => ("off", ("is off", "is false")),
    "enable_jit_join" => ("off", ("is off", "is false")),
    "enable_factrel_planner" => ("off", ("is off", "is false")),
    "factrel_size_threshold" => ("2e8", ("2e+08", "200000000")))
# The SHOW name of each row comes from the catalog file, not from this test.
const DOC = SW.json_value(read(SW.SESSION_CATALOG_FILE), 1)[1]
const SHOW = Dict(String(r["name"]) => r["show"] for r in DOC["settings"])
const ACTIVE = sort([r.name for r in SW.SHIPPED_SETTINGS if r.is_active && r.apply == "set"])
const SLOW = "SELECT count(*) FROM _v_obj_relation a, _v_obj_relation b, " *
             "_v_obj_relation c, _v_obj_relation d"

for (hi, h) in enumerate(hosts)
    println("== host ", hi)
    check(sort(collect(keys(VALUES))) == ACTIVE, "the test has a value for every active 'set' row")
    c = conn(h; session=Dict(k => v[1] for (k, v) in VALUES))
    try
        applied = Dict(n => v for (n, v, _) in SW.session_settings(c))
        check(sort(collect(keys(applied))) == ACTIVE, "session_settings lists every applied row ($(length(applied)))")
        for name in ACTIVE
            sh = get(SHOW, name, nothing)
            if sh === nothing
                println("ok   ", name, ": applied (the row has no SHOW)")
                continue
            end
            SW.clear_notices!(c)
            SW.query(c, "SHOW " * sh)
            got = lowercase(join(SW.notices(c), " "))
            check(any(w -> occursin(w, got), VALUES[name][2]), "$name: SHOW gives $(repr(got))")
        end
        r = SW.query(c, "SELECT 1")
        check(r.rows == [["1"]] && !c.in_tx, "the connection is in step after the settings")
    finally
        SW.close(c)
    end

    # A priority above the limit of the user: the SET fails, the error names
    # the setting and its source, and no connection stays open.
    e = threw(() -> conn(h; session=Dict("priority" => "CRITICAL")))
    if e === nothing
        println("note priority CRITICAL connected: this user has no lower priority limit")
    else
        check(e isa SW.SmartWireError && occursin("session setting 'priority'", e.msg) &&
              occursin("connect(session=...)", e.msg), "a refused SET names the setting: $(e.msg)")
    end
    # A value that the client refuses never reaches the server.
    e = threw(() -> conn(h; session=Dict("inlist_threshold" => "7; DROP TABLE X")))
    check(e isa SW.SmartWireError && occursin("inlist_threshold", e.msg), "a bad value is refused before the connect: $(e === nothing ? "no error" : e.msg)")

    c = conn(h)
    v = SW.query(c, "SELECT VERSION()").rows[1][1]
    SW.close(c)
    m = match(r"Release (\d+)", v)
    if m === nothing || parse(Int, m.captures[1]) < 11
        println("   query timeout skipped: no cancel test on NPS before 11")
        continue
    end
    c = conn(h; session=Dict("query_timeout" => 2))
    try
        check(SW.query_timeout(c) == 2.0, "query_timeout comes from the session setting")
        t0 = time()
        e = threw(() -> SW.query(c, SLOW))
        took = time() - t0
        check(e isa SW.SmartWireError && e.sqlstate == "57014" && occursin("query timeout", e.msg) && 1.5 < took < 30,
              "the slow statement times out after $(round(took, digits=1)) s: $(e === nothing ? "no error" : e.msg)")
        r = SW.query(c, "SELECT 1")
        check(r.rows == [["1"]] && !c.closed, "SELECT 1 runs after the timeout")
        r = SW.query(c, "SELECT 2"; timeout=0)
        check(r.rows == [["2"]], "timeout=0 switches the limit off for one call")
    finally
        SW.close(c)
    end
end
println(fails == 0 ? "all ok" : "$fails failure(s)")
exit(fails == 0 ? 0 : 1)
