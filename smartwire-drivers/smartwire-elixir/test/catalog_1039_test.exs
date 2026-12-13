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

    # 3b. The DDL export gives the statements and the query calls of the
    # reference reader (the rows of each call are replayed from the case).
    bad =
      for c <- cases["exports"] do
        {:ok, replay} = Agent.start_link(fn -> c["calls"] end)
        opts = c["args"]

        # The order of the reads of ONE object is free (the source map has
        # no order); the set of calls must be the set of the reference.
        fetch = fn key, p ->
          case Agent.get_and_update(replay, fn calls ->
                 case Enum.split_while(calls, fn [k, params, _] -> {k, params} != {key, p} end) do
                   {before, [[_, _, rows] | rest]} -> {{:ok, rows}, before ++ rest}
                   {_, []} -> {:unexpected, calls}
                 end
               end) do
            {:ok, rows} -> rows
            :unexpected -> raise SmartWire.Error, message: "unexpected call #{inspect({key, p})}"
          end
        end

        got = raised(fn -> Catalog.export(Catalog.doc(), Catalog.parse_version(c["version"]), opts["schema"], opts["database"], opts["objects"], fetch) end)
        left = Agent.get(replay, & &1)

        case {c["error"], c["statements"], got} do
          {nil, want, {:no_error, want}} when left == [] -> nil
          {e, nil, m} when is_binary(e) and is_binary(m) and left == [] -> nil
          other -> other
        end
      end
      |> Enum.reject(&is_nil/1)

    check("export_ddl gives the statements and the query calls of the reference reader (#{length(cases["exports"])} cases)",
          bad == [] and length(cases["exports"]) >= 20, inspect(Enum.take(bad, 1), limit: :infinity))
    check("the export cases hold the errors: empty filter, plain string, unknown kind, no such schema, empty schema",
          Enum.count(cases["exports"], & &1["error"]) >= 10)
    check("the export sorts OBJID as a number: T_OLD (99) comes before T_NEW (300001)",
          (fn ->
             stm = Enum.find(cases["exports"], &(&1["args"] == %{"schema" => "ADMIN"}))["statements"]
             idx = fn n -> Enum.find_index(stm, &String.contains?(&1, "\"" <> n <> "\"")) end
             idx.("T_OLD") < idx.("T_SAME") and idx.("T_SAME") < idx.("T_NEW")
           end).())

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
        sql =~ "identifier_case" -> {:send, text(["IDENTIFIER_CASE"], [["UPPERCASE"]])}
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
    check("the version query and the identifier_case query run once, then the SQL of the file goes to the server",
          match?([v, i, ^want] when is_binary(v) and is_binary(i), seen(st)) and hd(seen(st)) =~ "version()" and
            Enum.at(seen(st), 1) == "SELECT identifier_case", inspect(seen(st)))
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

    # 7. The new named functions: each builds the SQL of its query row.
    named = [
      {:table_sizes, "table_sizes", [table_pattern: "T1"]},
      {:sessions, "sessions", [user_pattern: "U%"]},
      {:running_queries, "running_queries", []},
      {:query_history, "query_history", [database_pattern: "D1"]},
      {:users, "users", [user_pattern: "U1"]},
      {:groups, "groups", [group_pattern: "G1"]},
      {:group_members, "group_members", [group_pattern: "G1", user_pattern: "U1"]},
      {:functions, "functions", [function_pattern: "F1", min_objid: 0]},
      {:aggregates, "aggregates", [aggregate_pattern: "A1", min_objid: 0]},
      {:objects, "objects", [object_pattern: "O1", objtype_pattern: "VIEW"]},
      {:plain_views, "plain_views", [view_pattern: "V1"]},
      {:external_table, "external_table", [schema: "ADMIN", relation: "E1"]}
    ]

    {port2, st2} = start(fn sql ->
      cond do
        sql =~ "version()" -> {:send, text(["VERSION"], [[@version]])}
        sql =~ "identifier_case" -> {:send, text(["IDENTIFIER_CASE"], [["UPPERCASE"]])}
        true -> {:send, text(["A"], [])}
      end
    end)

    {:ok, c2} = connect(port2)

    for {fun, key, params} <- named do
      script(st2, fn sql ->
        row = Catalog.query_row(key, [11, 2])
        # one row of text for every column of the file
        cond do
          sql =~ "version()" -> {:send, text(["VERSION"], [[@version]])}
          sql =~ "identifier_case" -> {:send, text(["IDENTIFIER_CASE"], [["UPPERCASE"]])}
          true -> {:send, text(row["columns"], [Enum.map(row["columns"], fn _ -> nil end)])}
        end
      end)

      clear(st2)
      rows = apply(Catalog, fun, [c2, params])
      {want, cols} = Catalog.build(Catalog.query_row(key, [11, 2]), Map.new(params, fn {k, v} -> {to_string(k), v} end))
      sent = Enum.reject(seen(st2), &(&1 =~ "version()" or &1 =~ "identifier_case"))
      check("#{fun}/2 sends the SQL of the file row #{key} and returns rows as maps",
            sent == [want] and match?([%{}], rows) and Map.keys(hd(rows)) |> Enum.sort() == Enum.sort(cols), inspect({sent, want}))
    end

    # Rows that are NULL stay nil, an empty list stays [] (empty_means), and
    # the exact lookup of an external table that is not there raises.
    script(st2, fn sql ->
      if sql =~ "version()", do: {:send, text(["VERSION"], [[@version]])}, else: {:send, text(["A"], [])}
    end)
    check("sessions/2 with no row gives [] (a user without ADMIN: a short list is valid)", Catalog.sessions(c2) == [])
    check("external_table/2 of an external table that is not there raises",
          raised(fn -> Catalog.external_table(c2, schema: "ADMIN", relation: "NONE") end) =~ "found no row: no such object")
    check("external_table/2 needs the relation", is_binary(raised(fn -> Catalog.external_table(c2, schema: "ADMIN") end)))
    check("the external table DDL of a TEXT table is a kind of ddl/3",
          raised(fn -> Catalog.ddl(c2, :external_table, schema: "ADMIN", relation: "NONE") end) =~ "no external_table")

    # 8. export_ddl/3 end to end on the fake appliance.
    schemas_row = Catalog.query_row("schemas", [11, 2])
    sch = fn names -> text(schemas_row["columns"], for(n <- names, do: ["DB1", n, "o", "1"])) end

    script(st2, fn sql ->
      cond do
        sql =~ "version()" -> {:send, text(["VERSION"], [[@version]])}
        sql =~ "identifier_case" -> {:send, text(["IDENTIFIER_CASE"], [["UPPERCASE"]])}
        sql =~ "_v_schema" -> {:send, sch.(["ADMIN", "ADMIN2"])}
        true -> {:send, text(["A"], [])}
      end
    end)

    clear(st2)
    check("export_ddl/3 of an existing schema with no object of the six kinds gives []", Catalog.export_ddl(c2, "ADMIN") == [])
    sent = seen(st2)
    check("it reads the schema check with the exact name first, then one list per kind in the order of the file",
          Enum.at(sent, 0) =~ "_v_schema" and Enum.at(sent, 0) =~ "schema LIKE 'ADMIN'" and length(Enum.filter(sent, &(&1 =~ "_v_sequence"))) == 1 and
            length(sent) == 1 + length(Catalog.doc()["ddl"]["export"]["order"]), inspect(sent))
    check("the schema is a literal in the SQL and a name that is not there raises, never []",
          raised(fn -> Catalog.export_ddl(c2, "\"admin\"") end) =~ "found no schema \"admin\"")
    check("a schema name that is a LIKE match only (AD_MIN) raises: the check needs the exact name",
          raised(fn -> Catalog.export_ddl(c2, "AD_MIN") end) =~ "found no schema")
    clear(st2)
    check("an empty schema raises and nothing is sent", raised(fn -> Catalog.export_ddl(c2, "") end) =~ "needs a schema" and seen(st2) == [])
    check("a schema that is no text raises", raised(fn -> Catalog.export_ddl(c2, :admin) end) =~ "needs a schema")
    check("an empty objects filter raises", raised(fn -> Catalog.export_ddl(c2, "ADMIN", objects: []) end) =~ "objects is empty")
    check("a plain text for objects raises", raised(fn -> Catalog.export_ddl(c2, "ADMIN", objects: "view") end) =~ "must be a list")
    check("an unknown kind raises and names it", raised(fn -> Catalog.export_ddl(c2, "ADMIN", objects: [:index]) end) =~ "no active row for index")
    check("an unknown option raises", raised(fn -> Catalog.export_ddl(c2, "ADMIN", object: [:view]) end) =~ "no option object")
    check("kinds fold to lower case and atoms work", Catalog.export_ddl(c2, "ADMIN", objects: ["TABLE", :View]) == [])

    # The order comes from the data: a file with the rows in another
    # rule_order, and an inactive row, gives another order and no DDL change.
    d = Catalog.doc()
    order = d["ddl"]["export"]["order"]
    swapped = for r <- order, do: (if r["object"] == "synonym", do: %{r | "rule_order" => 1}, else: if(r["object"] == "sequence", do: %{r | "is_active" => false}, else: r))
    d2 = put_in(d, ["ddl", "export", "order"], swapped)
    listed = fn doc ->
      {:ok, a} = Agent.start_link(fn -> [] end)
      fetch = fn key, _p ->
        Agent.update(a, &[key | &1])
        if key == "schemas", do: [%{"schema" => "ADMIN"}], else: []
      end
      Catalog.export(doc, [11, 2], "ADMIN", nil, nil, fetch)
      Agent.get(a, &Enum.reverse/1)
    end
    check("the export order is read from the file: a new rule_order moves synonym first, an inactive row drops sequence",
          listed.(d) == ["schemas", "sequences", "tables", "tables", "plain_views", "procedures", "synonyms"] and
            listed.(d2) == ["schemas", "synonyms", "tables", "tables", "plain_views", "procedures"], inspect({listed.(d), listed.(d2)}))
    d3 = put_in(d, ["ddl", "export", "order"], for(r <- order, do: if(r["object"] == "view", do: %{r | "min_nps" => "12"}, else: r)))
    check("a row outside the server version is not listed, and asking for its kind is an error",
          "plain_views" not in listed.(d3) and
            raised(fn -> Catalog.export(d3, [11, 2], "ADMIN", nil, ["view"], fn _, _ -> [] end) end) =~ "no active row for view")
    check("a file with no schema_check is an error",
          raised(fn -> Catalog.export(Map.update!(d, "ddl", &Map.delete(&1, "export")), [11, 2], "ADMIN", nil, nil, fn _, _ -> [] end) end) =~ "no ddl.export order")

    # A guard that refuses a listed object is an error that names the object:
    # the export stops, it never skips the object.
    ext_listing = fn ->
      cols = Catalog.query_row("tables", [11, 2])["columns"]
      Map.new(cols, fn cn -> {cn, nil} end) |> Map.merge(%{"database" => "DB1", "schema" => "ADMIN", "tablename" => "E_FIXED", "objtype" => "EXTERNAL TABLE", "objid" => "5"})
    end
    ecols = Catalog.query_row("external_table", [11, 2])["columns"]
    erow = Map.new(ecols, fn cn -> {cn, nil} end) |> Map.merge(%{"database" => "DB1", "schema" => "ADMIN", "tablename" => "E_FIXED", "format" => "FIXED", "compress" => "FALSE", "other_options" => "NONE", "dataobject_quote" => "NO", "dataobject" => "/x"})
    guard_fetch = fn key, _p ->
      case key do
        "schemas" -> [%{"schema" => "ADMIN"}]
        "tables" -> [ext_listing.()]
        "external_table" -> [erow]
        "columns" -> [Map.new(Catalog.query_row("columns", [11, 2])["columns"], fn cn -> {cn, nil} end) |> Map.merge(%{"attnum" => "1", "attname" => "X", "format_type" => "INTEGER", "attnotnull" => "f"})]
        _ -> []
      end
    end
    m = raised(fn -> Catalog.export(Catalog.doc(), [11, 2], "ADMIN", nil, ["external_table"], guard_fetch) end)
    check("a fixed-length external table stops the export and the error names the table and the guard",
          is_binary(m) and m =~ "DDL export of external_table" and m =~ "E_FIXED" and m =~ "format is \"FIXED\"", inspect(m))
    ok_row = %{erow | "format" => "TEXT"}
    ok = raised(fn -> Catalog.export(Catalog.doc(), [11, 2], "ADMIN", nil, ["external_table"], fn k, p -> if k == "external_table", do: [ok_row], else: guard_fetch.(k, p) end) end)
    check("the same table with format TEXT does not trip the guard (the guard test can fail)", match?({:no_error, _}, ok) or not (is_binary(ok) and ok =~ "format is"), inspect(ok))
    # A listed object that is gone at render time is an error too.
    gone = raised(fn -> Catalog.export(Catalog.doc(), [11, 2], "ADMIN", nil, ["external_table"], fn k, p -> if k == "external_table", do: [], else: guard_fetch.(k, p) end) end)
    check("a listed object that is gone stops the export and is named", is_binary(gone) and gone =~ "E_FIXED" and gone =~ "no such object", inspect(gone))
    # The list read fails: the error propagates, no partial list.
    script(st2, fn sql ->
      cond do
        sql =~ "version()" -> {:send, text(["VERSION"], [[@version]])}
        sql =~ "identifier_case" -> {:send, text(["IDENTIFIER_CASE"], [["UPPERCASE"]])}
        sql =~ "_v_schema" -> {:send, sch.(["ADMIN"])}
        sql =~ "_v_table" -> {:send, err("Permission denied")}
        true -> {:send, text(["A"], [])}
      end
    end)
    check("a failed list read raises and never gives a partial export", raised(fn -> Catalog.export_ddl(c2, "ADMIN") end) =~ "Permission denied")
    SmartWire.close(c2)
    IO.puts("pass #1039")
  end
end

Catalog1039Test.run()
