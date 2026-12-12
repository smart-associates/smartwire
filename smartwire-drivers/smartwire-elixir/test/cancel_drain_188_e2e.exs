# Live #188: the read timeout and SmartWire.cancel/1 during a running NZPLSQL
# loop procedure. The driver must cancel and drain, not close; the next
# statement then returns its own answer. Light load only: the procedure only
# counts (no table data). It creates one procedure with the prefix SWEX188_
# and drops it.
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=.. \
#   [SMARTWIRE_TEST_SPIN=200000] [SMARTWIRE_TEST_SECURITY_LEVEL=3] \
#     elixir test/cancel_drain_188_e2e.exs
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)

# (#1074) The test database comes only from SMARTWIRE_TEST_DB: no default.
defmodule LiveTestDb do
  def fetch! do
    case System.get_env("SMARTWIRE_TEST_DB") do
      v when v in [nil, ""] ->
        IO.puts("set SMARTWIRE_TEST_DB to the test database: this test has no default database")
        System.halt(2)

      v ->
        v
    end
  end
end

env = fn k -> System.get_env(k) || "" end
hosts = env.("SMARTWIRE_TEST_HOSTS") |> String.split(",", trim: true)

if hosts == [] or env.("SMARTWIRE_TEST_USER") == "" or env.("SMARTWIRE_TEST_PASSWORD") == "" do
  IO.puts("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB")
  System.halt(2)
end

db = LiveTestDb.fetch!()
spin = case env.("SMARTWIRE_TEST_SPIN") do "" -> 200_000; v -> String.to_integer(v) end
level = case env.("SMARTWIRE_TEST_SECURITY_LEVEL") do "" -> 0; v -> String.to_integer(v) end

proc = """
CREATE OR REPLACE PROCEDURE SWEX188_SPIN(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS
BEGIN_PROC
DECLARE
  n ALIAS FOR $1;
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

counter = :counters.new(2, [])
check = fn ok, label ->
  if ok, do: (:counters.add(counter, 1, 1); IO.puts("  ok #{label}")),
    else: (:counters.add(counter, 2, 1); IO.puts("  FAIL #{label}"))
end
is42 = fn c -> match?({:ok, %{rows: [["42"]]}}, SmartWire.query(c, "SELECT 42")) end
cancel_text? = fn m -> String.contains?(m, "Query was cancelled") or String.contains?(m, "Current transaction block is aborted") end
call = "CALL SWEX188_SPIN(#{spin})"

for {host, i} <- Enum.with_index(hosts, 1) do
  IO.puts("host #{i}:")
  base = [host: host, database: db, user: env.("SMARTWIRE_TEST_USER"),
          password: env.("SMARTWIRE_TEST_PASSWORD"), security_level: level]
  {:ok, c0} = SmartWire.connect(base)
  {:ok, _} = SmartWire.query(c0, proc)
  t0 = System.monotonic_time(:millisecond)
  {:ok, _} = SmartWire.query(c0, call)
  IO.puts("  uncancelled CALL took #{System.monotonic_time(:millisecond) - t0} ms")
  SmartWire.close(c0)

  # a 1 s read timeout fires during the CALL
  {:ok, c} = SmartWire.connect(base ++ [timeout: 1_000])
  t0 = System.monotonic_time(:millisecond)
  res = SmartWire.query(c, call)
  el = System.monotonic_time(:millisecond) - t0
  check.(match?({:error, "timeout" <> _}, res) and cancel_text?.(elem(res, 1)),
         "timeout after 1 s: #{inspect(res)} (#{el} ms)")
  check.(is42.(c), "after the timeout, SELECT 42 = 42 on the same connection")
  SmartWire.close(c)

  # cancel/1 from another process after 1 s
  {:ok, c} = SmartWire.connect(base)
  me = self()
  spawn(fn -> Process.sleep(1_000); send(me, {:cancel, SmartWire.cancel(c)}) end)
  res = SmartWire.query(c, call)
  got = receive do {:cancel, v} -> v after 6_000 -> :none end
  check.(got == true, "cancel/1 returned true")
  check.(match?({:error, m} when is_binary(m), res) and cancel_text?.(elem(res, 1)),
         "cancel/1: statement ended with the server error (#{inspect(res)})")
  check.(is42.(c), "after cancel/1, SELECT 42 = 42")

  {:ok, _} = SmartWire.query(c, "DROP PROCEDURE SWEX188_SPIN(INTEGER)")
  {:ok, left} = SmartWire.query(c, "SELECT objname FROM _v_object_data WHERE objname LIKE 'SWEX188%'")
  check.(left.rows == [], "cleanup: no SWEX188 objects left (#{length(left.rows)})")
  SmartWire.close(c)
end

passed = :counters.get(counter, 1)
failed = :counters.get(counter, 2)
IO.puts("#{passed} passed, #{failed} failed")
System.halt(if failed == 0, do: 0, else: 1)
