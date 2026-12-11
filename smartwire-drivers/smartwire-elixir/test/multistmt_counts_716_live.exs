# Live #716: a failed multi-statement text reports the statements that ran and
# the commit state. It creates the table SW716_ELIXIR and drops it.
# A second session counts the rows. Never closes a client mid-query.
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=.. \
#     elixir test/multistmt_counts_716_live.exs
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

conn = fn host ->
  {:ok, c} =
    SmartWire.connect(host: host, database: db, user: env.("SMARTWIRE_TEST_USER"),
                      password: env.("SMARTWIRE_TEST_PASSWORD"))
  c
end

check = fn name, ok?, detail ->
  IO.puts("#{if ok?, do: "ok  ", else: "FAIL"} #{name} #{if ok?, do: "", else: detail}")
  unless ok?, do: System.halt(1)
end

count = fn c ->
  {:ok, r} = SmartWire.query(c, "SELECT COUNT(*) FROM SW716_ELIXIR")
  r.rows |> hd() |> hd() |> to_string() |> String.to_integer()
end

bad =
  "INSERT INTO SW716_ELIXIR VALUES (1); INSERT INTO SW716_ELIXIR VALUES (2); " <>
    "INSERT INTO SW716_ELIXIR VALUES ('toolongvalue')"

for {host, i} <- Enum.with_index(hosts, 1) do
  c = conn.(host)
  other = conn.(host)
  {:ok, _} = SmartWire.execute(c, "DROP TABLE SW716_ELIXIR IF EXISTS")
  {:ok, _} = SmartWire.execute(c, "CREATE TABLE SW716_ELIXIR (v CHAR(3)) DISTRIBUTE ON RANDOM")

  try do
    # autocommit
    {:error, m} = SmartWire.execute(c, bad)
    IO.puts("host#{i} autocommit: #{m}")
    check.("host#{i} autocommit names statement 3", m =~ "statement 3 failed", m)
    check.("host#{i} autocommit says 2 rows committed", m =~ "statements 1-2 ran (2 rows) and are committed", m)
    check.("host#{i} second session sees 2 rows", count.(other) == 2, "count")

    # transaction
    {:ok, _} = SmartWire.query(c, "BEGIN")
    {:error, m2} = SmartWire.query_multi(c, bad)
    IO.puts("host#{i} transaction: #{m2}")
    check.("host#{i} tx says not committed, aborted", m2 =~ "not committed, the transaction is aborted", m2)
    check.("host#{i} tx status is failed", SmartWire.transaction_status(c) == :failed, "")
    {:ok, _} = SmartWire.query(c, "ROLLBACK")
    check.("host#{i} second session still sees 2 rows", count.(other) == 2, "count")
  after
    SmartWire.query(c, "ROLLBACK")
    SmartWire.execute(c, "DROP TABLE SW716_ELIXIR IF EXISTS")
  end
end

IO.puts("LIVE #716 OK")
