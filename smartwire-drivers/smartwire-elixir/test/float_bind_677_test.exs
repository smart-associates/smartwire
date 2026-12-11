# Regression test (#677): a float parameter renders as
# CAST('<shortest text>' AS DOUBLE PRECISION), as JDBC does (#268/#358).
# NPS reads a bare number as NUMERIC first; a 17-digit float with a large or
# small exponent failed with "make_const: numeric value out of range".
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")

fail = fn msg -> IO.puts("FAILED " <> msg); System.halt(1) end

for v <- [1.7976931348623157e308, 2.2250738585072014e-308, 1.2345678901234567e38, -2.5, 0.1, 0.0] do
  got = SmartWire.literal(v)
  case Regex.run(~r/^ CAST\('([^']+)' AS DOUBLE PRECISION\)$/, got) do
    [_, text] ->
      {back, ""} = Float.parse(text)
      if back != v, do: fail.("text #{text} reads back as #{back}, want #{v}")
    _ -> fail.("literal(#{v}) = #{inspect(got)}, want a double cast")
  end
end

if SmartWire.literal(7) != " 7", do: fail.("an integer must stay bare")
IO.puts("[OK] float_bind_677_test")
