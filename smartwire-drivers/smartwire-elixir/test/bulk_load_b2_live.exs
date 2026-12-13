# Live: batch B2, the bulk load (CATALOG-AND-LOAD.md section 7.4) against a
# real NPS appliance. Not part of the offline CI step. Test objects are named
# ICX_ELIXIR_B2_* and dropped at the end; the script checks that none stays.
#   1. load_rows: 3 rows of every kind into a new table, read back.
#   2. load_rows into an existing table with VARCHAR and NVARCHAR columns:
#      NULL, the empty string, a backslash, the delimiter, CR, LF, CR LF, the
#      text of the NULL marker, the text NULL and LATIN9 / UTF-8 characters
#      load back exactly.
#   3. load_csv of a file with a header into a new table.
#   4. One bad row fails the load with max_errors 0 (the connection stays
#      usable) and is counted with max_errors 1; the bad row names its line.
#   5. Rollback: a load in a caller transaction and ROLLBACK leaves nothing;
#      a failed load into a new table under autocommit leaves no table.
#   6. A plain lower-case table name with ß loads into the upper-case table.
# Tiny loads only (NPS 7.2 restarts when a client closes mid-query).
#
#   SMARTWIRE_TEST_HOSTS="hostA" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... \
#     elixir test/bulk_load_b2_live.exs
Code.require_file("../lib/smart_wire.ex", __DIR__)

