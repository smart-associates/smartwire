# Live: issue #292 and #257. A failed local-file load keeps the session; the
# connection has the keepalive timers.
#
# Variables: SMARTWIRE_TEST_HOSTS (comma-separated host names; required),
# SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB
# (required), SMARTWIRE_TEST_292_CASES (default "missing,refused,tx"; NPS 7.2
# must run "missing" only, see issue #292). The test makes only SW292_EX_T and
# drops it. Run: elixir test/extab_error_292_live.exs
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

defmodule Live292 do
  @t "SW292_EX_T"

  def check(host, what, ok, detail \\ "") do
    IO.puts("#{if ok, do: "ok  ", else: "FAIL"} #{String.slice(host, 0, 6)} #{what}#{if ok, do: "", else: "  [#{detail}]"}")
    unless ok, do: Process.put(:failed, true)
  end

  def conn(host, extra \\ []) do
    {:ok, c} =
      SmartWire.connect(
        [host: host, database: LiveTestDb.fetch!(),
         user: System.fetch_env!("SMARTWIRE_TEST_USER"),
         password: System.fetch_env!("SMARTWIRE_TEST_PASSWORD"), timeout: 30_000] ++ extra
      )
    c
  end

  def load_sql(path),
    do: "INSERT INTO #{@t} SELECT * FROM EXTERNAL '#{path}' (a int) USING (REMOTESOURCE 'odbc' DELIMITER '|' ENCODING 'internal')"

  def run(host, cases) do
    c = conn(host)
    _ = SmartWire.query(c, "DROP TABLE #{@t}")
    {:ok, _} = SmartWire.query(c, "CREATE TABLE #{@t} (a int)")

    try do
      {:ok, [{:raw, 6, 4, <<idle::native-32>>}]} = :inet.getopts(c.sock, [{:raw, 6, 4, 4}])
      check(host, "keepalive idle is 60 on the live socket", idle == 60, idle)

      if "missing" in cases do
        missing = "/tmp/sw292_ex_missing_#{System.pid()}.dat"
        {:error, e} = SmartWire.query(c, load_sql(missing))
        IO.puts("     error: #{e}")
        check(host, "missing file: local reason in the error", e =~ "no such file or directory" and e =~ missing, e)
        check(host, "missing file: server text in the error", e =~ "Transaction rolled back by client" or e =~ "rolled back", e)
        check(host, "missing file: same session runs the next query",
          match?({:ok, %{rows: [["1"]]}}, SmartWire.query(c, "SELECT 1")))
        {:error, plain} = SmartWire.query(c, "SELECT * FROM SW292_EX_NO_SUCH_TABLE")
        check(host, "old reason cleared", not (plain =~ "external table load failed"), plain)
      end

      if "refused" in cases do
        dir = Path.join(System.tmp_dir!(), "sw292_ex_dir_#{System.pid()}")
        File.mkdir_p!(dir)
        File.write!("/tmp/sw292_ex_outside_#{System.pid()}.dat", "1\n")
        c2 = conn(host, local_data_dir: dir)
        {:error, e} = SmartWire.query(c2, load_sql("/tmp/sw292_ex_outside_#{System.pid()}.dat"))
        check(host, "refused path: error", e =~ "external table load failed", e)
        check(host, "refused path: session runs the next query", match?({:ok, _}, SmartWire.query(c2, "SELECT 1")))
        SmartWire.close(c2)
        File.rm_rf!(dir)
        File.rm("/tmp/sw292_ex_outside_#{System.pid()}.dat")
      end

      if "tx" in cases do
        {:ok, _} = SmartWire.query(c, "BEGIN")
        {:error, _} = SmartWire.query(c, load_sql("/tmp/sw292_ex_missing_tx_#{System.pid()}.dat"))
        st = SmartWire.transaction_status(c)
        check(host, "load failed in BEGIN: state is not :active", st in [:failed, :idle], st)
        {_, _} = SmartWire.query(c, "ROLLBACK")
        check(host, "after ROLLBACK the session runs", match?({:ok, _}, SmartWire.query(c, "SELECT 1")))
        check(host, "after ROLLBACK state is :idle", SmartWire.transaction_status(c) == :idle, SmartWire.transaction_status(c))
      end
    after
      _ = SmartWire.query(c, "ROLLBACK")
      _ = SmartWire.query(c, "DROP TABLE #{@t}")
      SmartWire.close(c)
    end
  end
end

hosts = String.split(System.get_env("SMARTWIRE_TEST_HOSTS", ""), ",", trim: true)
if hosts == [], do: (IO.puts("SMARTWIRE_TEST_HOSTS is not set"); System.halt(2))
cases = System.get_env("SMARTWIRE_TEST_292_CASES", "missing,refused,tx") |> String.split(",") |> Enum.map(&String.trim/1)
for h <- hosts, do: Live292.run(h, cases)
if Process.get(:failed), do: System.halt(1), else: IO.puts("[OK] extab_error_292_live")
