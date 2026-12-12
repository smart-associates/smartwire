# Live #523: with local_data_dir set, a good load loads its rows and the
# server's log file lands inside the folder; an unload to a path outside the
# folder is still refused (#44/#48). Variables: SMARTWIRE_TEST_HOSTS,
# SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (required).
# Makes only SW523_T and drops it. Run: elixir test/logfile_523_live.exs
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

hosts = System.fetch_env!("SMARTWIRE_TEST_HOSTS") |> String.split(",", trim: true)
check = fn host, what, ok, detail ->
  IO.puts("#{if ok, do: "ok  ", else: "FAIL"} #{String.slice(host, 0, 6)} #{what}#{if ok, do: "", else: "  [#{inspect(detail)}]"}")
  unless ok, do: Process.put(:failed, true)
end

for host <- hosts do
  base = Path.join(System.tmp_dir!(), "sw523l_#{System.pid()}")
  dir = base <> "/in"
  out = base <> "/out"
  File.mkdir_p!(dir)
  File.mkdir_p!(out)
  File.write!(dir <> "/good.dat", "1\n2\n3\n")

  {:ok, c} =
    SmartWire.connect(host: host, database: LiveTestDb.fetch!(),
      user: System.fetch_env!("SMARTWIRE_TEST_USER"), password: System.fetch_env!("SMARTWIRE_TEST_PASSWORD"),
      timeout: 30_000, local_data_dir: dir)

  _ = SmartWire.query(c, "DROP TABLE SW523_T")
  {:ok, _} = SmartWire.query(c, "CREATE TABLE SW523_T (a int)")

  try do
    r = SmartWire.query(c, "INSERT INTO SW523_T SELECT * FROM EXTERNAL '#{dir}/good.dat' (a int) USING (REMOTESOURCE 'odbc' DELIMITER '|' ENCODING 'internal')")
    check.(host, "load with local_data_dir succeeds", match?({:ok, _}, r), r)
    {:ok, %{rows: rows}} = SmartWire.query(c, "SELECT count(*) FROM SW523_T")
    check.(host, "3 rows loaded", rows == [[3]] or rows == [["3"]], rows)
    logs = Path.wildcard(dir <> "/*.nzlog")
    check.(host, "log file inside the folder", logs != [], File.ls!(dir))

    r = SmartWire.query(c, "CREATE EXTERNAL TABLE '#{out}/x.dat' USING (REMOTESOURCE 'odbc' DELIMITER '|') AS SELECT * FROM SW523_T")
    check.(host, "unload outside is refused", match?({:error, _}, r), r)
    check.(host, "nothing written outside", File.ls!(out) == [], File.ls!(out))
  after
    _ = SmartWire.query(c, "DROP TABLE SW523_T")
    File.rm_rf!(base)
  end
end

if Process.get(:failed), do: System.halt(1), else: IO.puts("ALL #523 LIVE CHECKS PASSED")
