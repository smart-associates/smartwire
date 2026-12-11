# Live #1063 (contract 9.11): JSON and JSONB values on a real appliance.
# NPS sends a JSON value as LATIN9 when each character fits LATIN9, and as
# UTF-8 when one does not. With json_encoding auto (the default) the driver
# reads both and never gives SQLSTATE 22021. A server with no JSON type
# (NPS 7.2) runs the NVARCHAR check only.
# Creates I1063_J and I1063_B in the test database and drops them.
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... elixir test/json_1063_live.exs
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("../lib/smart_wire.ex", __DIR__)

env = fn k -> System.get_env(k) || "" end
hosts = env.("SMARTWIRE_TEST_HOSTS") |> String.split(",", trim: true)
db = env.("SMARTWIRE_TEST_DB")

if hosts == [] or db == "" or env.("SMARTWIRE_TEST_USER") == "" or env.("SMARTWIRE_TEST_PASSWORD") == "" do
  IO.puts("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB")
  System.halt(2)
end

Logger.configure(level: :error)
bad = :counters.new(1, [])

check = fn name, ok?, detail ->
  IO.puts("#{if ok?, do: "ok  ", else: "FAIL"} #{name}#{if ok?, do: "", else: " " <> inspect(detail)}")
  unless ok?, do: :counters.add(bad, 1, 1)
end

l9 = ~s({"a": "café"})
wide = ~s({"a": "żółw"})

for {host, i} <- Enum.with_index(hosts, 1) do
  base = [host: host, database: db, user: env.("SMARTWIRE_TEST_USER"), password: env.("SMARTWIRE_TEST_PASSWORD")]
  {:ok, c} = SmartWire.connect(base)
  SmartWire.query(c, "DROP TABLE I1063_J IF EXISTS")
  SmartWire.query(c, "DROP TABLE I1063_B IF EXISTS")
  norm = fn v -> v && String.replace(v, " ", "") end

  # One JSON column for each table: two of them pass the record size limit.
  case SmartWire.query(c, "CREATE TABLE I1063_J (ID INTEGER, V JSON) DISTRIBUTE ON RANDOM") do
    {:ok, _} ->
      {:ok, _} = SmartWire.query(c, "CREATE TABLE I1063_B (ID INTEGER, V JSONB) DISTRIBUTE ON RANDOM")
      want = [["1", norm.(l9)], ["2", norm.(wide)]]

      read = fn conn, sql ->
        case SmartWire.query(conn, sql) do
          {:ok, r} -> Enum.map(r.rows, fn [id, v] -> [id, norm.(v)] end)
          other -> other
        end
      end

      for {t, type} <- [{"I1063_J", "JSON"}, {"I1063_B", "JSONB"}] do
        {:ok, _} = SmartWire.query_params(c, "INSERT INTO #{t} VALUES (1, ?)", [l9])
        {:ok, _} = SmartWire.query_params(c, "INSERT INTO #{t} VALUES (2, ?)", [wide])
        table_sql = "SELECT ID, V FROM #{t} ORDER BY ID"
        got = read.(c, table_sql)
        check.("host#{i}: auto reads #{type} of a table, a LATIN9 value and a UTF-8 value", got == want, got)
        got = read.(c, "SELECT 1, '#{l9}'::#{type} UNION ALL SELECT 2, '#{wide}'::#{type} ORDER BY 1")
        check.("host#{i}: auto reads #{type} literals", got == want, got)
        got = try do Enum.map(SmartWire.stream(c, table_sql), fn [id, v] -> [id, norm.(v)] end) rescue e -> e end
        check.("host#{i}: auto reads the same #{type} values in a stream", got == want, got)
      end

      {:ok, u} = SmartWire.connect(base ++ [json_encoding: "utf8"])
      r = SmartWire.query(u, "SELECT V FROM I1063_J WHERE ID = 1")
      check.("host#{i}: json_encoding utf8 gives SQLSTATE 22021 for the LATIN9 bytes of the server, or the value",
             (match?({:error, _}, r) and elem(r, 1) =~ "22021") or match?({:ok, _}, r), r)
      IO.puts("  json_encoding utf8, a LATIN9 value: #{if match?({:error, _}, r), do: "SQLSTATE 22021 (the server sent LATIN9 bytes)", else: "the server sent UTF-8"}")
      {:ok, r2} = SmartWire.query(u, "SELECT ID FROM I1063_J WHERE ID = 2")
      check.("host#{i}: after the decode error the connection is in step", r2.rows == [["2"]], r2.rows)
      {:ok, l} = SmartWire.connect(base ++ [json_encoding: "latin9"])
      check.("host#{i}: json_encoding latin9 reads the LATIN9 value", read.(l, "SELECT ID, V FROM I1063_J WHERE ID = 1") == [hd(want)], nil)
      SmartWire.close(l)
      SmartWire.close(u)
      {:ok, _} = SmartWire.query(c, "DROP TABLE I1063_J")
      {:ok, _} = SmartWire.query(c, "DROP TABLE I1063_B")

    {:error, m} ->
      # Only "no such type" means a server with no JSON type. Any other error fails the test.
      check.("host#{i}: this server has no JSON type; the JSON checks do not run", m =~ "error reading type", m)
      {:ok, r} = SmartWire.query(c, "SELECT '#{wide}'::NVARCHAR(40)")
      check.("host#{i}: NVARCHAR reads as UTF-8", r.rows == [[wide]], r.rows)
  end

  {:ok, left} = SmartWire.query(c, "SELECT COUNT(*) FROM _v_table WHERE tablename IN ('I1063_J', 'I1063_B')")
  check.("host#{i}: the test tables are dropped", left.rows == [["0"]], left.rows)
  SmartWire.close(c)
end

if :counters.get(bad, 1) == 0, do: IO.puts("LIVE #1063 OK"), else: System.halt(1)
