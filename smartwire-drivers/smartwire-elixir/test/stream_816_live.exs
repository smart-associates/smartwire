# Live #816 / #817 on one appliance. It creates T816E_ROWS (and, in the mode
# "big", T816E_BIG with 1,048,576 rows) in the test database and drops them.
# Run "big" only on NPS 11.2. Never closes a client in the middle of a query.
#
#   SMARTWIRE_TEST_HOSTS=host SMARTWIRE_TEST_USER=... SMARTWIRE_TEST_PASSWORD=... \
#   SMARTWIRE_TEST_DB=.. SMARTWIRE_816_MODE=small|big|bigquery \
#     elixir test/stream_816_live.exs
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
[host | _] = env.("SMARTWIRE_TEST_HOSTS") |> String.split(",", trim: true)
db = LiveTestDb.fetch!()
mode = case env.("SMARTWIRE_816_MODE") do "" -> "small"; m -> m end

conn = fn extra ->
  {:ok, c} = SmartWire.connect([host: host, database: db, user: env.("SMARTWIRE_TEST_USER"),
                                password: env.("SMARTWIRE_TEST_PASSWORD")] ++ extra)
  c
end

check = fn name, ok?, detail ->
  IO.puts("#{if ok?, do: "ok  ", else: "FAIL"} #{name} #{if ok?, do: "", else: inspect(detail)}")
  unless ok?, do: System.halt(1)
end

hwm = fn ->
  File.read!("/proc/self/status") |> String.split("\n") |> Enum.find(&String.starts_with?(&1, "VmHWM")) |> String.trim()
end

raised = fn f -> try do f.(); :no_raise rescue e -> e end end

# Double a one-column table to 2^k rows (no cross join).
fill = fn c, t, k ->
  SmartWire.query(c, "DROP TABLE #{t} IF EXISTS")
  {:ok, _} = SmartWire.query(c, "CREATE TABLE #{t} (ID INTEGER) DISTRIBUTE ON RANDOM")
  {:ok, _} = SmartWire.query(c, "INSERT INTO #{t} VALUES (1)")
  for i <- 0..(k - 1)//1, do: {:ok, _} = SmartWire.query(c, "INSERT INTO #{t} SELECT ID + #{Integer.pow(2, i)} FROM #{t}")
end

