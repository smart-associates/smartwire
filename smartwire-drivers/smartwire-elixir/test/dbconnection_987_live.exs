# Live #987: the DBConnection layer on NPS 11.2 and 7.2. Pool, typed values
# with parameters, commit, rollback, a failed statement, a stream in
# batches, a SET that closes the session, and the :after_connect setup.
# Also mark_session_dirty/1, a session setting of the pool (#1073) and the
# notices of a result. SMARTWIRE_TEST_SECURITY_LEVEL=3 runs the pool over TLS.
# Creates I987_T in the test database and drops it. No cancel test here.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. [SMARTWIRE_TEST_SECURITY_LEVEL=3] elixir test/dbconnection_987_live.exs
Mix.install([{:db_connection, "~> 2.7"}, {:decimal, ">= 3.2.1 and < 4.0.0"}], consolidate_protocols: false)
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("../lib/smart_wire.ex", __DIR__)
Code.require_file("../lib/smart_wire/types.ex", __DIR__)
Code.require_file("../lib/smart_wire/db_connection.ex", __DIR__)

hosts = (System.get_env("SMARTWIRE_TEST_HOSTS") || "") |> String.split(",", trim: true)
user = System.get_env("SMARTWIRE_TEST_USER")
pw = System.get_env("SMARTWIRE_TEST_PASSWORD")
db = System.get_env("SMARTWIRE_TEST_DB")

if hosts == [] or is_nil(user) or is_nil(pw) or is_nil(db) do
  IO.puts("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB")
  System.halt(2)
end

Logger.configure(level: :error)
level = String.to_integer(System.get_env("SMARTWIRE_TEST_SECURITY_LEVEL") || "0")
alias SmartWire.DB

