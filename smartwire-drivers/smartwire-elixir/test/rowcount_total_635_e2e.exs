# Live #635: execute of a multi-statement text gives the total. It creates the
# table SW635_EX_T and drops it.
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=.. \
#     elixir test/rowcount_total_635_e2e.exs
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

for {host, i} <- Enum.with_index(hosts, 1) do
  {:ok, c} = SmartWire.connect(host: host, database: db, user: env.("SMARTWIRE_TEST_USER"),
                               password: env.("SMARTWIRE_TEST_PASSWORD"))
  {:ok, _} = SmartWire.execute(c, "DROP TABLE SW635_EX_T IF EXISTS")
  {:ok, _} = SmartWire.execute(c, "CREATE TABLE SW635_EX_T (id INT, v INT) DISTRIBUTE ON (id)")
  r = SmartWire.execute(c, "INSERT INTO SW635_EX_T SELECT 1,0 UNION ALL SELECT 2,0 UNION ALL SELECT 3,0; UPDATE SW635_EX_T SET v=9 WHERE id<3; SELECT 1")
  {:ok, _} = SmartWire.execute(c, "DROP TABLE SW635_EX_T IF EXISTS")
  IO.puts("#{if r == {:ok, 5}, do: "ok  ", else: "FAIL"} host#{i}: execute gave #{inspect(r)} (want {:ok, 5})")
  if r != {:ok, 5}, do: System.halt(1)
end
