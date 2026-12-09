# Regression test (#677): a float parameter renders as
# CAST('<shortest text>' AS DOUBLE PRECISION), as JDBC does (#268/#358).
# NPS reads a bare number as NUMERIC first; a 17-digit Float64 with a large or
# small exponent failed with "make_const: numeric value out of range".
# Run: julia --project=. test/float_bind_677_test.jl
include("../src/SmartWire.jl")
using .SmartWire

failures = 0
function check(ok, what)
  global failures
  ok || (println("FAILED ", what); failures += 1)
end

for v in (floatmax(Float64), floatmin(Float64), 1.2345678901234567e38, -2.5, 0.1, 0.0)
  got = SmartWire.literal(v)
  m = match(r"^ CAST\('([^']+)' AS DOUBLE PRECISION\)$", got)
  check(m !== nothing, "literal($v) = $(repr(got)), want a double cast")
  m === nothing && continue
  check(parse(Float64, m.captures[1]) === v, "text $(m.captures[1]) reads back as $v")
end
check(SmartWire.literal(0.5f0) == " CAST('0.5' AS DOUBLE PRECISION)", "a Float32 goes as its exact Float64")
check(SmartWire.literal(7) == " 7", "an Integer stays bare")
failures == 0 || exit(1)
println("ok float_bind_677")
