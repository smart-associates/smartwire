# Regression test (#46): a number renders with a leading space, so "100-?"
# with -1 cannot form the '--' line comment.
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
for {v, want} <- [{-1, " -1"}, {5, " 5"}, {-2.5, " CAST('-2.5' AS DOUBLE PRECISION)"}] do
  got = SmartWire.literal(v)
  if got != want do
    IO.puts("FAILED literal(#{inspect(v)}) = #{inspect(got)}, want #{inspect(want)}")
    System.halt(1)
  end
end
sql = "100-" <> SmartWire.literal(-1)
if String.contains?(sql, "--"), do: (IO.puts("FAILED #{sql}"); System.halt(1))
IO.puts("[OK] numeric_literal_test")
