# Test for #817: a server error carries a SQLSTATE. NPS sends only the text
# "ERROR:  ...". The driver maps the text with the rows of
# src/error-rules.json, exactly as the sync Python driver (core.py
# _server_error): the first active row, in rule_order, whose `match` is in the
# text (any case) gives the code. No match gives `nothing`. The message stays
# the server text.
# Run: julia --project=. test/sqlstate_817_test.jl
include("../src/SmartWire.jl")
using .SmartWire
include("fake_nps_816.jl")

@async (sleep(120); println(stderr, "FAILED: watchdog"); exit(1))

# 1. The table loads, is sorted, and maps the known texts.
rules = SmartWire.ERROR_RULES
check(length(rules) >= 20, "error-rules.json: at least 20 rows load ($(length(rules)))")
check(issorted([r.rule_order for r in rules]), "error-rules.json: the rows are in rule_order")
check(SmartWire.sqlstate_for("ERROR:  Relation does not exist SWTEST.ADMIN.X") == "42P01",
      "the missing-table text gives 42P01")
check(SmartWire.sqlstate_for("ERROR:  Query was cancelled.") == "57014", "a cancel gives 57014")
check(SmartWire.sqlstate_for("ERROR:  no rule has this text") === nothing, "no match gives nothing")

# 2. Drift: the copy must equal the table of the sync Python driver.
py = joinpath(@__DIR__, "..", "..", "smartwire-python", "driver-src", "smartwire", "error-rules.json")
jl = joinpath(@__DIR__, "..", "src", "error-rules.json")
check(SmartWire.parse_rules(read(py, String)) == SmartWire.parse_rules(read(jl, String)),
      "src/error-rules.json equals the sync Python table (change both files together)")

# 3. The table is data: an inactive row does not fire; the first active row
# in rule_order wins, whatever the order of the rows in the file.
src = """{"rules": [
  {"rule_order": 20, "is_active": true, "match": "Boom", "sqlstate": "XX002", "class": "DataError"},
  {"rule_order": 5, "is_active": false, "match": "boom", "sqlstate": "XX000", "class": "DataError"},
  {"rule_order": 10, "is_active": true, "match": "BOOM \\"x\\"", "sqlstate": "XX001", "class": "DataError"}
]}"""
t = SmartWire.parse_rules(src)
check(SmartWire.sqlstate_for("ERROR:  boom \"x\" here", t) == "XX001", "rule_order and is_active decide")
check(SmartWire.sqlstate_for("ERROR:  boom", t) == "XX002", "the next active row fires")
saved = copy(SmartWire.ERROR_RULES)
push!(SmartWire.ERROR_RULES, (rule_order = 10_000, is_active = true, match = "zz817 new text", sqlstate = "ZZ817"))
check(SmartWire.sqlstate_for("ERROR:  ZZ817 NEW TEXT") == "ZZ817", "a row added at run time changes the result")
empty!(SmartWire.ERROR_RULES); append!(SmartWire.ERROR_RULES, saved)

# 4. Through the driver: query and query_multi give the code on the error, and
# the message stays the server text.
f = fake_nps() do f, s, sql
    if sql == "missing"
        write(s, vcat(errmsg("ERROR:  Relation does not exist SWTEST.ADMIN.NO_SUCH"), ready()))
    elseif sql == "other"
        write(s, vcat(errmsg("ERROR:  some text that no rule has"), ready()))
    else
        write(s, vcat(rowdesc("x"), datarow(1), tagmsg("SELECT 1"), ready()))
    end
    flush(s)
end
c = fake_conn(f)
e = try SmartWire.query(c, "missing"); nothing catch x; x end
check(e isa SmartWire.SmartWireError && e.sqlstate == "42P01", "query: sqlstate 42P01 ($(repr(e)))")
check(e isa SmartWire.SmartWireError && e.msg == "ERROR:  Relation does not exist SWTEST.ADMIN.NO_SUCH",
      "query: the message is the server text, unchanged")
check(e isa SmartWire.SmartWireError && e.sqlstate_rule == 90, "query: the rule is named")
e = try SmartWire.query_multi(c, "other"); nothing catch x; x end
check(e isa SmartWire.SmartWireError && e.sqlstate === nothing, "an unmapped server text gives nothing")
e = try SmartWire.query(c, "  "); nothing catch x; x end
check(e isa SmartWire.SmartWireError && e.sqlstate === nothing, "a client-side refusal gives nothing")
check(SmartWire.query(c, "ok").rows == [["1"]], "the connection stays usable")
SmartWire.close(c); close(f.srv)

failures == 0 || exit(1)
println("all #817 checks passed")
