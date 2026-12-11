# Live #254: the COMMIT outcome rules must not turn a real COMMIT into an
# error, and NPS refuses END and ABORT (so they need no COMMIT/ROLLBACK
# mapping). Short statements only. It creates the table SW254_EX_T and drops
# it. A ROLLBACK tag in answer to COMMIT and a lost link cannot be produced
# with a short query; the offline test covers them.
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=.. \
#     elixir test/commit_outcome_254_e2e.exs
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

for {host, i} <- Enum.with_index(hosts, 1) do
  {:ok, c} = SmartWire.connect(host: host, database: db, user: env.("SMARTWIRE_TEST_USER"),
                               password: env.("SMARTWIRE_TEST_PASSWORD"))
  q = fn sql -> SmartWire.query(c, sql) end
  count = fn -> {:ok, r} = q.("select count(*) from SW254_EX_T"); r.rows |> hd() |> hd() end
  {:ok, _} = q.("drop table SW254_EX_T if exists")
  {:ok, _} = q.("create table SW254_EX_T (a int)")

  {:ok, _} = q.("begin")
  {:ok, _} = q.("insert into SW254_EX_T values (1)")
  r = q.("commit")
  check.(match?({:ok, _}, r), "#{i}: COMMIT gives success (#{inspect(r)})")
  check.(count.() == "1", "#{i}: the COMMIT stored the row")
  check.(SmartWire.transaction_status(c) == :idle, "#{i}: :idle after COMMIT")

  r = SmartWire.query_multi(c, "begin; insert into SW254_EX_T values (2); /* a /* nested */ ; */ commit work")
  check.(match?({:ok, [_, _, _]}, r), "#{i}: BEGIN; INSERT; COMMIT WORK in one text gives success (#{inspect(r)})")
  check.(count.() == "2", "#{i}: the text COMMIT stored the row")

  r = SmartWire.query_multi(c, "begin; select 'a\\'; commit")
  check.(match?({:ok, [_, _, _]}, r), "#{i}: a backslash in a literal is no escape (#{inspect(r)})")

  # END and ABORT: NPS refuses both as syntax errors
  {:ok, _} = q.("begin")
  r_end = q.("end")
  check.(match?({:error, _}, r_end), "#{i}: NPS refuses END: #{inspect(r_end)}")
  {:ok, _} = q.("rollback")
  {:ok, _} = q.("begin")
  r_abort = q.("abort")
  check.(match?({:error, _}, r_abort), "#{i}: NPS refuses ABORT: #{inspect(r_abort)}")
  {:ok, _} = q.("rollback")

  {:ok, _} = q.("drop table SW254_EX_T")
  :ok = SmartWire.close(c)
end

IO.puts("ALL #254 LIVE CHECKS PASSED")
