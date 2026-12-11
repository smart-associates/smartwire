# Live #1068 (contract 9.10.1): cancel and query timeout on a real appliance.
# RUN IT ON NPS 11.2 ONLY: no cancel or timeout test on NPS 7.2.
#   - cancel/1 during a statement ends it; the connection stays in step;
#   - cancel/1 after the complete answer sends nothing: the transaction
#     stays open and COMMIT commits;
#   - cancel/1 at the end of a short statement in a transaction, many times:
#     every later statement gets its own answer, and a COMMIT that returns
#     ok has committed (a second session reads the row);
#   - the query_timeout session setting cancels a statement at its moment;
#   - the pool cancels the statement of a caller that exited, and the next
#     borrower gets a new session before the statement would have ended.
# Creates I1068_T and I1068_SPIN in the test database and drops them.
#
#   SMARTWIRE_TEST_HOSTS="host" SMARTWIRE_TEST_USER=... SMARTWIRE_TEST_PASSWORD=...
#   SMARTWIRE_TEST_DB=... [SMARTWIRE_TEST_SECURITY_LEVEL=3] elixir test/late_cancel_1068_live.exs
Mix.install([{:db_connection, "~> 2.7"}, {:decimal, ">= 3.2.1 and < 4.0.0"}], consolidate_protocols: false)
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("../lib/smart_wire.ex", __DIR__)
Code.require_file("../lib/smart_wire/types.ex", __DIR__)
Code.require_file("../lib/smart_wire/db_connection.ex", __DIR__)

env = fn k -> System.get_env(k) || "" end
hosts = env.("SMARTWIRE_TEST_HOSTS") |> String.split(",", trim: true)
db = env.("SMARTWIRE_TEST_DB")

if hosts == [] or db == "" or env.("SMARTWIRE_TEST_USER") == "" or env.("SMARTWIRE_TEST_PASSWORD") == "" do
  IO.puts("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB")
  System.halt(2)
end

Logger.configure(level: :error)
level = case env.("SMARTWIRE_TEST_SECURITY_LEVEL") do "" -> 0; v -> String.to_integer(v) end
bad = :counters.new(1, [])

check = fn name, ok?, detail ->
  IO.puts("#{if ok?, do: "ok  ", else: "FAIL"} #{name}#{if ok?, do: "", else: " " <> inspect(detail)}")
  unless ok?, do: :counters.add(bad, 1, 1)
end

