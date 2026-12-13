# Test of the bulk load, batch B2 (CATALOG-AND-LOAD.md section 7):
# SmartWire.load_rows/4 and SmartWire.load_csv/4 against the loopback fake
# appliance test/support/load_nps.exs. Ported from the Python tests
# bulk_load_test.py and load_review_1110_test.py, plus the rules of the
# reviews of PR #1117 and #1118:
#   - the new-table types come from the type_rules of bulk-load.json (a new
#     rule row changes CREATE TABLE with no code change);
#   - escapes, NULL, the empty string, LATIN9 and UTF-8 bytes in the file;
#   - MAXERRORS = max_errors + 1, inserted from the tag, a bad row never
#     dropped in silence, the bad-rows error only when the logged bad rows
#     exceed max_errors (else the server SQLSTATE stays);
#   - transactions: own transaction under autocommit, never COMMIT in a
#     caller transaction, a created table does not stay;
#   - names: the one catalog fold, the four load refusals (dotted name too),
#     the name trim, duplicate columns refused before the file;
#   - CSV: every row read before the type, quoted and unquoted empty, BOM,
#     empty lines, the sparse line map, rule keys;
#   - log and exception privacy: no field value at WARNING or in a message.
# Run: elixir test/bulk_load_b2_test.exs
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("../lib/smart_wire.ex", __DIR__)
Code.require_file("support/load_nps.exs", __DIR__)

defmodule B2LogCap do
  def log(%{msg: msg, level: level}, %{config: %{pid: pid}}) do
    text =
      case msg do
        {:string, s} -> IO.chardata_to_string(s)
        {:report, r} -> inspect(r)
        {f, a} -> :io_lib.format(f, a) |> IO.chardata_to_string()
      end

    send(pid, {:log, level, text})
  end
end

# GUARD TESTS NEVER HANG: a whole-file limit.
spawn(fn -> Process.sleep(300_000); IO.puts("FAIL load: the test did not end within 300 s"); System.halt(1) end)

