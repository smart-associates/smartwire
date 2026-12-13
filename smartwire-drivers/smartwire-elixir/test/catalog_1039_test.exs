# Test for #1039: the catalog API and the DDL reconstruction
# (SmartWire.Catalog).
#   - the driver's copy of catalog-queries.json is byte-equal to the shared file;
#   - the SQL of every query and the DDL of every object are the same as the
#     reference reader gives (test/support/catalog_1039_cases.json, made by
#     test/support/catalog_1039_gen.py from packaging/catalog_queries.py);
#   - a row of the file decides the SQL: another row gives another SQL, with
#     no code change;
#   - a failed read raises and never gives an empty list; an exact lookup of
#     an object that does not exist raises; a value is a literal and a name is
#     a quoted identifier; a wrong parameter sends nothing;
#   - the cross-database read falls back to each database on "Permission
#     denied" and names each database that the server refused.
#
# Offline: a loopback fake appliance (test/support/scripted_nps.exs).
# Run: elixir test/catalog_1039_test.exs
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("../lib/smart_wire.ex", __DIR__)
Code.require_file("support/scripted_nps.exs", __DIR__)

defmodule Catalog1039Test do
  import ScriptedNps
  alias SmartWire.Catalog

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok #1039 #{name}")
    else
      IO.puts("FAIL #1039 #{name} #{detail}")
      if System.get_env("KEEP_GOING"), do: nil, else: System.halt(1)
    end
  end

  def raised(fun) do
    try do
      {:no_error, fun.()}
    rescue
      e in SmartWire.Error -> e.message
    end
  end

  # A text answer: every column is VARCHAR; nil is SQL NULL.
  def text(cols, rows) do
    t = msg("T", <<length(cols)::16>> <> Enum.map_join(cols, &(&1 <> <<0, 1043::signed-32, -1::signed-16, -1::signed-32, 0>>)))

    d =
      Enum.map_join(rows, fn vals ->
        n = length(vals)
        bits = for {v, i} <- Enum.with_index(vals), v != nil, reduce: 0 do a -> Bitwise.bor(a, Bitwise.bsl(1, 8 * div(n + 7, 8) - 1 - i)) end
        msg("D", <<bits::size(8 * div(n + 7, 8))>> <> Enum.map_join(Enum.reject(vals, &is_nil/1), &(<<byte_size(&1) + 4::signed-32>> <> &1)))
      end)

    msg("P", "") <> t <> d <> ctag("SELECT")
  end

  @version "Release 11.2.1.10 [Build 3]"

  def run do
    Logger.configure(level: :error)
    here = __DIR__

    # 1. The copy.
    master = Path.expand("../../catalog-queries.json", here)
    check("the driver's copy of catalog-queries.json is byte-equal to the shared file",
          File.read!(master) == File.read!(Path.expand("../priv/catalog-queries.json", here)) and
            File.read!(master) == Catalog.shipped_text())

    code = File.read!(Path.expand("../lib/smart_wire/catalog.ex", here))
    check("the module holds no catalog SQL", not (code =~ ~r/\bSELECT\b/i) and not (code =~ ~r/\bFROM\s+_v_/i))

    # 2. The same SQL as the reference reader.
    {:ok, cases} = SmartWire.Json.decode(File.read!(Path.join(here, "support/catalog_1039_cases.json")))

    bad =
      for c <- cases["builds"] do
        row = Catalog.query_row(c["key"], Catalog.parse_version(c["version"]))
        got = raised(fn -> Catalog.build(row, c["params"]) end)

        case {c["error"], got} do
          {nil, {:no_error, {sql, cols}}} ->
            parts = String.split(c["sql"], "?")
            want = parts |> Enum.zip(Enum.map(c["values"], &SmartWire.literal/1) ++ [""]) |> Enum.map_join(fn {a, b} -> a <> b end)
            if sql == want and cols == row["columns"] and length(parts) == length(c["values"]) + 1, do: nil, else: {c, sql, want}

          {e, m} when is_binary(e) and is_binary(m) -> nil
          other -> {c, other}
        end
      end
      |> Enum.reject(&is_nil/1)

    check("every query of the file gives the SQL of the reference reader (#{length(cases["builds"])} cases)",
          bad == [] and length(cases["builds"]) >= 150, inspect(Enum.take(bad, 1), limit: :infinity))

    # 3. The same DDL as the reference reader.
    bad =
      for c <- cases["ddl"] do
        got = raised(fn ->
          Catalog.render(Catalog.doc(), c["object"], Catalog.parse_version(c["version"]), c["params"], fn k, _p -> c["rows"][k] end)
        end)

        case {c["error"], c["statements"], got} do
          {nil, want, {:no_error, want}} -> nil
          {e, nil, m} when is_binary(e) and is_binary(m) -> nil
          other -> other
        end
      end
      |> Enum.reject(&is_nil/1)

    check("every DDL object gives the statements of the reference reader (#{length(cases["ddl"])} cases)",
          bad == [] and length(cases["ddl"]) >= 30, inspect(Enum.take(bad, 1), limit: :infinity))
    errs = Enum.count(cases["ddl"], & &1["error"])
    check("the DDL cases hold errors too: no object, two objects, an external table, an unknown sequence type", errs >= 10, inspect(errs))

    # 4. A row of the file decides. Another active row with a lower
    # rule_order wins; an inactive row and a row for another version do not.
    doc = Catalog.doc()
    base = Enum.find(doc["queries"], &(&1["key"] == "databases"))
    row = fn over -> Map.merge(base, over) end
    with_rows = fn rows -> %{doc | "queries" => rows ++ doc["queries"]} end
    pick = fn d, v -> Catalog.query_row("databases", Catalog.parse_version(v), d)["sql"] end
    check("a new row with a lower rule_order changes the SQL",
          pick.(with_rows.([row.(%{"rule_order" => 1, "sql" => "NEW :database_pattern"})]), "11.2") == "NEW :database_pattern")
    check("an inactive row does not",
          pick.(with_rows.([row.(%{"rule_order" => 1, "is_active" => false, "sql" => "NEW"})]), "11.2") == base["sql"])
    d = with_rows.([row.(%{"rule_order" => 1, "max_nps" => "7.2", "sql" => "OLD"})])
    check("a row with max_nps 7.2 holds 7.2.1.11 and not 11.2", pick.(d, "Release 7.2.1.11-P2") == "OLD" and pick.(d, "11.2.1.10") == base["sql"])
    check("no active row for the version is an error",
          raised(fn -> Catalog.query_row("databases", [6, 0]) end) =~ "no active row for query \"databases\" on NPS 6.0")
    check("an unknown query key is an error", raised(fn -> Catalog.query_row("no_such", [11, 2]) end) =~ "no active row")

    # 5. Parameters.
    trow = Catalog.query_row("tables", [11, 2])
    {sql, _} = Catalog.build(trow, %{"database" => "My\"Db", "schema_pattern" => "it's"})
    check("a database name is a quoted identifier with the quote doubled, a value is a literal with the quote doubled",
          sql =~ "\"My\"\"Db\".._v_table" and sql =~ "'it''s'", sql)
    check("a parameter that the query does not have is an error",
          raised(fn -> Catalog.build(trow, %{"schema" => "X"}) end) =~ "has no parameter schema")
    check("an empty identifier is an error",
          raised(fn -> Catalog.build(trow, %{"database" => ""}) end) =~ "the identifier \"database\" is empty")
    check("a NUL byte in an identifier is an error",
          raised(fn -> Catalog.build(trow, %{"database" => "A" <> <<0>> <> "B"}) end) =~ "NUL byte")
    check("a NUL byte in a value is an error", is_binary(raised(fn -> Catalog.build(trow, %{"schema_pattern" => "A" <> <<0>>}) end)))
    check("a value that is not a text is an error",
          raised(fn -> Catalog.build(trow, %{"schema_pattern" => 5}) end) =~ "must be a text")
    check("an int parameter that is not an integer is an error",
          raised(fn -> Catalog.build(trow, %{"min_objid" => "1 OR 1=1"}) end) =~ "must be an integer")
    check("a missing required parameter is an error, never a NULL bind",
          raised(fn -> Catalog.build(Catalog.query_row("columns", [11, 2]), %{"schema" => "ADMIN"}) end) =~ "needs the parameter \"relation\"")
    check("like_escape/1 puts a backslash before _, % and backslash", Catalog.like_escape("I1039_T%\\") == "I1039\\_T\\%\\\\")

    # 6. Against the fake appliance.
    tcols = trow["columns"]
    trow_vals = fn name -> Enum.map(tcols, fn c -> if c == "tablename", do: name, else: (if c == "description", do: nil, else: "v") end) end

    {port, st} = start(fn sql ->
      cond do
        sql =~ "version()" -> {:send, text(["VERSION"], [[@version]])}
        sql =~ "_v_table_xdb" -> {:send, err("Permission denied on \"_V_TABLE_XDB\".")}
        sql =~ "\"DB2\".._v_table" -> {:send, err("Permission denied on \"_V_TABLE\".")}
        sql =~ "\"DB3\".._v_table" -> {:send, text(tcols, [trow_vals.("T3")])}
        sql =~ "\"DB1\".._v_table" -> {:send, text(tcols, [trow_vals.("T1"), trow_vals.("T2")])}
        sql =~ "_v_database" -> {:send, text(Catalog.query_row("databases", [11, 2])["columns"], for(n <- ["DB1", "DB2", "DB3"], do: [n, "o", "1", "s", "e"]))}
        sql =~ "'BROKEN'" -> {:send, err("relation does not exist")}
        sql =~ "'SHORT'" -> {:send, text(["A"], [["1"]])}
        sql =~ "'NONE'" -> {:send, text(tcols, [])}
        sql =~ "_v_table" -> {:send, text(tcols, [trow_vals.("T1")])}
        true -> {:send, text(["A"], [])}
      end
    end)

    {:ok, c} = connect(port)
    clear(st)
    rows = Catalog.tables(c, schema_pattern: "ADMIN")
    check("tables/2 gives rows as maps of lower-case column names, NULL as nil",
          match?([%{"tablename" => "T1", "description" => nil, "schema" => "v"}], rows) and map_size(hd(rows)) == length(tcols), inspect(rows))
    {want, _} = Catalog.build(trow, %{"schema_pattern" => "ADMIN"})
    check("the version query runs once, then the SQL of the file goes to the server",
          match?([v, ^want] when is_binary(v), seen(st)) and hd(seen(st)) =~ "version()", inspect(seen(st)))
    check("server_version/1 is a list of integers", Catalog.server_version(c) == [11, 2, 1, 10])
    clear(st)
    check("a list query with no row gives [] (empty_means: empty)", Catalog.tables(c, table_pattern: "NONE") == [] and length(seen(st)) == 1, inspect(seen(st)))
    check("an exact lookup with no row raises: no such object (empty_means: not_found)",
          raised(fn -> Catalog.table(c, schema: "ADMIN", relation: "NONE") end) =~ "found no row: no such object")
    m = raised(fn -> Catalog.tables(c, table_pattern: "BROKEN") end)
    check("a failed read raises with the server text, never an empty list", is_binary(m) and m =~ "relation does not exist", inspect(m))
    check("a result with another column count than the file lists raises",
          raised(fn -> Catalog.tables(c, table_pattern: "SHORT") end) =~ "gave 1 columns; the file lists #{length(tcols)}")
    clear(st)
    check("a wrong parameter raises and nothing is sent",
          is_binary(raised(fn -> Catalog.tables(c, relation: "X") end)) and seen(st) == [], inspect(seen(st)))
    check("parameters that are no keyword list or map raise", is_binary(raised(fn -> Catalog.tables(c, "ADMIN") end)))
    check("keys/2 gives the four key lists", Map.keys(Catalog.keys(c, schema: "A", relation: "T")) |> Enum.sort() ==
            [:foreign_keys, :primary_key, :referencing_keys, :unique_keys])

    # The cross-database read.
    clear(st)
    r = Catalog.all_databases(c, "tables", schema_pattern: "ADMIN")
    check("all_databases/3 falls back to each database on Permission denied",
          Enum.map(r.rows, & &1["tablename"]) == ["T1", "T2", "T3"] and hd(seen(st)) =~ "_v_table_xdb", inspect({r, seen(st)}))
    check("it names the database that the server refused", r.denied == ["DB2"], inspect(r.denied))
    check("a query with no cross-database view is an error", raised(fn -> Catalog.all_databases(c, "columns", schema: "A", relation: "T") end) =~ "no cross-database view")
    check("a database parameter is an error", raised(fn -> Catalog.all_databases(c, "tables", database: "DB1") end) =~ "takes no database parameter")
    script(st, fn sql ->
      cond do
        sql =~ "_v_table_xdb" -> {:send, err("Permission denied on \"_V_TABLE_XDB\".")}
        sql =~ "_v_database" -> {:send, text(Catalog.query_row("databases", [11, 2])["columns"], [["DB1", "o", "1", "s", "e"]])}
        true -> {:send, err("out of memory")}
      end
    end)
    check("another error in a database raises", raised(fn -> Catalog.all_databases(c, "tables") end) =~ "failed in database \"DB1\": ")
    # Only the cross-database view fails here: a fallback would give rows.
    script(st, fn sql ->
      cond do
        sql =~ "_v_table_xdb" -> {:send, err("out of memory")}
        sql =~ "_v_database" -> {:send, text(Catalog.query_row("databases", [11, 2])["columns"], [["DB1", "o", "1", "s", "e"]])}
        true -> {:send, text(tcols, [trow_vals.("T1")])}
      end
    end)
    m = raised(fn -> Catalog.all_databases(c, "tables") end)
    check("another error of the cross-database view raises, with no fallback", is_binary(m) and m =~ "out of memory", inspect(m))

    # ddl/3 end to end: the driver reads each source of the object.
    vrow = Catalog.query_row("view", [11, 2])
    script(st, fn sql ->
      if sql =~ "_v_view",
        do: {:send, text(vrow["columns"], [["DB", "ADMIN", "V1", "o", nil, "SELECT 1;", "VIEW"]])},
        else: {:send, err("unexpected")}
    end)
    check("ddl/3 reads the view and gives its statement",
          Catalog.ddl(c, :view, schema: "ADMIN", view: "V1") == ["CREATE OR REPLACE VIEW \"ADMIN\".\"V1\" AS\nSELECT 1;"],
          inspect(raised(fn -> Catalog.ddl(c, :view, schema: "ADMIN", view: "V1") end)))
    check("ddl/3 with a parameter that the object does not have raises",
          raised(fn -> Catalog.ddl(c, :view, schema: "ADMIN", relation: "V1") end) =~ "has no parameter relation")
    check("ddl/3 of an unknown kind raises", raised(fn -> Catalog.ddl(c, :index, schema: "A") end) =~ "no active row for DDL object \"index\"")
    script(st, fn _ -> {:send, err("Permission denied")} end)
    check("ddl/3 raises when a source read fails", raised(fn -> Catalog.ddl(c, :view, schema: "ADMIN", view: "V1") end) =~ "Permission denied")
    SmartWire.close(c)
    IO.puts("pass #1039")
  end
end

Catalog1039Test.run()