proc = """
CREATE OR REPLACE PROCEDURE I1068_SPIN(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS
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

ms = fn -> System.monotonic_time(:millisecond) end
cancel_text? = fn m -> m =~ "cancel" or m =~ "Cancel" or m =~ "aborted" end

for {host, i} <- Enum.with_index(hosts, 1) do
  base = [host: host, database: db, user: env.("SMARTWIRE_TEST_USER"), password: env.("SMARTWIRE_TEST_PASSWORD"), security_level: level]
  {:ok, c} = SmartWire.connect(base)
  {:ok, other} = SmartWire.connect(base)
  {:ok, %{rows: [[version]]}} = SmartWire.query(c, "SELECT version()")
  IO.puts("host#{i}: #{version |> String.split("[") |> hd() |> String.trim()}, security_level #{level}")

  if version =~ "Release 7." do
    IO.puts("this test does not run on NPS 7: no cancel or timeout test there")
    System.halt(2)
  end

  SmartWire.query(c, "DROP TABLE I1068_T IF EXISTS")
  {:ok, _} = SmartWire.query(c, "CREATE TABLE I1068_T (ID INTEGER) DISTRIBUTE ON RANDOM")
  {:ok, _} = SmartWire.query(c, proc)

  # A spin that runs about 8 s, from a short measured one.
  t0 = ms.()
  {:ok, _} = SmartWire.query(c, "CALL I1068_SPIN(20000)")
  unit = max(ms.() - t0, 1)
  spin = min(div(20_000 * 8_000, unit), 50_000_000)
  call = "CALL I1068_SPIN(#{spin})"
  IO.puts("  CALL I1068_SPIN(20000) took #{unit} ms; the long call is #{spin} loops")
  count = fn -> {:ok, r} = SmartWire.query(other, "SELECT COUNT(*) FROM I1068_T"); r.rows |> hd() |> hd() |> String.to_integer() end
  is_n = fn conn, n -> match?({:ok, %{rows: [[v]]}} when v == n, SmartWire.query(conn, "SELECT #{n}")) end

  # 1. cancel/1 during the statement.
  me = self()
  spawn(fn -> Process.sleep(1_000); send(me, {:cancel, SmartWire.cancel(c)}) end)
  t0 = ms.()
  res = SmartWire.query(c, call)
  took = ms.() - t0
  got = receive do {:cancel, v} -> v after 10_000 -> :none end
  check.("cancel/1 during a statement returns true and ends it early (#{took} ms)",
         got == true and match?({:error, _}, res) and cancel_text?.(elem(res, 1)) and took < 6_000, {got, res, took})
  check.("then the connection answers in step", is_n.(c, "41") and is_n.(c, "42"), nil)

  # 2. cancel/1 after the complete answer, in a transaction.
  {:ok, _} = SmartWire.query(c, "BEGIN")
  {:ok, _} = SmartWire.query(c, "INSERT INTO I1068_T VALUES (1)")
  r = SmartWire.cancel(c)
  Process.sleep(700)
  check.("cancel/1 after the complete answer returns false", r == false, r)
  check.("the transaction is still open and the next statement runs", SmartWire.transaction_status(c) == :active and is_n.(c, "7"), SmartWire.transaction_status(c))
  r = SmartWire.query(c, "COMMIT")
  check.("COMMIT commits: the second session reads the row", match?({:ok, _}, r) and count.() == 1, r)

  # 3. cancel/1 at the end of a short statement in a transaction.
  # The cancel leaves at 60 % to 130 % of the time that the INSERT takes, so
  # some cancels reach the server during the statement and some after it.
  t0 = ms.()
  {:ok, _} = SmartWire.query(c, "INSERT INTO I1068_T VALUES (99)")
  ins_ms = max(ms.() - t0, 1)
  rounds = 30

  out =
    for k <- 1..rounds do
      {:ok, _} = SmartWire.query(c, "BEGIN")
      before = count.()
      delay = div(ins_ms * (60 + rem(k, 8) * 10), 100)
      t = Task.async(fn -> Process.sleep(delay); SmartWire.cancel(c) end)
      ins = SmartWire.query(c, "INSERT INTO I1068_T VALUES (#{100 + k})")
      sent = Task.await(t, 15_000)
      step = SmartWire.query(c, "SELECT #{k}")
      commit = SmartWire.query(c, "COMMIT")
      # A failed transaction block needs a ROLLBACK before the next round.
      if SmartWire.transaction_status(c) != :idle, do: SmartWire.query(c, "ROLLBACK")
      now = count.()

      ks = Integer.to_string(k)
      in_step = match?({:ok, %{rows: [[^ks]]}}, step) or match?({:error, _}, step)
      truthful =
        case {ins, step, commit} do
          {{:ok, _}, {:ok, _}, {:ok, _}} -> now == before + 1
          _ -> now == before
        end

      own = is_n.(c, Integer.to_string(1000 + k))
      unless in_step and truthful and own, do: IO.puts("  round #{k}: #{inspect({sent, ins, step, commit, before, now})}")
      {in_step and own, truthful, sent, match?({:ok, _}, commit)}
    end

  check.("#{rounds} rounds: every statement after a cancel gets its own answer", Enum.all?(out, &elem(&1, 0)), nil)
  check.("#{rounds} rounds: a COMMIT that returns ok has committed, and an error has not", Enum.all?(out, &elem(&1, 1)), nil)
  IO.puts("  an INSERT takes #{ins_ms} ms; cancels sent: #{Enum.count(out, &elem(&1, 2))} of #{rounds}; commits ok: #{Enum.count(out, &elem(&1, 3))}")

  # 4. The query_timeout session setting.
  {:ok, q} = SmartWire.connect(base ++ [session: %{query_timeout: 1}, timeout: 60_000])
  t0 = ms.()
  res = SmartWire.query(q, call)
  took = ms.() - t0
  check.("query_timeout 1 s cancels the statement and names the query timeout (#{took} ms)",
         match?({:error, "timeout: the query timeout expired" <> _}, res) and took < 6_000, {res, took})
  check.("then the same connection answers", is_n.(q, "42") and SmartWire.open?(q), nil)
  r = SmartWire.query(SmartWire.put_query_timeout(q, 0), "CALL I1068_SPIN(20000)")
  check.("put_query_timeout/2 with 0 removes the limit for one call", match?({:ok, _}, r), r)
  SmartWire.close(q)

  # 5. The pool: a caller that exits during a statement.
  {:ok, pool} = SmartWire.DB.start_link(base ++ [pool_size: 1, statement_timeout: 60_000])
  {:ok, s1} = SmartWire.DB.query(pool, "SELECT CURRENT_SID")
  pid = spawn(fn -> SmartWire.DB.query(pool, call, [], timeout: 60_000) end)
  Process.sleep(1_000)
  Process.exit(pid, :kill)
  t0 = ms.()
  r = SmartWire.DB.query(pool, "SELECT CURRENT_SID", [], timeout: 30_000)
  took = ms.() - t0
  check.("the pool cancels the statement of an exited caller: the next borrower has a new session after #{took} ms",
         match?({:ok, _}, r) and elem(r, 1).rows != s1.rows and took < 5_000, {r, s1.rows, took})
  {:ok, act} = SmartWire.query(other, "SELECT COUNT(*) FROM _v_session WHERE id = #{s1.rows |> hd() |> hd()}")
  check.("the session of the exited caller is gone", act.rows == [["0"]], act.rows)
  s2 = elem(r, 1)

  r = SmartWire.DB.query(pool, call, [], query_timeout: 1, timeout: 60_000)
  # A CALL changes the session by the pool rule, so the pool opens a new
  # session after it: the test does not compare the session ids here.
  s3 = SmartWire.DB.query(pool, "SELECT 42")
  check.("the pool: query_timeout: 1 of one call cancels, and the pool answers the next query",
         match?({:error, %{__struct__: SmartWire.Error}}, r) and elem(r, 1).message =~ "the query timeout expired" and
           match?({:ok, %{rows: [[42]]}}, s3) and s2.rows != [], {r, s3})
  GenServer.stop(pool)

  {:ok, _} = SmartWire.query(c, "DROP PROCEDURE I1068_SPIN(INTEGER)")
  {:ok, _} = SmartWire.query(c, "DROP TABLE I1068_T")
  {:ok, left} = SmartWire.query(c, "SELECT objname FROM _v_object_data WHERE objname LIKE 'I1068%'")
  check.("every test object is dropped", left.rows == [], left.rows)
  SmartWire.close(other)
  SmartWire.close(c)
end

if :counters.get(bad, 1) == 0, do: IO.puts("LIVE #1068 OK"), else: System.halt(1)