defmodule BulkLoadB2Test do
  import ScriptedNps
  alias SmartWire.{LoadError, LoadResult}

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok load #{name}")
    else
      IO.puts("FAIL load #{name} #{detail}")
      System.halt(1)
    end
  end

  def logs do
    receive do
      {:log, level, text} -> [{level, text} | logs()]
    after
      50 -> []
    end
  end

  def err!(fun) do
    try do
      {:no_error, fun.()}
    rescue
      e in [LoadError, SmartWire.Error] -> e
    end
  end

  def leftovers(root), do: root |> File.ls!() |> Enum.filter(&String.starts_with?(&1, "smartwire-load-"))

  def run do
    root = Path.join(System.tmp_dir!(), "ex_b2_#{System.pid()}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    # A private temporary directory: the leftover check sees only this test.
    System.put_env("TMPDIR", root)
    :logger.set_primary_config(:level, :debug)
    :logger.set_handler_config(:default, :level, :none)
    :ok = :logger.add_handler(:b2cap, B2LogCap, %{config: %{pid: self()}})

    {port, st, ag} = LoadNps.start_load()
    {:ok, c} = connect(port)

    # ---- 1. a new table with every kind (load_rows)
    big = 123_456_789_012_345_678_901_234
    rows = [
      [1, big, Decimal_like.new(1, 12_345, -2), 1.5, true, ~D[2024-01-31], ~N[2024-01-31 10:11:12.123456], ~T[10:11:12], "a|b\\c", "é", <<0xFF, 0xFE>>],
      [2, -3, Decimal_like.new(-1, 5, -1), 2.0e20, false, ~D[2024-02-01], ~N[2024-02-01 00:00:00], ~T[00:00:00], "line\nbreak\rcr", "", <<0xFF, 0x01>>],
      [3, 0, nil, nil, nil, nil, nil, nil, "\\N", nil, nil]
    ]

    clear(st)
    {:ok, r} = SmartWire.load_rows(c, "icx_b2_kinds", rows, columns: ~w(i big dec f b d ts t txt e raw))
    sent = seen(st)
    create = Enum.find(sent, &String.starts_with?(&1, "CREATE TABLE"))
    check("1 the result counts come from the tag", match?(%LoadResult{sent: 3, inserted: 3, rejected: 0, created: true}, r), inspect(r))
    check("1 a plain lower-case table name folds to upper case", r.table == ~s("ADMIN"."ICX_B2_KINDS"), r.table)

    check("1 CREATE TABLE takes every type from type_rules",
          create == ~s{CREATE TABLE "ADMIN"."ICX_B2_KINDS" ("I" BIGINT, "BIG" NUMERIC(24,0), "DEC" NUMERIC(5,2), "F" DOUBLE PRECISION, } <>
                      ~s{"B" BOOLEAN, "D" DATE, "TS" TIMESTAMP, "T" TIME, "TXT" NVARCHAR(13), "E" NVARCHAR(1), "RAW" VARBINARY(2)) DISTRIBUTE ON RANDOM},
          inspect(create))

    check("1 under autocommit the load runs BEGIN, CREATE, INSERT, COMMIT",
          Enum.map(Enum.filter(sent, &(not String.starts_with?(&1, "SELECT"))), &(String.split(&1) |> hd())) == ~w(BEGIN CREATE INSERT COMMIT),
          inspect(sent))

    ins = Enum.find(sent, &String.starts_with?(&1, "INSERT"))
    check("1 MAXERRORS is max_errors + 1", ins =~ " MAXERRORS 1 ", ins)
    check("1 the USING options come from bulk-load.json in rule order",
          ins =~ ~r/USING \(REMOTESOURCE 'odbc' DELIMITER '\|' ESCAPECHAR '\\' NULLVALUE '\\N' ENCODING 'internal' CTRLCHARS TRUE CRINSTRING TRUE DATESTYLE 'YMD' DATEDELIM '-' TIMESTYLE '24HOUR' BOOLSTYLE '1_0' TRUNCSTRING FALSE MAXERRORS 1 LOGDIR '[^']+'\)\z/,
          ins)

    [file] = LoadNps.files(ag)
    [l1, l2, l3] = split_records(file)
    check("1 row 1: integer, NUMERIC, decimal, float, boolean, date, timestamp, time, escaped text, UTF-8 text",
          l1 == "1|123456789012345678901234|123.45|1.5|1|2024-01-31|2024-01-31 10:11:12.123456|10:11:12|a\\|b\\\\c|é|" <> <<0xFF, 0xFE>>, inspect(l1))
    check("1 row 2: escaped LF and CR, positional NUMERIC float not used for DOUBLE, raw bytes",
          l2 == "2|-3|-0.5|2.0e20|0|2024-02-01|2024-02-01 00:00:00|00:00:00|line\\\nbreak\\\rcr||" <> <<0xFF, 0x01>>, inspect(l2))
    check("1 row 3: NULL is \\N, the text \\N is \\\\N, the empty string is an empty field",
          l3 == "3|0|\\N|\\N|\\N|\\N|\\N|\\N|\\\\N|\\N|\\N", inspect(l3))
    check("1 the work directory is gone", leftovers(root) == [], inspect(leftovers(root)))

    if match?({:unix, _}, :os.type()) do
      {{:ok, fs}, {:ok, ds}} = LoadNps.modes(ag)
      check("1 during the load the file has mode 0600 and its directory 0700",
            Bitwise.band(fs.mode, 0o777) == 0o600 and Bitwise.band(ds.mode, 0o777) == 0o700, inspect({fs.mode, ds.mode}))
    end

    # ---- 2. the type rules are data: a new row changes CREATE TABLE
    d = SmartWire.Load.doc()
    row = %{"rule_order" => 5, "is_active" => true, "min_nps" => "7.2", "max_nps" => nil, "kind" => "integer",
            "template" => "INTEGER", "limits" => [%{"stat" => "min_value", "min" => -2_147_483_648}, %{"stat" => "max_value", "max" => 2_147_483_647}]}
    :persistent_term.put({SmartWire.Load, :doc}, %{d | "type_rules" => [row | d["type_rules"]]})
    clear(st)
    {:ok, _} = SmartWire.load_rows(c, "icx_b2_rule", [[1], [2]], columns: ["n"])
    check("2 an inserted type_rules row makes the column INTEGER", Enum.any?(seen(st), &(&1 =~ ~s/("N" INTEGER)/)), inspect(seen(st)))
    :persistent_term.put({SmartWire.Load, :doc}, d)
    {:ok, _} = SmartWire.load_rows(c, "icx_b2_rule2", [[1]], columns: ["n"])
    check("2 without the row it is BIGINT again", Enum.any?(seen(st), &(&1 =~ ~s/("N" BIGINT)/)))

    # ---- 3. an existing table with VARCHAR (LATIN9) and NVARCHAR (UTF-8) and JSON
    LoadNps.put_table(ag, {"ADMIN", "ICX_B2_EXIST"}, [{"ID", "INTEGER"}, {"V", "CHARACTER VARYING(20)"}, {"NV", "NATIONAL CHARACTER VARYING(20)"}, {"J", "JSON"}])
    clear(st)
    {:ok, r} = SmartWire.load_rows(c, "ICX_B2_EXIST", [[1, "é€Š", "é€Š", ~s({"a":"é"})], [2, nil, "", nil], [3, "x", "ß", "{}"]])
    f = LoadNps.files(ag) |> List.last()
    check("3 the existing table: no CREATE", not Enum.any?(seen(st), &String.starts_with?(&1, "CREATE")) and r.created == false)
    check("3 VARCHAR is LATIN9, NVARCHAR and JSON are UTF-8",
          hd(split_records(f)) == "1|" <> <<0xE9, 0xA4, 0xA6>> <> "|é€Š|" <> ~s({"a":"é"}), inspect(hd(split_records(f))))
    check("3 the table types decide: the INTEGER column goes as INTEGER",
          Enum.any?(seen(st), &(&1 =~ ~s/("ID" INTEGER, "V" CHARACTER VARYING(20), "NV" NATIONAL CHARACTER VARYING(20), "J" JSON)/)))

    # LATIN9 refusal names row and column, no INSERT, no work dir; the position is that of
    # the caller's value, not of the escaped text ("a\\|Ж").
    clear(st)
    e = err!(fn -> SmartWire.load_rows!(c, "ICX_B2_EXIST", [[1, "a", "a", nil], [2, "a|Ж", "Ж", nil]]) end)
    check("3 a character that LATIN9 cannot hold is an error naming row 2 and column V",
          match?(%LoadError{kind: :data}, e) and e.message =~ "row 2, column V" and e.message =~ "U+0416 at position 3", inspect(e))
    check("3 the error message holds no field value", not String.contains?(e.message, "Ж"))

    check("3 no INSERT was sent and the work directory is gone",
          not Enum.any?(seen(st), &String.starts_with?(&1, "INSERT")) and leftovers(root) == [])

    # ---- 4. max_errors = 0: one bad row fails the load, nothing stays
    logs()
    clear(st)
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_bad0", [[1, "a"], ["x1", "b"], [3, "c"]], columns: [{"id", "BIGINT"}, "v"]) end)
    check("4 one bad row with max_errors 0 is the bad-rows error 22000",
          match?(%LoadError{kind: :bad_rows, sqlstate: "22000"}, e), inspect(e))
    check("4 the error names row 2 and column ID", e.message =~ "row 2 (column ID, BIGINT): refused by the server", e.message)
    check("4 EXCEPTION PRIVACY: the message holds no field value", not String.contains?(e.message, "x1"), e.message)
    check("4 bad_rows keeps the full server reason", match?([%{row: 2, column: "ID", reason: "bad integer, \"x1\""}], e.bad_rows), inspect(e.bad_rows))
    check("4 MAXERRORS 1 went to the server", Enum.any?(seen(st), &(&1 =~ " MAXERRORS 1 ")))
    check("4 no CANCEL: the driver read 'x', 'e', 'E' to 'Z'", "CANCEL" not in seen(st), inspect(seen(st)))
    check("4 the created table does not stay (own transaction rolled back)", not Map.has_key?(LoadNps.tables(ag), {"ADMIN", "ICX_B2_BAD0"}))
    check("4 the message says the load is rolled back", e.message =~ "the load is rolled back")
    check("4 the connection still works", match?({:ok, _}, SmartWire.query(c, "SELECT 1")) and SmartWire.transaction_status(c) == :idle)
    check("4 the work directory is gone", leftovers(root) == [])

    # ---- 5. max_errors = 1: the bad row is counted and named
    logs()
    {:ok, r} = SmartWire.load_rows(c, "icx_b2_bad1", [[1, "a"], ["x1", "b"], [3, "c"]], columns: [{"id", "BIGINT"}, "v"], max_errors: 1)
    check("5 one bad row with max_errors 1 is counted", r.sent == 3 and r.inserted == 2 and r.rejected == 1, inspect(r))
    check("5 bad_rows names it", match?([%{row: 2, column: "ID"}], r.bad_rows))
    warns = for {:warning, t} <- logs(), do: t
    check("5 a WARNING names row, column and error class", Enum.any?(warns, &(&1 =~ "1 rows rejected" and &1 =~ "row 2 (column ID, BIGINT): refused by the server")), inspect(warns))
    check("5 LOG PRIVACY: no WARNING holds the field value", not Enum.any?(warns, &String.contains?(&1, "x1")), inspect(warns))

    # SERVER REASON CLASS v2: the reason 'Bad numeric value Smith in column 1'
    # holds the value before any quote. Neither the WARNING nor the error text
    # may show any part of it; bad_rows keeps it.
    logs()
    {:ok, r} = SmartWire.load_rows(c, "icx_b2_smith", [[1], ["Smith"]], columns: [{"id", "BIGINT"}], max_errors: 1)
    warns = for {:warning, t} <- logs(), do: t
    check("5 SERVER REASON: the WARNING does not hold 'Smith'", warns != [] and not Enum.any?(warns, &String.contains?(&1, "Smith")), inspect(warns))
    check("5 SERVER REASON: bad_rows keeps the full reason", match?([%{reason: "Bad numeric value Smith in column 1"}], r.bad_rows), inspect(r.bad_rows))
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_smith0", [[1], ["Smith"]], columns: [{"id", "BIGINT"}]) end)
    check("5 SERVER REASON: the error text does not hold 'Smith'", match?(%LoadError{kind: :bad_rows}, e) and not String.contains?(e.message, "Smith") and
            not String.contains?(e.message, "Bad numeric"), e.message)

    # ---- 6. a server that ignores MAXERRORS is caught; inserted > sent; a wrong tag
    LoadNps.set(ag, ignore_maxerrors: true)
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_ign", [[1], ["x"], [3]], columns: [{"id", "BIGINT"}]) end)
    check("6 2 of 3 inserted with max_errors 0 is the bad-rows error", match?(%LoadError{kind: :bad_rows}, e) and e.message =~ "inserted 2 of 3", inspect(e))
    LoadNps.set(ag, ignore_maxerrors: false, tag: "INSERT 0 9")
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_over", [[1]], columns: [{"id", "BIGINT"}]) end)
    check("6 a count above the rows sent fails", match?(%LoadError{kind: :operational}, e) and e.message =~ "inserted 9 rows, but 1 were sent", inspect(e))
    check("6 and the created table is rolled back", not Map.has_key?(LoadNps.tables(ag), {"ADMIN", "ICX_B2_OVER"}))
    LoadNps.set(ag, tag: "SELECT")
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_tag", [[1]], columns: [{"id", "BIGINT"}]) end)
    check("6 a tag that is not 'INSERT 0 n' fails", match?(%LoadError{kind: :operational}, e) and e.message =~ "command tag", inspect(e))
    LoadNps.set(ag, tag: nil, no_read: true)
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_noread", [[1]], columns: [{"id", "BIGINT"}]) end)
    check("6 a count with no read of the file is no proof of a load", match?(%LoadError{kind: :operational}, e) and e.message =~ "did not read the client file", inspect(e))
    LoadNps.set(ag, no_read: false)

    # ---- 7. a caller transaction: never COMMIT; a created table is dropped after a client-side failure
    {:ok, _} = SmartWire.query(c, "BEGIN")
    clear(st)
    {:ok, _} = SmartWire.load_rows(c, "icx_b2_tx", [[1]], columns: [{"id", "BIGINT"}])
    check("7 in a caller transaction the load sends no BEGIN and no COMMIT",
          not Enum.any?(seen(st), &(&1 in ["BEGIN", "COMMIT", "ROLLBACK"])) and SmartWire.transaction_status(c) == :active, inspect(seen(st)))
    LoadNps.set(ag, no_read: true)
    clear(st)
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_tx2", [[1]], columns: [{"id", "BIGINT"}]) end)
    check("7 the error names ROLLBACK, not 'nothing is loaded'", e.message =~ "the INSERT ran in your open transaction: send ROLLBACK", e.message)
    check("7 the table that the load created is dropped", Enum.any?(seen(st), &(&1 == ~s(DROP TABLE "ADMIN"."ICX_B2_TX2"))) and
            not Map.has_key?(LoadNps.tables(ag), {"ADMIN", "ICX_B2_TX2"}), inspect(seen(st)))
    LoadNps.set(ag, no_read: false)
    logs()
    clear(st)
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_tx3", [["x"]], columns: [{"id", "BIGINT"}]) end)
    check("7 a bad row in a caller transaction leaves it failed", match?(%LoadError{kind: :bad_rows}, e) and SmartWire.transaction_status(c) == :failed)
    check("7 no DROP in a failed transaction, a WARNING names ROLLBACK",
          not Enum.any?(seen(st), &String.starts_with?(&1, "DROP")) and Enum.any?(logs(), fn {l, t} -> l == :warning and t =~ "ROLLBACK removes the table" end))
    {:ok, _} = SmartWire.query(c, "ROLLBACK")

    # ---- 8. names
    clear(st)
    {:ok, r} = SmartWire.load_rows(c, "icx_b2_straße", [[1]], columns: ["n"])
    check("8 ß keeps its form in the fold (ICX_B2_STRAßE)", r.table == ~s("ADMIN"."ICX_B2_STRAßE"), r.table)
    {:ok, r} = SmartWire.load_rows(c, ~s("Icx_B2_Mixed"), [[1]], columns: [~s("lower col")], schema: "admin")
    check("8 a quoted name keeps its case; a plain schema folds", r.table == ~s("ADMIN"."Icx_B2_Mixed") and
            Enum.any?(seen(st), &(&1 =~ ~s/("lower col" BIGINT)/)), inspect(r))
    {:ok, r} = SmartWire.load_rows(c, ~s("a.b"), [[1]], columns: ["n"])
    check("8 a quoted \"a.b\" is allowed", r.table == ~s("ADMIN"."a.b"))

    for {what, args, word} <- [
          {"a dotted plain table", {"sales.orders", []}, "must not hold a '.'"},
          {"a dotted plain schema", {"t", [schema: "a.b"]}, "must not hold a '.'"},
          {"a dotted plain column", {"t", [columns: ["a.b"]]}, "must not hold a '.'"},
          {"an empty quoted name", {~s(""), []}, "must not be empty"},
          {"a plain name with a quote", {~s(a"b), []}, "must not hold a double quote"},
          {"a lone quote", {~s("abc), []}, "must start and end with a double quote"},
          {"a name of blanks", {"  ", []}, "not only blanks"}
        ] do
      clear(st)
      {t, o} = args
      e = err!(fn -> SmartWire.load_rows!(c, t, [[1]], [{:columns, ["n"]} | o] |> Keyword.merge(o)) end)
      check("8 #{what} is refused before any statement", match?(%LoadError{kind: :programming}, e) and e.message =~ word and seen(st) == [], inspect({e, seen(st)}))
    end

    clear(st)
    e = err!(fn -> SmartWire.load_rows!(c, "t", [[1, 2]], columns: ["a", "A"]) end)
    check("8 two names that fold to one name are refused before any statement", match?(%LoadError{kind: :programming}, e) and e.message =~ "same name" and
            not Enum.any?(seen(st), &(String.starts_with?(&1, "CREATE") or String.starts_with?(&1, "INSERT"))), inspect(e))
    e = err!(fn -> SmartWire.load_rows!(c, "t", [[1, 2]], columns: ["a", "a"]) end)
    check("8 one name given twice is refused", match?(%LoadError{kind: :programming}, e))
    {:ok, r} = SmartWire.load_rows(c, " icx_b2_trim ", [[1, 2]], columns: [" id ", "\tname"])
    check("8 NAME TRIM: blanks around a plain name go", r.table == ~s("ADMIN"."ICX_B2_TRIM") and
            Map.get(LoadNps.tables(ag), {"ADMIN", "ICX_B2_TRIM"}).cols |> Enum.map(&elem(&1, 0)) == ["ID", "NAME"])

    # the identifier_case of an unknown value is the catalog error, before any CREATE, INSERT or BEGIN
    LoadNps.set(ag, identifier_case: "MIXEDCASE")
    {:ok, c2} = connect(port)
    clear(st)
    e = err!(fn -> SmartWire.load_rows!(c2, "t", [[1]], columns: ["n"]) end)
    check("8 an unknown identifier_case is the catalog error before any CREATE, INSERT or BEGIN",
          match?(%SmartWire.Error{}, e) and e.message =~ "identifier_case" and
            not Enum.any?(seen(st), &(String.starts_with?(&1, "CREATE") or String.starts_with?(&1, "INSERT") or &1 == "BEGIN")), inspect({e, seen(st)}))
    SmartWire.close(c2)
    LoadNps.set(ag, identifier_case: "UPPERCASE")

    # a view is refused
    LoadNps.put_table(ag, {"ADMIN", "ICX_B2_VIEW"}, [{"ID", "INTEGER"}], "VIEW")
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_view", [[1]]) end)
    check("8 a view is not a target", match?(%LoadError{kind: :programming}, e) and e.message =~ "is a VIEW, not a table")
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_none", [[1]], columns: ["n"], create: :never) end)
    check("8 create: :never and no table is :not_found", match?(%LoadError{kind: :not_found}, e), inspect(e))

    # ---- 9. maps, shapes and values
    {:ok, r} = SmartWire.load_rows(c, "icx_b2_map", [%{"id" => 1, "v" => "a"}, %{"id" => 2, "v" => "b"}])
    check("9 map rows take the keys of row 1", r.inserted == 2)
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_map2", [%{"id" => 1}, %{"id" => 2, "extra" => 3}]) end)
    check("9 an extra key in a later row is refused (it would be dropped)", match?(%LoadError{kind: :programming}, e) and e.message =~ "row 2 has the keys")
    # N5: the non-bang call returns {:error, _} for every failure, also for
    # an exception from the caller's own enumerable; it never raises.
    boom = Stream.map([[1]], fn _ -> raise ArgumentError, "boom from the caller" end)
    r = try do
      SmartWire.load_rows(c, "icx_b2_boom", boom, columns: [{"n", "INTEGER"}])
    rescue
      e -> {:raised, e}
    end
    check("9 N5: load_rows/4 returns {:error, _} for an exception of the caller's enumerable", match?({:error, %ArgumentError{}}, r), inspect(r))
    {:ok, r} = SmartWire.load_rows(c, "icx_b2_stream", Stream.map(1..2, &[&1]), columns: [{"n", "INTEGER"}])
    check("9 a Stream of rows loads", r.inserted == 2, inspect(r))
    check("9 N5: the connection still works after it", match?({:ok, _}, SmartWire.query(c, "SELECT 1")) and SmartWire.transaction_status(c) == :idle)
    # The string key "id" and the atom key :id name one column: one of the
    # two values would be dropped in silence.
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_map3", [%{"id" => 1}, %{"id" => 2, id: 3}]) end)
    check("9 a later row with the key \"id\" and the key :id is refused", match?(%LoadError{kind: :programming}, e) and e.message =~ "row 2 has the keys",
          inspect(e))
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_len", [[1, 2], [3]], columns: ["a", "b"]) end)
    check("9 a row with the wrong length is refused", e.message =~ "row 2 has 1 values")
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_nul", [["a\0b"]], columns: ["a"]) end)
    check("9 NUL in text is refused, naming row and column", match?(%LoadError{kind: :data}, e) and e.message =~ "row 1, column A" and e.message =~ "U+0000 at position 2")
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_dt", [[DateTime.utc_now()]], columns: ["a"]) end)
    check("9 a DateTime with a zone is refused", match?(%LoadError{kind: :data}, e) and e.message =~ "time zone")
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_atom", [[:x]], columns: ["a"]) end)
    check("9 an atom is refused, naming row and column", match?(%LoadError{kind: :data}, e) and e.message =~ "row 1, column A")
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_mix", [[1], ["a"]], columns: ["a"]) end)
    check("9 integer and text in one new column is an error in load_rows", match?(%LoadError{kind: :programming}, e) and e.message =~ "holds integer and text")
    LoadNps.put_table(ag, {"ADMIN", "ICX_B2_REAL"}, [{"R", "REAL"}])
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_real", [["Infinity"]]) end)
    check("9 Infinity into REAL is refused on the client (value_refusals)", match?(%LoadError{kind: :data}, e) and e.message =~ "stores 0.0")
    {:ok, r} = SmartWire.load_rows(c, "icx_b2_mix2", [[1], [1.5], [Decimal_like.new(1, 25, -1)]], columns: ["a"])
    check("9 integer, float and decimal merge to DOUBLE PRECISION", r.inserted == 3 and
            Map.get(LoadNps.tables(ag), {"ADMIN", "ICX_B2_MIX2"}).cols == [{"A", "DOUBLE PRECISION"}])

    # TYPE-RULE MESSAGE (node #1114 and dotnet #1122 reviews): the error of a
    # value that no type rule fits names the failed statistics, never a value.
    v40 = 1_234_567_890_123_456_789_012_345_678_901_234_567_890
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_big40", [[v40]], columns: ["a"]) end)
    check("9 a 40-digit integer fits no type rule: the error names column A and precision 40",
          match?(%LoadError{kind: :rules}, e) and e.message =~ "column A" and e.message =~ "precision=40", inspect(e))
    check("9 the type-rule error holds no value (no min_value or max_value)",
          not String.contains?(e.message, "1234567890") and not String.contains?(e.message, "min_value") and not String.contains?(e.message, "max_value"), e.message)

    # ---- 10. empty loads
    clear(st)
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_empty", [], columns: ["a"]) end)
    check("10 an empty load into a new table with an untyped column names the column", match?(%LoadError{kind: :programming}, e) and e.message =~ "column A has no value", inspect(e))
    check("10 and nothing is sent", not Enum.any?(seen(st), &(String.starts_with?(&1, "CREATE") or &1 == "BEGIN")))
    {:ok, r} = SmartWire.load_rows(c, "icx_b2_empty2", [], columns: [{"a", "INTEGER"}])
    check("10 an empty load with given types creates the table and sends no INSERT",
          r.created and r.sent == 0 and r.inserted == 0 and not Enum.any?(seen(st), &String.starts_with?(&1, "INSERT")))

    # ---- 11. options
    for {o, word} <- [{[max_errors: -1], "max_errors"}, {[max_errors: 1.0], "max_errors"}, {[create: :sometimes], "create"}, {[bogus: 1], "unknown option"}] do
      e = err!(fn -> SmartWire.load_rows!(c, "t", [[1]], [{:columns, ["n"]} | o]) end)
      check("11 #{inspect(o)} is refused", match?(%LoadError{kind: :programming}, e) and e.message =~ word, inspect(e))
    end

    # ---- 12. CSV
    csv = fn text ->
      p = Path.join(root, "in_#{System.unique_integer([:positive])}.csv")
      File.write!(p, text)
      p
    end

    p = csv.(<<0xEF, 0xBB, 0xBF>> <> "id, name ,amount,when\n1,a,1.5,2024-01-02\n\n2,\"\",2.25,2024-01-03\r\n3,,\"10\",2024-01-04\r4,\"x,\"\"y\"\"\nz\",3,2024-01-05\n")
    clear(st)
    {:ok, r} = SmartWire.load_csv(c, "icx_b2_csv", p)
    tb = Map.get(LoadNps.tables(ag), {"ADMIN", "ICX_B2_CSV"})
    check("12 the CSV header names the columns (trimmed, folded), the BOM goes", Enum.map(tb.cols, &elem(&1, 0)) == ["ID", "NAME", "AMOUNT", "WHEN"], inspect(tb.cols))
    check("12 every row decides the type: integer, text, decimal, date",
          Enum.map(tb.cols, &elem(&1, 1)) == ["BIGINT", "NVARCHAR(7)", "NUMERIC(4,2)", "DATE"], inspect(tb.cols))
    [f] = LoadNps.files(ag) |> Enum.take(-1)
    check("12 unquoted empty is NULL, quoted empty is '', a quoted field keeps the delimiter, quotes and LF",
          split_records(f) == ["1|a|1.5|2024-01-02", "2||2.25|2024-01-03", "3|\\N|10|2024-01-04", "4|x,\"y\"\\\nz|3|2024-01-05"], inspect(split_records(f)))
    check("12 the CSV load counts 4 rows", r.sent == 4 and r.inserted == 4)

    p = csv.("id,d\n1,2024-01-02\n\n2,\"a\nb\"\n3,2024-13-45\n")
    LoadNps.put_table(ag, {"ADMIN", "ICX_B2_CSVBAD"}, [{"ID", "BIGINT"}, {"D", "DATE"}])
    e = err!(fn -> SmartWire.load_csv!(c, "icx_b2_csvbad", p) end)
    check("12 a bad CSV row names its file line (after an empty line and a quoted line break)",
          match?(%LoadError{kind: :bad_rows}, e) and Enum.any?(e.bad_rows, &(&1.row == 3 and &1.line == 6)), inspect(e))

    p = csv.("a,a\n1,2\n")
    clear(st)
    e = err!(fn -> SmartWire.load_csv!(c, "icx_b2_dup", p) end)
    check("12 the CSV header a,a is refused before the file", match?(%LoadError{kind: :programming}, e) and leftovers(root) == [] and
            not Enum.any?(seen(st), &String.starts_with?(&1, "INSERT")), inspect(e))
    # DOTTED NAME in every position (contract 7.2 rule 6): a plain CSV header
    # name with a dot is refused before the file; the field "price.usd" in
    # double quotes inside the CSV field ("""price.usd""") is one name.
    p = csv.("id,price.usd\n1,2\n")
    clear(st)
    e = err!(fn -> SmartWire.load_csv!(c, "icx_b2_dot", p) end)
    check("12 a dotted plain CSV header name is refused before any statement", match?(%LoadError{kind: :programming}, e) and
            e.message =~ "must not hold a '.'" and seen(st) == [] and leftovers(root) == [], inspect({e, seen(st)}))
    p = csv.("id,\"\"\"price.usd\"\"\"\n1,2\n")
    {:ok, _} = SmartWire.load_csv(c, "icx_b2_dotq", p)
    check("12 a quoted CSV header name \"price.usd\" is one name", Map.get(LoadNps.tables(ag), {"ADMIN", "ICX_B2_DOTQ"}).cols |> Enum.map(&elem(&1, 0)) == ["ID", "price.usd"])
    clear(st)
    e = err!(fn -> SmartWire.load_rows!(c, "icx_b2_dotm", [%{"id" => 1, "a.b" => 2}]) end)
    check("12 a dotted plain key of a map row is refused before any statement", match?(%LoadError{kind: :programming}, e) and
            e.message =~ "must not hold a '.'" and seen(st) == [], inspect({e, seen(st)}))

    p = csv.("id,x\n1,\"open\n")
    e = err!(fn -> SmartWire.load_csv!(c, "icx_b2_open", p) end)
    check("12 a quoted field with no closing quote names its line", match?(%LoadError{kind: :programming}, e) and e.message =~ "starts on line 2")
    p = csv.("id,x\n1,\"a\"b\n")
    e = err!(fn -> SmartWire.load_csv!(c, "icx_b2_after", p) end)
    check("12 a character after a closing quote is refused", match?(%LoadError{kind: :programming}, e) and e.message =~ "follows a closing quote")
    p = csv.("id\n1\n" <> <<0xFF>> <> "\n")
    e = err!(fn -> SmartWire.load_csv!(c, "icx_b2_utf", p) end)
    check("12 a byte that is not UTF-8 names its line", match?(%LoadError{kind: :data}, e) and e.message =~ "line 3")
    p = csv.("id,x\n1,2,3\n")
    e = err!(fn -> SmartWire.load_csv!(c, "icx_b2_cnt", p) end)
    check("12 a record with the wrong field count names its line", e.message =~ "line 2 has 3 fields")
    p = csv.("id;x\n1;a\n")
    {:ok, r} = SmartWire.load_csv(c, "icx_b2_semi", p, delimiter: ";", columns: [{"k", "INTEGER"}, "v"])
    check("12 a delimiter option and columns that replace the header", r.inserted == 1 and
            Map.get(LoadNps.tables(ag), {"ADMIN", "ICX_B2_SEMI"}).cols == [{"K", "INTEGER"}, {"V", "NVARCHAR(1)"}])
    p = csv.("1,x\n2,y\n")
    {:ok, r} = SmartWire.load_csv(c, "icx_b2_csvbad", p, header: false, columns: ["id", "d"], max_errors: 2)
    check("12 header: false with columns: the bad rows are counted", r.rejected == 2 and r.inserted == 0, inspect(r))

    # the sparse line map: one entry for plain records
    m = Enum.reduce(2..1001, SmartWire.Load.line_map_new(), &SmartWire.Load.line_map_add(&2, &1))
    check("12 SPARSE CSV LINE MAP: 1000 plain records keep one entry", length(m.breaks) == 1 and SmartWire.Load.line_of(m, 1000) == 1001)
    m = SmartWire.Load.line_map_add(SmartWire.Load.line_map_add(m, 1005), 1006)
    check("12 a gap adds one entry and both sides map right", length(m.breaks) == 2 and SmartWire.Load.line_of(m, 1001) == 1005 and
            SmartWire.Load.line_of(m, 999) == 1000 and SmartWire.Load.line_of(m, 1002) == 1006 and SmartWire.Load.line_of(m, 1003) == nil)

    # ---- 13. RULE KEYS
    text = SmartWire.Load.shipped_text()
    {:ok, j} = SmartWire.Json.decode(text)
    check("13 the shipped file parses", is_map(j) and match?(%{}, SmartWire.Load.parse(text)))

    edit = fn old, new ->
      true = String.contains?(text, old)
      String.replace(text, old, new, global: false)
    end

    for {what, t, word} <- [
          {"an unknown csv_rules key", edit.(~s("strip_bom": true), ~s("strip_bom": true, "comment_char": "#")), "comment_char"},
          {"an unknown CSV encoding", edit.(~s("encoding": "utf-8",\n    "strip_bom"), ~s("encoding": "latin1",\n    "strip_bom")), "only utf-8"},
          {"an unknown escape_rules key", edit.(~s("delimiter": "|"), ~s("quote": "x", "delimiter": "|")), "escape_rules has the key"},
          {"an unknown column encoding", edit.(~s("encoding": "latin9"), ~s("encoding": "ebcdic")), "ebcdic"},
          {"another file version", edit.(~s("version": 1), ~s("version": 2)), "version"},
          # RULE KEYS DETAIL (ruby #1121 review): (a) to (e) of the reference
          {"(a) an unknown limit stat 'min_valu'", edit.(~s("stat": "min_value"), ~s("stat": "min_valu")), "min_valu"},
          {"(a) a limit key other than stat, min, max", edit.(~s("stat": "precision", "max": 38), ~s("stat": "precision", "max": 38, "maxx": 1)), "maxx"},
          {"(b) an unknown template placeholder", edit.(~s|"NUMERIC({precision},0)"|, ~s|"NUMERIC({precison},0)"|), "{precison}"},
          {"(c) an unknown USING placeholder", edit.(~s("{logdir}"), ~s("{log_dir}")), "{log_dir}"},
          {"(d) a value_refusals.ignore_case that is not a boolean", edit.(~s("ignore_case": true), ~s("ignore_case": "yes")), "ignore_case"},
          {"(e) an escape of two characters", edit.(~s("escape": "\\\\"), ~s("escape": "\\\\\\\\")), "not one character"}
        ] do
      e = err!(fn -> SmartWire.Load.parse(t) end)
      check("13 #{what} is refused", match?(%LoadError{kind: :rules}, e) and e.message =~ word, inspect(e))
    end

    # RULE KEYS AND is_active: an inactive row may name a value that the
    # driver does not implement yet; an active one may not.
    off = edit.(~s("encoding": "latin9"), ~s("encoding": "latin9"}, {"rule_order": 25, "is_active": false, "format_type_pattern": "^X", "encoding": "ebcdic"))
    check("13 an INACTIVE row with an unknown encoding is allowed", match?(%{}, SmartWire.Load.parse(off)))
    on = edit.(~s("encoding": "latin9"), ~s("encoding": "latin9"}, {"rule_order": 25, "is_active": true, "format_type_pattern": "^X", "encoding": "ebcdic"))
    check("13 an ACTIVE row with an unknown encoding is refused", match?(%LoadError{kind: :rules}, err!(fn -> SmartWire.Load.parse(on) end)))
    off = edit.(~s|"NUMERIC({precision},0)"|, ~s|"NUMERIC({precision},0)", "limits": []}, {"rule_order": 21, "is_active": false, "kind": "integer", "template": "NUMERIC({precison},0)"|)
    check("13 an INACTIVE type rule with an unknown placeholder is allowed", match?(%{}, SmartWire.Load.parse(off)))

    # strip_bom is honoured for both values: false keeps the BOM in the first name.
    d = SmartWire.Load.doc()
    :persistent_term.put({SmartWire.Load, :doc}, put_in(d, ["csv_rules", "strip_bom"], false))
    p = csv.(<<0xEF, 0xBB, 0xBF>> <> "id\n1\n")
    {:ok, _} = SmartWire.load_csv(c, ~s("icx_b2_bom"), p, columns: nil)
    :persistent_term.put({SmartWire.Load, :doc}, d)
    check("13 strip_bom false keeps the BOM in the first header name",
          Map.get(LoadNps.tables(ag), {"ADMIN", "icx_b2_bom"}).cols |> hd() |> elem(0) == <<0xEF, 0xBB, 0xBF>> <> "ID",
          inspect(Map.get(LoadNps.tables(ag), {"ADMIN", "icx_b2_bom"})))
    {:ok, _} = SmartWire.load_csv(c, ~s("icx_b2_bom2"), p)
    check("13 strip_bom true removes it", Map.get(LoadNps.tables(ag), {"ADMIN", "icx_b2_bom2"}).cols |> hd() |> elem(0) == "ID")

    check("13 the copy in priv is byte-equal to the master", File.read!(Path.join(__DIR__, "../../bulk-load.json")) == text)

    SmartWire.close(c)
    File.rm_rf!(root)
    IO.puts("pass load")
  end

  # The records of a load file: LF ends a record unless an escape is before it.
  def split_records(data), do: String.split(String.trim_trailing(data, "\n"), ~r/(?<!\\)\n/)
end

# A Decimal-shaped struct for the test (the Decimal library is an optional
# dependency of the driver): the load reads the fields sign, coef and exp.
defmodule Decimal do
  defstruct sign: 1, coef: 0, exp: 0
end

defmodule Decimal_like do
  def new(sign, coef, exp), do: %Decimal{sign: sign, coef: coef, exp: exp}
end

BulkLoadB2Test.run()
