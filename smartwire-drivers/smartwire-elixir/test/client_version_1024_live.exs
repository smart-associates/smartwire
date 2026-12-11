# Live #1024: after SET CLIENT_VERSION = 'Release 12.0.5.0' at login, NPS
# 11.2 gives JSON, JSONB and JSONPATH values with their real type OIDs (2652,
# 2653, 2654), in a text row and in a table row. NPS 7.2 has no JSON type: the
# login and a SELECT must still work there. Creates I1024_J and drops it.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. elixir test/client_version_1024_live.exs
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)

hosts = (System.get_env("SMARTWIRE_TEST_HOSTS") || "") |> String.split(",", trim: true)
user = System.get_env("SMARTWIRE_TEST_USER")
pw = System.get_env("SMARTWIRE_TEST_PASSWORD")
db = System.get_env("SMARTWIRE_TEST_DB")

if hosts == [] or is_nil(user) or is_nil(pw) or is_nil(db) do
  IO.puts("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB")
  System.halt(2)
end

fails =
  hosts
  |> Enum.with_index(1)
  |> Enum.map(fn {h, i} ->
    {:ok, c} = SmartWire.connect(host: h, database: db, user: user, password: pw)
    {:ok, v} = SmartWire.query(c, "SELECT version()")
    [[ver]] = v.rows

    ok =
      if String.contains?(ver, "Release 7.") do
        {:ok, r} = SmartWire.query(c, "SELECT 1 AS ONE")
        IO.puts("host#{i} (NPS 7): login and SELECT work: #{inspect(r.rows)}")
        r.rows == [["1"]]
      else
        {:ok, n} =
          SmartWire.query(c, ~s[SELECT '{"a":1}'::JSON AS J, '{"a":1}'::JSONB AS JB, '$.a'::JSONPATH AS JP])

        SmartWire.execute(c, "DROP TABLE I1024_J IF EXISTS")
        {:ok, _} = SmartWire.execute(c, "CREATE TABLE I1024_J (j JSON) DISTRIBUTE ON RANDOM")
        {:ok, _} = SmartWire.execute(c, ~s<INSERT INTO I1024_J VALUES ('{"b":[1,2]}')>)
        {:ok, t} = SmartWire.query(c, "SELECT j FROM I1024_J")
        SmartWire.execute(c, "DROP TABLE I1024_J IF EXISTS")
        IO.puts("host#{i}: nofrom=#{inspect(n.columns)} #{inspect(n.rows)} table=#{inspect(t.columns)} #{inspect(t.rows)}")

        Enum.map(n.columns, &elem(&1, 1)) == [2652, 2653, 2654] and
          n.rows == [[~s({"a":1}), ~s({"a": 1}), ~s($."a")]] and
          t.columns == [{"J", 2652}] and t.rows == [[~s({"b":[1,2]})]]
      end

    SmartWire.close(c)
    IO.puts("#{if ok, do: "ok  ", else: "FAIL"} host#{i}")
    if ok, do: 0, else: 1
  end)
  |> Enum.sum()

System.halt(if fails == 0, do: 0, else: 1)