defmodule B2Live do
  alias SmartWire.{LoadError, LoadResult}

  @tables ~w(ICX_ELIXIR_B2_KINDS ICX_ELIXIR_B2_TEXT ICX_ELIXIR_B2_CSV ICX_ELIXIR_B2_BAD ICX_ELIXIR_B2_RB ICX_ELIXIR_B2_FAILNEW ICX_ELIXIR_B2_STRAßE)

  def check(label, what, ok?, detail \\ "") do
    IO.puts("#{if ok?, do: "ok  ", else: "FAIL"} #{label} #{what} #{if ok?, do: "", else: detail}")
    unless ok?, do: Process.put(:fails, (Process.get(:fails) || 0) + 1)
  end

  def drop_all(c), do: for(t <- @tables, do: SmartWire.query(c, "DROP TABLE #{t} IF EXISTS"))

  def rows(c, sql), do: SmartWire.query!(c, sql).rows

  def exists?(c, t),
    do: rows(c, "SELECT COUNT(*) FROM _v_table WHERE tablename = '#{t}'") == [["1"]]

  def run(label, host, db, env) do
    {:ok, c} = SmartWire.connect(host: host, database: db, user: env.("SMARTWIRE_TEST_USER"), password: env.("SMARTWIRE_TEST_PASSWORD"))
    IO.puts("--- #{label}: #{SmartWire.Catalog.server_version(c) |> Enum.join(".")}")
    drop_all(c)

    # 1. every kind into a new table
    big = 123_456_789_012_345_678_901_234
    data = [
      [1, big, 1.5, true, ~D[2024-01-31], ~N[2024-01-31 10:11:12.123456], ~T[10:11:12], "a|b\\c", <<0xFF, 0x7C, 0x5C, 0x0A>>],
      [2, -3, 2.0e20, false, ~D[2024-02-01], ~N[2024-02-01 00:00:00], ~T[23:59:59.5], "line\nbreak", <<0x01>>],
      [3, 0, nil, nil, nil, nil, nil, nil, nil]
    ]

    {:ok, r} = SmartWire.load_rows(c, "icx_elixir_b2_kinds", data, columns: ~w(i big f b d ts t txt) ++ [{"raw", "VARBINARY(10)"}])
    check(label, "1 every kind: sent 3, inserted 3 from the tag, table created", match?(%LoadResult{sent: 3, inserted: 3, rejected: 0, created: true}, r), inspect(r))
    types = rows(c, "SELECT attname, format_type FROM _v_relation_column WHERE name = 'ICX_ELIXIR_B2_KINDS' ORDER BY attnum")
    IO.puts("    types: #{inspect(types)}")
    back = rows(c, "SELECT i, big, f, b, d, ts, t, txt, raw FROM ICX_ELIXIR_B2_KINDS ORDER BY i")
    IO.puts("    back: #{inspect(back)}")
    [b1, b2, b3] = back
    check(label, "1 row 1 reads back", Enum.take(b1, 2) == ["1", Integer.to_string(big)] and String.to_float(Enum.at(b1, 2)) == 1.5 and
            Enum.at(b1, 3) in [true, "t", "true"] and Enum.at(b1, 4) == "2024-01-31" and Enum.at(b1, 5) == "2024-01-31 10:11:12.123456" and
            Enum.at(b1, 6) == "10:11:12" and Enum.at(b1, 7) == "a|b\\c", inspect(b1))
    check(label, "1 row 2 reads back (LF in text, float 2e20)", Enum.at(b2, 1) == "-3" and float_of(Enum.at(b2, 2)) == 2.0e20 and
            Enum.at(b2, 3) in [false, "f", "false"] and Enum.at(b2, 6) == "23:59:59.5" and Enum.at(b2, 7) == "line\nbreak", inspect(b2))
    check(label, "1 row 3: NULL in every nullable kind", Enum.drop(b3, 2) |> Enum.all?(&is_nil/1), inspect(b3))
    check(label, "1 VARBINARY bytes with | \\ LF read back", Enum.at(b1, 8) in [<<0xFF, 0x7C, 0x5C, 0x0A>>, "FF7C5C0A", "ff7c5c0a", "\\xFF|\\\\\\n"],
          inspect(Enum.at(b1, 8)))

    {:ok, r} = SmartWire.load_rows(c, "ICX_ELIXIR_B2_KINDS", data, columns: ~w(i big f b d ts t txt) ++ [{"raw", "VARBINARY(10)"}])
    again = rows(c, "SELECT i, big, f, b, d, ts, t, txt, raw FROM ICX_ELIXIR_B2_KINDS ORDER BY i, big")
    check(label, "1 every kind into the existing table: inserted 3, no CREATE, each row twice", r.inserted == 3 and r.created == false and
            again == Enum.flat_map(back, &[&1, &1]), inspect(r))

    # 2. existing table, VARCHAR (LATIN9) and NVARCHAR (UTF-8), every escape
    SmartWire.query!(c, "CREATE TABLE ICX_ELIXIR_B2_TEXT (ID INTEGER, V VARCHAR(20), NV NVARCHAR(20)) DISTRIBUTE ON RANDOM")
    vals = [nil, "", "a\\b", "a|b", "x\ry", "x\ny", "x\r\ny", "\\N", "NULL", "é€Š", " a ", "\t"]
    rows_in = for {v, i} <- Enum.with_index(vals, 1), do: [i, v, v && v <> if(v == "é€Š", do: "ж", else: "")]
    {:ok, r} = SmartWire.load_rows(c, "ICX_ELIXIR_B2_TEXT", rows_in)
    check(label, "2 existing table: #{length(vals)} rows, no CREATE", r.inserted == length(vals) and r.created == false, inspect(r))
    back = rows(c, "SELECT id, v, nv FROM ICX_ELIXIR_B2_TEXT ORDER BY id")
    want = for [i, v, nv] <- rows_in, do: [Integer.to_string(i), v, nv]
    check(label, "2 NULL, '', \\, |, CR, LF, CR LF, the text \\N, the text NULL, LATIN9 and UTF-8 load back exactly", back == want,
          inspect(Enum.reject(Enum.zip(back, want), fn {a, b} -> a == b end)))

    # 3. CSV with a header into a new table
    path = Path.join(System.tmp_dir!(), "icx_elixir_b2_#{System.unique_integer([:positive])}.csv")
    File.write!(path, "id,name,amount,when\n1,a,1.5,2024-01-02\n2,\"b,\"\"q\"\"\",2.25,2024-01-03\n3,,10,2024-01-04\n4,\"\",3,2024-01-05\n")
    {:ok, r} = SmartWire.load_csv(c, "icx_elixir_b2_csv", path)
    check(label, "3 CSV with a header: 4 rows", r.inserted == 4 and r.created, inspect(r))
    IO.puts("    csv types: #{inspect(rows(c, "SELECT attname, format_type FROM _v_relation_column WHERE name = 'ICX_ELIXIR_B2_CSV' ORDER BY attnum"))}")
    back = rows(c, "SELECT id, name, amount, \"WHEN\" FROM ICX_ELIXIR_B2_CSV ORDER BY id")
    check(label, "3 CSV values: quoted delimiter and quotes, unquoted empty NULL, quoted empty ''",
          back == [["1", "a", "1.50", "2024-01-02"], ["2", "b,\"q\"", "2.25", "2024-01-03"], ["3", nil, "10.00", "2024-01-04"], ["4", "", "3.00", "2024-01-05"]],
          inspect(back))

    # 4. bad rows
    SmartWire.query!(c, "CREATE TABLE ICX_ELIXIR_B2_BAD (ID BIGINT, D DATE) DISTRIBUTE ON RANDOM")
    File.write!(path, "id,d\n1,2024-01-02\n2,2024-13-45\n3,2024-01-04\n")
    {:error, e} = SmartWire.load_csv(c, "icx_elixir_b2_bad", path)
    check(label, "4 one bad row with max_errors 0 fails: bad-rows error 22000",
          match?(%LoadError{kind: :bad_rows, sqlstate: "22000"}, e), inspect(e))
    check(label, "4 it names row 2, CSV line 3 and column D", match?([%{row: 2, line: 3, column: "D"}], e.bad_rows), inspect(e.bad_rows))
    check(label, "4 the message holds no field value", not String.contains?(e.message, "2024-13-45"), e.message)
    IO.puts("    message: #{e.message}")
    check(label, "4 the connection still works after the parser abort", match?({:ok, _}, SmartWire.query(c, "SELECT 1")) and SmartWire.transaction_status(c) == :idle)
    check(label, "4 nothing is loaded", rows(c, "SELECT COUNT(*) FROM ICX_ELIXIR_B2_BAD") == [["0"]])
    {:ok, r} = SmartWire.load_csv(c, "icx_elixir_b2_bad", path, max_errors: 1)
    check(label, "4 with max_errors 1 the bad row is counted: inserted 2, rejected 1", r.inserted == 2 and r.rejected == 1 and
            match?([%{row: 2, line: 3}], r.bad_rows), inspect(r))
    File.rm(path)

    # 5. rollback
    {:ok, _} = SmartWire.query(c, "BEGIN")
    {:ok, r} = SmartWire.load_rows(c, "icx_elixir_b2_rb", [[1], [2]], columns: [{"id", "INTEGER"}])
    {:ok, _} = SmartWire.load_rows(c, "icx_elixir_b2_text", [[99, "rb", "rb"]])
    check(label, "5 in a caller transaction the load does not commit", r.inserted == 2 and SmartWire.transaction_status(c) == :active)
    {:ok, _} = SmartWire.query(c, "ROLLBACK")
    check(label, "5 ROLLBACK removes the created table and the rows", not exists?(c, "ICX_ELIXIR_B2_RB") and
            rows(c, "SELECT COUNT(*) FROM ICX_ELIXIR_B2_TEXT WHERE id = 99") == [["0"]])
    {:error, e} = SmartWire.load_rows(c, "icx_elixir_b2_failnew", [[1], ["x"]], columns: [{"id", "BIGINT"}])
    check(label, "5 a failed load into a new table under autocommit leaves no table", match?(%LoadError{kind: :bad_rows}, e) and not exists?(c, "ICX_ELIXIR_B2_FAILNEW"), inspect(e))

    # 6. ß
    SmartWire.query!(c, "CREATE TABLE icx_elixir_b2_straße (id INTEGER) DISTRIBUTE ON RANDOM")
    {:ok, r} = SmartWire.load_rows(c, "icx_elixir_b2_straße", [[7]])
    check(label, "6 a plain lower-case name with ß loads into ICX_ELIXIR_B2_STRAßE", r.created == false and String.ends_with?(r.table, ~s(."ICX_ELIXIR_B2_STRAßE")) and
            rows(c, "SELECT id FROM ICX_ELIXIR_B2_STRAßE") == [["7"]], inspect(r))

    drop_all(c)
    left = rows(c, "SELECT tablename FROM _v_table WHERE tablename LIKE 'ICX\\_ELIXIR\\_B2%'")
    check(label, "no ICX_ELIXIR_B2 object is left", left == [], inspect(left))
    SmartWire.close(c)
  end

  def float_of(t), do: (case Float.parse(t) do {f, ""} -> f; _ -> nil end)
end

env = fn k -> System.get_env(k) || raise("set #{k}") end
for {host, i} <- env.("SMARTWIRE_TEST_HOSTS") |> String.split() |> Enum.with_index(1) do
  B2Live.run("host#{i}", host, env.("SMARTWIRE_TEST_DB"), env)
end

case Process.get(:fails) do
  nil -> IO.puts("ALL B2 LIVE CHECKS PASSED")
  n -> IO.puts("#{n} B2 LIVE CHECKS FAILED"); System.halt(1)
end