fails =
  hosts
  |> Enum.with_index(1)
  |> Enum.map(fn {h, i} ->
    opts = [host: h, database: db, user: user, password: pw, pool_size: 1, security_level: level]
    IO.puts("host#{i}: security_level #{level}")
    {:ok, pool} = DB.start_link(opts)
    bad = :counters.new(1, [])

    check = fn name, ok?, detail ->
      IO.puts("#{if ok?, do: "ok  ", else: "FAIL"} host#{i} #{name}#{if ok?, do: "", else: " " <> inspect(detail)}")
      unless ok?, do: :counters.add(bad, 1, 1)
    end

    DB.query(pool, "DROP TABLE I987_T IF EXISTS")
    {:ok, _} = DB.query(pool, "CREATE TABLE I987_T (id int, n numeric(10,2), d date, ts timestamp, b boolean, nv nvarchar(10)) DISTRIBUTE ON RANDOM")

    row = [1, Decimal.new("12.50"), ~D[2024-02-29], ~N[2024-02-29 13:14:15.250000], true, "café ż"]
    {:ok, n} = DB.transaction(pool, fn c -> DB.query!(c, "INSERT INTO I987_T VALUES (?, ?, ?, ?, ?, ?)", row).num_rows end)
    {:ok, r} = DB.query(pool, "SELECT id, n, d, ts, b, nv FROM I987_T")
    [[id, num, d, ts, b, nv]] = r.rows
    check.("commit and typed round trip", n == 1 and id == 1 and Decimal.equal?(num, Decimal.new("12.50")) and
             d == ~D[2024-02-29] and ts == ~N[2024-02-29 13:14:15.250000] and b == true and nv == "café ż", r.rows)

    res = DB.transaction(pool, fn c -> DB.query!(c, "INSERT INTO I987_T (id) VALUES (2)"); DB.rollback(c, :undo) end)
    {:ok, r} = DB.query(pool, "SELECT COUNT(*) FROM I987_T")
    check.("rollback leaves no row", res == {:error, :undo} and r.rows == [[1]], {res, r.rows})

    res = DB.transaction(pool, fn c -> DB.query(c, "INSERT INTO I987_T (id) VALUES (3)"); DB.query(c, "SELECT 1/0"); :x end)
    {:ok, r} = DB.query(pool, "SELECT COUNT(*) FROM I987_T")
    check.("a failed statement rolls the transaction back", res == {:error, :rollback} and r.rows == [[1]], {res, r.rows})

    {:ok, _} = DB.query(pool, "INSERT INTO I987_T (id) SELECT id + 10 FROM I987_T")
    {:ok, _} = DB.query(pool, "INSERT INTO I987_T (id) SELECT id + 20 FROM I987_T")
    {:ok, batches} = DB.transaction(pool, fn c -> DB.stream(c, "SELECT id FROM I987_T ORDER BY id", [], max_rows: 2) |> Enum.map(& &1.rows) end)
    check.("stream in batches", List.flatten(batches) == [1, 11, 21, 31] and length(batches) >= 2, batches)
    {:ok, first} = DB.transaction(pool, fn c -> DB.stream(c, "SELECT id FROM I987_T ORDER BY id", [], max_rows: 1) |> Enum.take(1) end)
    {:ok, r} = DB.query(pool, "SELECT 1")
    check.("early end of a stream, then a query", match?([%{rows: [[1]]}], first) and r.rows == [[1]], {first, r.rows})

    {:ok, s1} = DB.query(pool, "SELECT CURRENT_SID")
    {:ok, _} = DB.query(pool, "SET TIME ZONE 'Europe/Warsaw'")
    {:ok, s2} = DB.query(pool, "SELECT CURRENT_SID")
    check.("SET closes the session: the next query has a new session", s1.rows != s2.rows, {s1.rows, s2.rows})

    {:ok, d1} = DB.query(pool, "SELECT CURRENT_SID")
    {:ok, d2} = DB.transaction(pool, fn c -> DB.mark_session_dirty(c); DB.query!(c, "SELECT CURRENT_SID") end)
    {:ok, d3} = DB.query(pool, "SELECT CURRENT_SID")
    check.("mark_session_dirty/1: the session stays to the end of the transaction, then the pool opens a new one",
           d1.rows == d2.rows and d3.rows != d1.rows, {d1.rows, d2.rows, d3.rows})

    res = DB.query(pool, "BEGIN")
    check.("BEGIN in a query is refused", match?({:error, %{__struct__: SmartWire.Error, sqlstate: "25000"}}, res), res)

    DB.query(pool, "DROP TABLE I987_T IF EXISTS")
    {:ok, left} = DB.query(pool, "SELECT COUNT(*) FROM _v_table WHERE tablename = 'I987_T'")
    check.("I987_T is dropped", left.rows == [[0]], left.rows)
    GenServer.stop(pool)

    {:ok, apool} = DB.start_link(opts ++ [after_connect: fn c -> DB.query!(c, "SET TIME ZONE 'Europe/Warsaw'") end])
    {:ok, a1} = DB.query(apool, "SELECT CURRENT_SID")
    {:ok, a2} = DB.query(apool, "SELECT CURRENT_SID")
    check.("the :after_connect SET keeps the session", a1.rows == a2.rows, {a1.rows, a2.rows})
    GenServer.stop(apool)

    # (#1073) A session setting of the pool: every session of the pool has it.
    {:ok, spool} = DB.start_link(opts ++ [pool_size: 2, session: %{time_zone: "Asia/Tokyo"}])
    zones = for _ <- 1..4, do: (case DB.query(spool, "SHOW TIME ZONE") do {:ok, r} -> r.notices; e -> e end)
    check.("the session setting time_zone reaches the sessions of the pool, and SHOW gives it as a notice",
           Enum.all?(zones, fn n -> is_list(n) and Enum.any?(n, &(&1 =~ "Asia/Tokyo")) end), zones)
    GenServer.stop(spool)
    :counters.get(bad, 1)
  end)
  |> Enum.sum()

System.halt(if fails == 0, do: 0, else: 1)
