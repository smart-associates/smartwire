# Test for #987: the DBConnection layer (SmartWire.Protocol, SmartWire.DB)
# and the typed values (SmartWire.Types).
#   - pool, query with parameters, typed and text values;
#   - transactions: commit, rollback, a failed statement rolls back and never
#     commits, a transaction statement in a query is refused before the send,
#     a query that leaves a transaction open is rolled back (brief rule 8);
#   - a statement that changes the session closes that session: the next
#     borrower gets a new one; the :after_connect setup is kept;
#   - streams: batches, and an early end drains with no cancel (#816);
#   - a caller that exits during a statement: the statement process reads
#     the answer to its end, and the pool cancels before the close (#188);
#   - an unknown start option raises before anything starts (#534).
#
# Offline: a loopback fake appliance (test/support/scripted_nps.exs). The
# script fetches db_connection and decimal from hex.pm (Mix.install).
# Run: elixir test/dbconnection_987_test.exs
Mix.install([{:db_connection, "~> 2.7"}, {:decimal, ">= 3.2.1 and < 4.0.0"}], consolidate_protocols: false)
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("../lib/smart_wire/types.ex", __DIR__)
Code.require_file("../lib/smart_wire/db_connection.ex", __DIR__)
Code.require_file("support/scripted_nps.exs", __DIR__)

