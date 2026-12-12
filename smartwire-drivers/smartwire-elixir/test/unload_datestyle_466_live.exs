# Live: #488 SET DATESTYLE is refused and a date stays readable; #466 two
# unloads (a relative and an absolute name) give the rows once; #450
# tcp_keepalive "no" connects.
#
# Variables: SMARTWIRE_TEST_HOSTS (comma-separated host names; required),
# SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB
# (required). The test makes only SW466_EX and drops it.
# Run: elixir test/unload_datestyle_466_live.exs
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

defmodule Live466 do
  @t "SW466_EX"

  def check(i, what, ok, detail \\ "") do
    IO.puts("#{if ok, do: "ok  ", else: "FAIL"} host#{i} #{what}  #{detail}")
    unless ok, do: Process.put(:failed, true)
  end

  def run(i, host) do
    dir = Path.join(System.tmp_dir!(), "sw466ex_#{System.pid()}_#{i}")
    File.mkdir_p!(dir)

    {:ok, c} =
      SmartWire.connect(
        host: host, database: LiveTestDb.fetch!(),
        user: System.fetch_env!("SMARTWIRE_TEST_USER"),
        password: System.fetch_env!("SMARTWIRE_TEST_PASSWORD"), timeout: 30_000,
        local_data_dir: dir, tcp_keepalive: "no")

    r = SmartWire.query(c, "SET DATESTYLE TO 'GERMAN'")
    check(i, "SET DATESTYLE refused", match?({:error, m} when is_binary(m), r) and elem(r, 1) =~ "DATESTYLE")
    {:ok, res} = SmartWire.query(c, "SELECT DATE '2024-03-04'")
    check(i, "date after the refusal", inspect(res.rows) =~ "2024", inspect(res.rows))
    _ = SmartWire.query(c, "DROP TABLE #{@t}")
    {:ok, _} = SmartWire.query(c, "CREATE TABLE #{@t} (i int, v varchar(20))")

    try do
      for row <- ["1,'a'", "2,NULL", "3,'c,d'"], do: {:ok, _} = SmartWire.query(c, "INSERT INTO #{@t} VALUES (#{row})")

      for name <- ["rel.txt", Path.join(dir, "abs.txt")] do
        for _ <- 1..2 do
          {:ok, _} = SmartWire.query(c, "CREATE EXTERNAL TABLE '#{name}' USING (REMOTESOURCE 'odbc' DELIMITER '|' NULLVALUE 'NULL') AS SELECT * FROM #{@t}")
        end

        n = case File.read(Path.join(dir, Path.basename(name))) do
          {:ok, b} -> length(String.split(b, "\n", trim: true))
          _ -> -1
        end

        check(i, "two unloads to #{Path.basename(name)} give 3 lines", n == 3, "lines=#{n}")
      end
    after
      SmartWire.query(c, "DROP TABLE #{@t}")
      File.rm_rf!(dir)
    end
  end
end

case System.get_env("SMARTWIRE_TEST_HOSTS", "") |> String.split(",", trim: true) do
  [] -> IO.puts("SKIP: SMARTWIRE_TEST_HOSTS is not set"); System.halt(2)
  hosts -> hosts |> Enum.with_index(1) |> Enum.each(fn {h, i} -> Live466.run(i, h) end)
end

if Process.get(:failed), do: System.halt(1)
