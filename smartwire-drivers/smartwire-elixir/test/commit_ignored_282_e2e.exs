# Live #282: the COMMIT of a transaction that the server aborted gets the tag
# COMMIT and the notice "... COMMIT ignored ...". The driver must return
# SQLSTATE 40000, and no row may be stored. To get the real notice, the test
# hides the failed statement from the driver: it clears the driver's
# "failed" flag, so the driver sends the COMMIT (else it refuses it first,
# #237). Short statements only. It creates the table SW282_EX_T and drops it.
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=.. \
#     elixir test/commit_ignored_282_e2e.exs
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
check = fn cond, m -> if cond, do: IO.puts("ok #{m}"), else: (IO.puts("FAILED: #{m}"); System.halt(1)) end
is40000 = fn r -> match?({:error, m} when is_binary(m), r) and elem(r, 1) =~ "40000" and elem(r, 1) =~ ~r/commit ignored/i end

for {host, i} <- Enum.with_index(hosts, 1) do
  {:ok, c} = SmartWire.connect(host: host, database: db, user: env.("SMARTWIRE_TEST_USER"),
                               password: env.("SMARTWIRE_TEST_PASSWORD"))
  q = fn sql -> SmartWire.query(c, sql) end
  count = fn -> {:ok, r} = q.("select count(*) from SW282_EX_T"); r.rows |> hd() |> hd() end
  # the driver keeps "failed" in slot 5 of its state (#237); 0 hides it
  hide_failure = fn -> :atomics.put(c.state, 5, 0) end
  abort_tx = fn ->
    {:ok, _} = q.("begin")
    {:ok, _} = q.("insert into SW282_EX_T values (1)")
    {:error, _} = q.("select * from SW282_EX_NOSUCH")
    hide_failure.()
    check.(SmartWire.transaction_status(c) == :active, "#{i}: the driver no longer sees the failure")
  end

  {:ok, _} = q.("drop table SW282_EX_T if exists")
  {:ok, _} = q.("create table SW282_EX_T (a int)")

  abort_tx.()
  r = q.("commit")
  check.(is40000.(r), "#{i}: COMMIT of the aborted transaction gives 40000 with the notice: #{inspect(r)}")
  check.(SmartWire.transaction_status(c) == :idle, "#{i}: :idle after the rolled-back COMMIT")
  check.(count.() == "0", "#{i}: no row was stored")

  abort_tx.()
  r = q.("commit work")
  check.(is40000.(r), "#{i}: COMMIT WORK gives 40000: #{inspect(r)}")

  # COMMIT as the second statement of a text
  abort_tx.()
  r = SmartWire.query_multi(c, "select 1; commit")
  check.(is40000.(r), "#{i}: SELECT 1; COMMIT gives 40000 first: #{inspect(r)}")
  check.(SmartWire.transaction_status(c) != :active, "#{i}: not :active after it")
  check.(count.() == "0", "#{i}: still no row")

  # a real COMMIT still succeeds
  {:ok, _} = q.("begin")
  {:ok, _} = q.("insert into SW282_EX_T values (2)")
  check.(match?({:ok, _}, q.("commit")), "#{i}: a normal COMMIT succeeds")
  check.(count.() == "1", "#{i}: the normal COMMIT stored its row")

  {:ok, _} = q.("drop table SW282_EX_T")
  :ok = SmartWire.close(c)
end

IO.puts("ALL #282 LIVE CHECKS PASSED")