case mode do
  "small" ->
    c = conn.([])
    fill.(c, "T816E_ROWS", 11)
    n = 2048
    ids = SmartWire.stream(c, "SELECT ID FROM T816E_ROWS ORDER BY ID", batch_size: 100) |> Enum.map(fn [v] -> to_string(v) end)
    check.("full stream 2048 rows in order", ids == Enum.map(1..n, &to_string/1), Enum.take(ids, 3))
    check.("take 10 then next query", length(Enum.take(SmartWire.stream(c, "SELECT ID FROM T816E_ROWS", batch_size: 5), 10)) == 10 and
             (match?({:ok, %{rows: [[x]]}} when x in [2048, "2048"], SmartWire.query(c, "SELECT COUNT(*)::INTEGER FROM T816E_ROWS"))),
           SmartWire.query(c, "SELECT COUNT(*)::INTEGER FROM T816E_ROWS"))
    {:ok, _} = SmartWire.query(c, "BEGIN")
    {:ok, _} = SmartWire.query(c, "INSERT INTO T816E_ROWS VALUES (99999)")
    SmartWire.stream(c, "SELECT ID FROM T816E_ROWS", batch_size: 5) |> Enum.take(3)
    check.("early end in a transaction keeps it open", SmartWire.transaction_status(c) == :active, SmartWire.transaction_status(c))
    {:ok, _} = SmartWire.query(c, "ROLLBACK")
    check.("rollback after the early end worked", (match?({:ok, %{rows: [[x]]}} when x in [2048, "2048"], SmartWire.query(c, "SELECT COUNT(*)::INTEGER FROM T816E_ROWS"))), nil)
    e = raised.(fn -> SmartWire.stream(c, "SELECT 1/(ID - 1000) FROM T816E_ROWS") |> Enum.to_list() end)
    check.("division by zero mid-stream gives 22012, text unchanged",
           match?(%{__struct__: SmartWire.Error, sqlstate: "22012"}, e) and String.starts_with?(e.message, "ERROR:"), e)
    e2 = raised.(fn -> SmartWire.query!(c, "SELECT * FROM T816E_NO_SUCH") end)
    IO.puts("     missing table: sqlstate=#{inspect(e2.sqlstate)} message=#{inspect(e2.message)}")
    busy = SmartWire.stream(c, "SELECT ID FROM T816E_ROWS", batch_size: 10)
           |> Enum.reduce(nil, fn _, acc -> acc || SmartWire.query(c, "SELECT 1") end)
    check.("busy during a stream", match?({:error, "busy:" <> _}, busy), busy)
    slow = conn.(timeout: 1_000)
    k = SmartWire.stream(slow, "SELECT ID FROM T816E_ROWS", batch_size: 1000) |> Enum.map(fn _ -> :ok end)
        |> length()
    k2 = SmartWire.stream(slow, "SELECT ID FROM T816E_ROWS WHERE ID <= 3", batch_size: 1) |> Enum.map(fn _ -> Process.sleep(1_500) end) |> length()
    check.("slow caller (1.5 s per row, timeout 1 s) reads all", k == 2048 and k2 == 3, {k, k2})
    SmartWire.close(slow)
    c2 = conn.([])
    r = raised.(fn -> SmartWire.stream(c2, "SELECT ID FROM T816E_ROWS", batch_size: 10) |> Enum.each(fn _ -> SmartWire.close(c2) end) end)
    check.("close during a stream: error, never an end", match?(%{__struct__: SmartWire.Error, message: "the connection was closed before the end of the stream"}, r), r)
    me = self()
    p = spawn(fn ->
      cx = conn.([])
      SmartWire.stream(cx, "SELECT ID FROM T816E_ROWS", batch_size: 10) |> Enum.each(fn _ -> send(me, :go); Process.sleep(:infinity) end)
    end)
    receive do :go -> :ok after 30_000 -> check.("owner exit: stream started", false, nil) end
    Process.exit(p, :kill)
    Process.sleep(2_000)
    c3 = conn.([])
    check.("after the exit of a streaming owner, a new session works", match?({:ok, %{rows: [[x]]}} when x in [1, "1"], SmartWire.query(c3, "SELECT 1")), nil)
    SmartWire.close(c3)
    {:ok, _} = SmartWire.query(c, "DROP TABLE T816E_ROWS")
    SmartWire.close(c)
    IO.puts("LIVE SMALL PASSED")

  "fill" ->
    c = conn.([])
    fill.(c, "T816E_BIG", 20)
    {:ok, %{rows: [[n]]}} = SmartWire.query(c, "SELECT COUNT(*)::INTEGER FROM T816E_BIG")
    IO.puts("T816E_BIG rows: #{n}")
    SmartWire.close(c)

  "big" ->
    c = conn.(timeout: 120_000)
    IO.puts("before: #{hwm.()}")
    n = SmartWire.stream(c, "SELECT ID FROM T816E_BIG") |> Enum.reduce(0, fn _, a -> a + 1 end)
    IO.puts("stream rows=#{n} #{hwm.()}")
    SmartWire.close(c)

  "bigquery" ->
    c = conn.(timeout: 120_000)
    IO.puts("before: #{hwm.()}")
    {:ok, r} = SmartWire.query(c, "SELECT ID FROM T816E_BIG")
    IO.puts("query rows=#{length(r.rows)} #{hwm.()}")
    SmartWire.close(c)

  "drop" ->
    c = conn.([])
    {:ok, _} = SmartWire.query(c, "DROP TABLE T816E_BIG")
    SmartWire.close(c)
    IO.puts("dropped")
end
