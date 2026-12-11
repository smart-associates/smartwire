# Live #793: a table with DOUBLE/REAL Infinity, -Infinity and a REAL near its
# maximum reads without error. Creates T793_FLT and drops it.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. elixir test/nonfinite_793_live.exs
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

want = [
  ["1", "1", "1"],
  ["2", "Infinity", "Infinity"],
  ["3", "-Infinity", "-Infinity"],
  ["10", "3.4028e38", "1"]
]

fails =
  hosts
  |> Enum.with_index(1)
  |> Enum.map(fn {h, i} ->
    {:ok, c} = SmartWire.connect(host: h, database: db, user: user, password: pw)
    SmartWire.execute(c, "DROP TABLE T793_FLT IF EXISTS")
    {:ok, _} = SmartWire.execute(c, "CREATE TABLE T793_FLT (id int, r4 real, d8 double precision) DISTRIBUTE ON RANDOM")
    for v <- ["1, 1, 1", "2, 'Infinity', 'Infinity'", "3, '-Infinity', '-Infinity'", "10, '3.4028e38', 1"] do
      {:ok, _} = SmartWire.execute(c, "INSERT INTO T793_FLT VALUES (#{v})")
    end
    res = SmartWire.query(c, "SELECT id, r4, d8 FROM T793_FLT ORDER BY id")
    SmartWire.execute(c, "DROP TABLE T793_FLT IF EXISTS")
    ok = match?({:ok, %{rows: ^want}}, res)
    IO.puts("#{if ok, do: "ok  ", else: "FAIL"} host#{i}: #{inspect(res)}")
    if ok, do: 0, else: 1
  end)
  |> Enum.sum()

System.halt(if fails == 0, do: 0, else: 1)
