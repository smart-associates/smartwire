# Live E2E against both appliance generations. Run: elixir test/live_e2e.exs
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__) |> then(fn _ -> :ok end)
Code.require_file("../lib/smart_wire.ex", __DIR__)

defmodule LiveE2E do
  def run(host) do
    {:ok, c} = SmartWire.connect(host: host, database: "DEVELOPMENT",
                               user: "admin", password: "password")
    _ = SmartWire.execute(c, "DROP TABLE elixir_e2e_t") # may not exist; drained

    {:ok, _} = SmartWire.execute(c,
      "CREATE TABLE elixir_e2e_t (i1 byteint, i8 bigint, f8 double precision, " <>
      "num numeric(12,3), big numeric(30,5), b bool, d date, t time, ts timestamp, " <>
      "ch char(6), vc varchar(20), nvc nvarchar(20), nul int)")
    {:ok, 1} = SmartWire.execute(c,
      "INSERT INTO elixir_e2e_t VALUES (7, 9000000000, 2.25, 1234.567, " <>
      "1234567890123456789.98765, true, '2026-07-22', '13:45:06', " <>
      "'2026-07-22 13:45:06.5', 'ab', 'café €', '数据 €', NULL)")

    {:ok, res} = SmartWire.query(c, "SELECT * FROM elixir_e2e_t")
    [row] = res.rows
    want = ["7", "9000000000", "2.25", "1234.567", "1234567890123456789.98765",
            "true", "2026-07-22", "13:45:06", "2026-07-22 13:45:06.5",
            "ab    ", "café €", "数据 €"]
    Enum.zip(want, row)
    |> Enum.with_index(1)
    |> Enum.each(fn {{w, g}, i} ->
      if g != w, do: raise("col#{i}: want [#{w}] got [#{inspect(g)}]")
    end)
    if Enum.at(row, 12) != nil, do: raise("col13 expected NULL")

    # injection-safe params
    {:ok, p} = SmartWire.query_params(c, "SELECT ?::varchar(40) AS a, ?::int AS b",
                                    ["o'brien; DROP TABLE x--", 2026])
    [[a, b]] = p.rows
    if a != "o'brien; DROP TABLE x--", do: raise("param str: #{a}")
    if b != "2026", do: raise("param int")

    # external tables round-trip
    f = "/tmp/elixir_exttab_#{String.replace(host, ".", "_")}.dat"
    File.rm(f)
    {:ok, _} = SmartWire.execute(c,
      "CREATE EXTERNAL TABLE '#{f}' USING (REMOTESOURCE 'odbc' DELIMITER '|' " <>
      "ENCODING 'internal') AS SELECT i8, nvc FROM elixir_e2e_t")
    _ = SmartWire.execute(c, "DROP TABLE elixir_e2e_dst")
    {:ok, _} = SmartWire.execute(c, "CREATE TABLE elixir_e2e_dst (i8 bigint, nvc nvarchar(20))")
    {:ok, _} = SmartWire.execute(c,
      "INSERT INTO elixir_e2e_dst SELECT * FROM EXTERNAL '#{f}' " <>
      "(i8 bigint, nvc nvarchar(20)) USING (REMOTESOURCE 'odbc' DELIMITER '|' ENCODING 'internal')")
    {:ok, back} = SmartWire.query(c, "SELECT i8, nvc FROM elixir_e2e_dst")
    [["9000000000", "数据 €"]] = back.rows
    File.rm(f)

    {:ok, _} = SmartWire.execute(c, "DROP TABLE elixir_e2e_t")
    {:ok, _} = SmartWire.execute(c, "DROP TABLE elixir_e2e_dst")
    SmartWire.close(c)
  end
end

# Hosts come from the environment so no lab address is committed.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" elixir test/live_e2e.exs
hosts =
  case System.get_env("SMARTWIRE_TEST_HOSTS") do
    nil -> []
    "" -> []
    s -> String.split(s, ",")
  end

if hosts == [] do
  IO.puts("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances")
  System.halt(2)
end

fail =
  Enum.reduce(hosts, false, fn host, fail ->
    try do
      LiveE2E.run(host)
      IO.puts("[#{host}] [OK]")
      fail
    rescue
      e ->
        IO.puts("[#{host}] [FAIL] #{Exception.message(e)}")
        true
    end
  end)
System.halt(if fail, do: 1, else: 0)
