# Live #668: no-FROM BOOLEAN and VARBINARY equal the table path. Creates
# SW668_EX_T and drops it.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. elixir test/text_row_types_668_live.exs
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

hosts = (System.get_env("SMARTWIRE_TEST_HOSTS") || "") |> String.split(",", trim: true)
user = System.get_env("SMARTWIRE_TEST_USER")
pw = System.get_env("SMARTWIRE_TEST_PASSWORD")
db = LiveTestDb.fetch!()

if hosts == [] or is_nil(user) or is_nil(pw) do
  IO.puts("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD")
  System.halt(2)
end

fails =
  hosts
  |> Enum.with_index(1)
  |> Enum.map(fn {h, i} ->
    {:ok, c} = SmartWire.connect(host: h, database: db, user: user, password: pw)
    SmartWire.execute(c, "DROP TABLE SW668_EX_T IF EXISTS")
    {:ok, _} = SmartWire.execute(c, "CREATE TABLE SW668_EX_T (b boolean, vb varbinary(8)) DISTRIBUTE ON RANDOM")
    {:ok, _} = SmartWire.execute(c, "INSERT INTO SW668_EX_T VALUES (true, hex_to_binary('00ff')::varbinary(8))")
    {:ok, t} = SmartWire.query(c, "SELECT b, vb FROM SW668_EX_T")
    {:ok, n} = SmartWire.query(c, "SELECT true, hex_to_binary('00ff')::varbinary(8)")
    SmartWire.execute(c, "DROP TABLE SW668_EX_T IF EXISTS")
    ok = t.rows == n.rows and n.rows == [["true", <<0, 255>>]]
    IO.puts("#{if ok, do: "ok  ", else: "FAIL"} host#{i}: table=#{inspect(t.rows)} nofrom=#{inspect(n.rows)}")
    if ok, do: 0, else: 1
  end)
  |> Enum.sum()

System.halt(if fails == 0, do: 0, else: 1)