defmodule DBConnection987Test do
  import ScriptedNps
  alias SmartWire.{DB, Types, Interval}

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok #987 #{name}")
    else
      IO.puts("FAIL #987 #{name} #{detail}")
      if System.get_env("KEEP_GOING"), do: nil, else: System.halt(1)
    end
  end

  def tdesc(cols),
    do: msg("T", <<length(cols)::16>> <>
                   Enum.map_join(cols, fn {n, o} -> n <> <<0, o::signed-32, 4::16, -1::signed-32, 0>> end))

  def drow(vals) do
    n = length(vals)
    bits = Enum.reduce(Enum.with_index(vals), 0, fn {v, i}, a -> if v, do: Bitwise.bor(a, Bitwise.bsl(1, 8 * div(n + 7, 8) - 1 - i)), else: a end)
    msg("D", <<bits::size(8 * div(n + 7, 8))>> <> Enum.map_join(vals, fn v -> if v, do: <<byte_size(v) + 4::signed-32>> <> v, else: "" end))
  end

  def text(cols, rows), do: msg("P", "") <> tdesc(cols) <> Enum.map_join(rows, &drow/1) <> ctag("SELECT")

  @typed_cols [{"I", 23}, {"B8", 20}, {"N", 1700}, {"F", 701}, {"D", 1082}, {"TS", 1114}, {"BO", 16}, {"S", 1043}, {"X", 23}]

  def script("SELECT typed" <> _),
    do: {:send, text(@typed_cols, [["7", "9007199254740993", "-12.50", "1.5", "2024-02-29", "2024-02-29 13:14:15.25",
                                    "true", "héllo", nil]])}
  def script("INSERT INTO t VALUES" <> _), do: {:send, ctag("INSERT 0 1")}
  def script("SELECT bad"), do: {:send, msg("P", "") <> err("division by zero")}
  def script("E'x'; BEGIN"), do: {:send, ctag("SELECT") <> ctag("BEGIN")}
  def script("BEGIN"), do: {:send, ctag("BEGIN")}
  def script("COMMIT"), do: {:send, ctag("COMMIT")}
  def script("ROLLBACK"), do: {:send, ctag("ROLLBACK")}
  def script("SELECT 1"), do: {:send, select1("1")}
  def script("SET x = 1"), do: {:send, ctag("SET VARIABLE")}
  def script("CREATE TEMP TABLE tt (a int)"), do: {:send, ctag("CREATE TABLE")}
  def script("SELECT big"), do: {:send, text([{"A", 23}], for(i <- 1..5, do: [Integer.to_string(i)]))}

  def script("SELECT slow") do
    {:exchange, msg("P", "") <> tdesc([{"A", 23}]),
     fn s ->
       # The answer comes after 1.5 s. Then the fake waits for the close of
       # the client and records how long after the answer the close came.
       Process.sleep(1500)
       :gen_tcp.send(s, drow(["1"]) <> ctag("SELECT") <> z())
       t0 = System.monotonic_time(:millisecond)
       _ = :gen_tcp.recv(s, 0, 20_000)
       Agent.update(:slow_close, fn _ -> System.monotonic_time(:millisecond) - t0 end)
     end}
  end

  def script("SELECT qt"), do: {:delay, 4_000, select1("1")}
  def script("CALL noisy()"), do: {:send, notice("first") <> notice("second") <> ctag("CALL")}
  def script(_), do: {:send, ctag("SELECT")}

  def logins(st), do: Enum.count(log(st), &String.starts_with?(&1, "set client_version"))

  def unit do
    check("int", Types.decode("-42", 23) == -42)
    check("int8 beyond 2^53", Types.decode("9007199254740993", 20) == 9_007_199_254_740_993)
    check("float", Types.decode("1.5", 701) == 1.5 and Types.decode("1e+20", 701) == 1.0e20,
          inspect(Types.decode("1e+20", 701)))
    check("float specials", Enum.map(["NaN", "Infinity", "-Infinity"], &Types.decode(&1, 700)) == [:NaN, :inf, :"-inf"])
    check("numeric is Decimal", Decimal.equal?(Types.decode("-12.50", 1700), Decimal.new("-12.50")))
    check("date", Types.decode("2024-02-29", 1082) == ~D[2024-02-29])
    check("BC date", Types.decode("0044-03-15 BC", 1082) == Date.new!(-43, 3, 15), inspect(Types.decode("0044-03-15 BC", 1082)))
    check("time", Types.decode("13:14:15.25", 1083) == ~T[13:14:15.250000])
    check("timestamp", Types.decode("2024-02-29 13:14:15", 1114) == ~N[2024-02-29 13:14:15.000000])
    check("timestamp OID 1184 (NPS TIMESTAMP)", Types.decode("2024-02-29 13:14:15.25", 1184) == ~N[2024-02-29 13:14:15.250000])
    check("BC timestamp", Types.decode("0001-01-01 00:00:00 BC", 1114) == NaiveDateTime.new!(Date.new!(0, 1, 1), ~T[00:00:00.000000]))
    check("timetz", Types.decode("13:14:15+05:30", 1266) == {~T[13:14:15.000000], 19_800} and
            Types.decode("01:00:00-08", 1266) == {~T[01:00:00.000000], -28_800})
    check("interval", Types.decode("1 year 2 mons 3 days 04:05:06", 1186) ==
            %Interval{months: 14, microseconds: 3 * 86_400_000_000 + 14_706_000_000})
    check("negative interval", Types.decode("-1 day -02:00:00", 1186) ==
            %Interval{months: 0, microseconds: -86_400_000_000 - 7_200_000_000})
    check("bool", Types.decode("true", 16) == true and Types.decode("false", 16) == false)
    check("text and binary unchanged", Types.decode("abc", 1043) == "abc" and Types.decode(<<0, 255>>, 2568) == <<0, 255>>)
    check("NULL is nil", Types.decode(nil, 23) == nil)

    for {v, oid} <- [{"12x", 23}, {"maybe", 16}, {"2024-13-01", 1082}, {"25:00:00", 1083}, {"1.2.3", 1700}, {"x", 701}] do
      r = try do Types.decode(v, oid) rescue e in SmartWire.Error -> e end
      check("a bad #{oid} text #{inspect(v)} is an error, never data", match?(%SmartWire.Error{}, r), inspect(r))
    end

    check("session change: SET, CALL, EXEC, CREATE TEMP, INTO TEMP, ALTER SESSION, unknown",
          Enum.all?(["SET x = 1", "call p()", "EXECUTE p", "create temp table t (a int)",
                     "CREATE GLOBAL TEMPORARY TABLE t (a int)", "select 1 into temp t", "ALTER SESSION SET x",
                     "frobnicate", "SELECT 1; SET x = 2", "E'x'"], &SmartWire.changes_session?/1))
    check("no session change: SELECT, INSERT, CREATE TABLE, quoted SET, comment",
          not Enum.any?(["SELECT 1", "insert into t values (1)", "CREATE TABLE t (a int)",
                         "select 'SET x' from t", "-- SET x\nSELECT 1", "ALTER TABLE t ADD COLUMN b int",
                         "select a into t2 from t"], &SmartWire.changes_session?/1))
  end

  def run do
    Logger.configure(level: :error)
    Application.put_env(:smart_wire, :cancel_drain_ms, 6000)
    unit()
    Agent.start(fn -> nil end, name: :slow_close)

    bad = try do DB.start_link(host: "127.0.0.1", database: "D", user: "u", password: "p", ssl_verfy: "full") rescue e -> e end
    check("an unknown option raises before anything starts", match?(%ArgumentError{}, bad), inspect(bad))

    {port, st} = start(&script/1)
    base = [host: "127.0.0.1", port: port, database: "testdb", user: "u", password: "p", pool_size: 1,
            backoff_min: 50, backoff_max: 200]
    {:ok, pool} = DB.start_link(base)

    {:ok, r} = DB.query(pool, "SELECT typed WHERE id = ?", [7])
    [[i, b8, n, f, d, ts, bo, s, x]] = r.rows
    check("typed values", {i, b8, f, d, ts, bo, s, x} ==
            {7, 9_007_199_254_740_993, 1.5, ~D[2024-02-29], ~N[2024-02-29 13:14:15.250000], true, "héllo", nil} and
            Decimal.equal?(n, Decimal.new("-12.50")), inspect(r.rows))
    check("num_rows", r.num_rows == 1, inspect(r))

    {:ok, tpool} = DB.start_link(base ++ [types: :text])
    {:ok, r} = DB.query(tpool, "SELECT typed WHERE id = ?", [7])
    check("types: :text gives the texts", hd(r.rows) |> Enum.take(3) == ["7", "9007199254740993", "-12.50"], inspect(r.rows))
    GenServer.stop(tpool)

    # Transactions.
    clear(st)
    res = DB.transaction(pool, fn c -> DB.query!(c, "INSERT INTO t VALUES (?)", [1]).num_rows end)
    check("transaction commits", res == {:ok, 1} and seen(st) == ["BEGIN", "INSERT INTO t VALUES ( 1)", "COMMIT"],
          inspect({res, seen(st)}))

    clear(st)
    res = DB.transaction(pool, fn c -> DB.query!(c, "INSERT INTO t VALUES (1)"); DB.rollback(c, :undo) end)
    check("rollback/2 rolls back", res == {:error, :undo} and List.last(seen(st)) == "ROLLBACK", inspect({res, seen(st)}))

    clear(st)
    res = DB.transaction(pool, fn c -> DB.query(c, "SELECT bad"); :ignored end)
    check("a failed statement: ROLLBACK, never COMMIT", res == {:error, :rollback} and "COMMIT" not in seen(st) and
            List.last(seen(st)) == "ROLLBACK", inspect({res, seen(st)}))

    clear(st)
    res = DB.query(pool, "BEGIN")
    check("BEGIN in a query is refused and not sent", match?({:error, %SmartWire.Error{sqlstate: "25000"}}, res) and
            seen(st) == [], inspect({res, seen(st)}))

    res = DB.transaction(pool, fn c -> DB.query(c, "COMMIT") end)
    check("COMMIT in a transaction query is refused", match?({:ok, {:error, %SmartWire.Error{}}}, res) and
            Enum.count(seen(st), &(&1 == "COMMIT")) == 1, inspect({res, seen(st)}))

    clear(st)
    res = DB.query(pool, "E'x'; BEGIN")
    check("a query that leaves a transaction open is rolled back and is an error",
          match?({:error, %SmartWire.Error{sqlstate: "25000"}}, res) and seen(st) == ["E'x'; BEGIN", "ROLLBACK"],
          inspect({res, seen(st)}))
    {:ok, r} = DB.query(pool, "SELECT 1")
    check("then the session is idle and usable", r.rows == [[1]], inspect(r))

    # A changed session is never given to the next borrower.
    l0 = logins(st)
    {:ok, _} = DB.query(pool, "SET x = 1")
    {:ok, r} = DB.query(pool, "SELECT 1")
    check("after SET the next query runs on a new session", logins(st) == l0 + 1 and r.rows == [[1]],
          inspect({l0, logins(st)}))

    l0 = logins(st)
    {:ok, _} = DB.transaction(pool, fn c -> DB.query!(c, "CREATE TEMP TABLE tt (a int)"); DB.query!(c, "SELECT 1") end)
    check("CREATE TEMP in a transaction keeps the session to the end", logins(st) == l0, inspect({l0, logins(st)}))
    {:ok, _} = DB.query(pool, "SELECT 1")
    check("after that transaction the next query runs on a new session", logins(st) == l0 + 1, inspect({l0, logins(st)}))

    l0 = logins(st)
    {:ok, _} = DB.query(pool, "SELECT 1")
    {:ok, _} = DB.query(pool, "SELECT 1")
    check("plain queries keep the session", logins(st) == l0, inspect({l0, logins(st)}))

    # mark_session_dirty/1: the caller knows of a change that the driver cannot see.
    l0 = logins(st)
    clear(st)
    {:ok, _} = DB.transaction(pool, fn c ->
      DB.query!(c, "SELECT 1")
      :ok = DB.mark_session_dirty(c)
      DB.query!(c, "SELECT 1")
    end)
    check("mark_session_dirty/1 in a transaction sends nothing and keeps the session to the end",
          logins(st) == l0 and seen(st) == ["BEGIN", "SELECT 1", "SELECT 1", "COMMIT"], inspect({l0, logins(st), seen(st)}))
    {:ok, _} = DB.query(pool, "SELECT 1")
    check("after that transaction the next query runs on a new session", logins(st) == l0 + 1, inspect({l0, logins(st)}))
    l0 = logins(st)
    :ok = DBConnection.run(pool, fn c -> DB.query!(c, "SELECT 1"); DB.mark_session_dirty(c) end)
    {:ok, _} = DB.query(pool, "SELECT 1")
    check("mark_session_dirty/1 outside a transaction: the next query runs on a new session",
          logins(st) == l0 + 1, inspect({l0, logins(st)}))

    # (#1073) The query timeout of one call, and the notices of a result.
    clear(st)
    t0 = System.monotonic_time(:millisecond)
    r = DB.query(pool, "SELECT qt", [], query_timeout: 1)
    took = System.monotonic_time(:millisecond) - t0
    check("query_timeout: 1 of one call cancels the statement and names the query timeout",
          match?({:error, %SmartWire.Error{}}, r) and elem(r, 1).message =~ "the query timeout expired" and
            "CANCEL" in seen(st) and took < 15_000, inspect({r, seen(st), took}))
    l0 = logins(st)
    r = DB.query(pool, "SELECT 1")
    check("after the query timeout the same session runs the next query, with no limit left over",
          match?({:ok, %{rows: [[1]]}}, r) and logins(st) == l0, inspect({r, l0, logins(st)}))
    clear(st)
    r = DB.query(pool, "SELECT 1", [], query_timeout: -1)
    check("a bad query_timeout is an error and nothing is sent",
          match?({:error, %SmartWire.Error{}}, r) and seen(st) == [], inspect({r, seen(st)}))
    r = DB.query(pool, "SELECT 1", [], query_timeout: nil)
    check("query_timeout: nil is as no option", match?({:ok, %{rows: [[1]]}}, r), inspect(r))
    {:ok, r} = DB.query(pool, "CALL noisy()")
    check("a result carries the notices of its statement", r.notices == ["NOTICE:  first", "NOTICE:  second"], inspect(r))

    {:ok, apool} = DB.start_link(base ++ [after_connect: fn c -> DB.query!(c, "SET x = 1") end])
    Process.sleep(300)
    l0 = logins(st)
    {:ok, _} = DB.query(apool, "SELECT 1")
    {:ok, _} = DB.query(apool, "SELECT 1")
    check("the :after_connect SET keeps the session", logins(st) == l0, inspect({l0, logins(st)}))
    GenServer.stop(apool)

    # Streams.
    clear(st)
    {:ok, batches} = DB.transaction(pool, fn c -> DB.stream(c, "SELECT big", [], max_rows: 2) |> Enum.map(& &1.rows) end)
    check("a stream gives every row, typed", List.flatten(batches) == [1, 2, 3, 4, 5], inspect(batches))
    {:ok, first} = DB.transaction(pool, fn c -> DB.stream(c, "SELECT big") |> Enum.take(1) end)
    check("an early end", match?([%SmartWire.Result{}], first), inspect(first))
    {:ok, r} = DB.query(pool, "SELECT 1")
    check("after the early end the session runs SELECT 1, no cancel", r.rows == [[1]] and "CANCEL" not in seen(st),
          inspect(seen(st)))

    # A caller that exits during a statement.
    clear(st)
    pid = spawn(fn -> DB.query(pool, "SELECT slow") end)
    Process.sleep(400)
    Process.exit(pid, :kill)
    Process.sleep(4000)
    gap = Agent.get(:slow_close, & &1)
    check("the pool cancels the statement of an exited caller", "CANCEL" in seen(st), inspect(seen(st)))
    check("the close comes only after the answer was read (#{inspect(gap)} ms after it)",
          is_integer(gap) and gap < 1500, inspect(gap))
    {:ok, r} = DB.query(pool, "SELECT 1")
    check("then the pool works on a new session", r.rows == [[1]], inspect(r))
  end
end

DBConnection987Test.run()
