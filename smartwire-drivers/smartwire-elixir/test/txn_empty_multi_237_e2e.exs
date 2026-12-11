# Live #237: statements after an error in a transaction, COMMIT of a failed
# transaction, empty SQL and multi-statement SQL, on a real appliance. Short
# statements only; every statement is read to its end before the next one
# (a close under a running query restarts NPS 7.2). It creates the table
# SW237_EX_T and drops it.
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=.. \
#     elixir test/txn_empty_multi_237_e2e.exs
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

check = fn cond, m -> unless cond, do: (IO.puts("FAILED: #{m}"); System.halt(1)) end
has = fn res, text -> match?({:error, m} when is_binary(m), res) and String.contains?(elem(res, 1), text) end

for {host, i} <- Enum.with_index(hosts, 1) do
  open = fn ->
    {:ok, c} = SmartWire.connect(host: host, database: db, user: env.("SMARTWIRE_TEST_USER"),
                                 password: env.("SMARTWIRE_TEST_PASSWORD"))
    c
  end

  c = open.()
  q = fn sql -> SmartWire.query(c, sql) end
  {:ok, _} = q.("drop table SW237_EX_T if exists")
  {:ok, _} = q.("create table SW237_EX_T (a int, b varchar(5))")

  # 1. error in a transaction: later statements and COMMIT fail, nothing stored
  {:ok, _} = q.("begin")
  check.(match?({:error, _}, q.("select * from SW237_EX_nosuch")), "#{i}: the bad select must fail")
  check.(SmartWire.transaction_status(c) == :failed, "#{i}: status must be :failed")
  r = q.("insert into SW237_EX_T values (1,'a')")
  check.(has.(r, "25P02"), "#{i}: INSERT must return 25P02, got #{inspect(r)}")
  r = q.("select 99 as a")
  check.(has.(r, "25P02"), "#{i}: SELECT must return 25P02, got #{inspect(r)}")
  r = q.("commit")
  check.(has.(r, "40000"), "#{i}: COMMIT must return 40000, got #{inspect(r)}")
  check.(SmartWire.transaction_status(c) == :idle, "#{i}: status after COMMIT must be :idle")
  c2 = open.()
  r = SmartWire.query(c2, "select count(*) from SW237_EX_T")
  check.(match?({:ok, %{rows: [["0"]]}}, r), "#{i}: no row may be stored (second session), got #{inspect(r)}")
  SmartWire.close(c2)
  IO.puts("ok #237 #{i}: failed transaction -> 25P02, COMMIT -> 40000, 0 rows")

  # 2. "begin; error" in one call, then ROLLBACK after a comment
  check.(match?({:error, _}, q.("begin; select 1/0")), "#{i}: begin; 1/0 must fail")
  check.(has.(q.("select 5"), "25P02"), "#{i}: next statement must be refused")
  check.(match?({:ok, _}, q.("/* end */ rollback")), "#{i}: ROLLBACK must pass")
  check.(match?({:ok, %{rows: [["6"]]}}, q.("select 6")), "#{i}: select 6 after ROLLBACK")
  IO.puts("ok #237 #{i}: 'begin; 1/0' leaves a failed transaction; ROLLBACK ends it")

  # 3. a good transaction still commits
  {:ok, _} = q.("begin")
  {:ok, 1} = SmartWire.execute(c, "insert into SW237_EX_T values (1,'a')")
  check.(match?({:ok, _}, q.("commit")), "#{i}: a good COMMIT must succeed")
  check.(match?({:ok, %{rows: [["1"]]}}, q.("select count(*) from SW237_EX_T")), "#{i}: one row stored")
  IO.puts("ok #237 #{i}: a good transaction commits")

  # 4. empty SQL
  for blank <- ["", "   "], do: check.(has.(q.(blank), "empty SQL"), "#{i}: blank SQL must fail")
  check.(match?({:ok, %{rows: [["1"]]}}, q.("select 1 as a")), "#{i}: select 1 after empty SQL")
  check.(match?({:ok, %{rows: [["2"]]}}, q.("select 2 as a")), "#{i}: select 2 after empty SQL")
  IO.puts("ok #237 #{i}: empty SQL refused; later results in step")

  # 5. multi-statement
  r = SmartWire.query_multi(c, "select 1 as a; select 2 as b")
  check.(match?({:ok, [%{columns: [{"A", _}], rows: [["1"]]}, %{columns: [{"B", _}], rows: [["2"]]}]}, r),
         "#{i}: query_multi must return both results, got #{inspect(r)}")
  r = SmartWire.query_multi(c, "select 1 as a; select 1/0; select 3 as c")
  check.(match?({:error, _}, r), "#{i}: an error in the middle must fail, got #{inspect(r)}")
  check.(match?({:ok, %{rows: [["7"]]}}, q.("select 7")), "#{i}: select 7 after the multi error")
  IO.puts("ok #237 #{i}: query_multi returns every result; a middle error is an error")

  {:ok, _} = q.("drop table SW237_EX_T")
  SmartWire.close(c)
end

IO.puts("ALL #237 LIVE TESTS PASSED")
