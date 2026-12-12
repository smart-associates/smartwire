# Live #1003: valid UTF-8 still reads unchanged after the strict UTF-8 check,
# in a table row (NVARCHAR, NCHAR) and in a text row (no FROM). Creates
# I1003_T in the test database and drops it. Both servers refuse to store
# invalid UTF-8 in NVARCHAR, so the error path is proven offline only.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. elixir test/utf8_strict_1003_live.exs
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

a = "€uro Š ž œ Ÿ"
b = "café ż €"

fails =
  hosts
  |> Enum.with_index(1)
  |> Enum.map(fn {h, i} ->
    {:ok, c} = SmartWire.connect(host: h, database: db, user: user, password: pw)
    SmartWire.execute(c, "DROP TABLE I1003_T IF EXISTS")
    {:ok, _} = SmartWire.execute(c, "CREATE TABLE I1003_T (id int, nv nvarchar(20), nc nchar(16)) DISTRIBUTE ON RANDOM")
    {:ok, _} = SmartWire.query_params(c, "INSERT INTO I1003_T VALUES (1, ?, ?)", [a, a])
    {:ok, _} = SmartWire.query_params(c, "INSERT INTO I1003_T VALUES (2, ?, ?)", [b, b])
    {:ok, t} = SmartWire.query(c, "SELECT nv, nc FROM I1003_T ORDER BY id")
    {:ok, n} = SmartWire.query(c, "SELECT '#{a}'::NVARCHAR(20) AS A, '#{b}'::NVARCHAR(20) AS B")
    SmartWire.execute(c, "DROP TABLE I1003_T IF EXISTS")
    {:ok, left} = SmartWire.query(c, "SELECT COUNT(*) FROM _v_table WHERE tablename = 'I1003_T'")
    SmartWire.close(c)

    want_t = [[a, String.pad_trailing(a, 16)], [b, String.pad_trailing(b, 16)]]
    ok = t.rows == want_t and n.rows == [[a, b]] and left.rows == [["0"]]
    IO.puts("#{if ok, do: "ok  ", else: "FAIL"} host#{i}: table=#{inspect(t.rows)} nofrom=#{inspect(n.rows)} left=#{inspect(left.rows)}")
    if ok, do: 0, else: 1
  end)
  |> Enum.sum()

System.halt(if fails == 0, do: 0, else: 1)
