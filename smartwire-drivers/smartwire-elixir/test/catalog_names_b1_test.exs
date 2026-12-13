# Test for the names rule of the catalog (CATALOG-AND-LOAD.md section 5.1):
#   - fold_name/3: a plain name folds with the identifier_folds row of the
#     identifier_case (upper or lower); a name in double quotes keeps its case
#     ("" is one quote); a quote that is not closed, a lone quote and a value
#     that is no text are errors; an identifier_case with no row is an error;
#     the fold works on each character (icx_straße stays ICX_STRAßE);
#   - every named catalog function folds a plain name and a plain LIKE pattern,
#     and the generic fetch/3 does not;
#   - identifier_case is read once for each connection, and a call with only
#     quoted names sends no identifier_case query;
#   - keys/2 of a table that is not there raises (not "no keys");
#   - export_ddl/3 and ddl/3 fold schema, database and object name.
#
# Offline: a loopback fake appliance (test/support/scripted_nps.exs).
# Run: elixir test/catalog_names_b1_test.exs
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("../lib/smart_wire.ex", __DIR__)
Code.require_file("support/scripted_nps.exs", __DIR__)

defmodule CatalogNamesB1Test do
  import ScriptedNps
  alias SmartWire.Catalog

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok names #{name}")
    else
      IO.puts("FAIL names #{name} #{detail}")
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

  # A fake appliance with the given identifier_case. Each other query gets
  # the rows that rows_for.(sql) says (default: none).
  def server(ic, rows_for \\ fn _ -> nil end) do
    {port, st} =
      start(fn sql ->
        cond do
          sql =~ "version()" -> {:send, text(["VERSION"], [[@version]])}
          sql =~ "SELECT identifier_case" -> {:send, text(["IDENTIFIER_CASE"], ic)}
          true ->
            case rows_for.(sql) do
              nil -> {:send, text(["A"], [])}
              {cols, rows} -> {:send, text(cols, rows)}
            end
        end
      end)

    {:ok, c} = connect(port)
    {c, st}
  end

  def count(st, what), do: Enum.count(seen(st), &(&1 =~ what))

  def run do
    Logger.configure(level: :error)
    doc = Catalog.doc()

    # 1. The fold function.
    f = fn case_name, t -> Catalog.fold_name(doc, case_name, t) end
    check("a plain name folds to upper case on an UPPERCASE system", f.("UPPERCASE", "admin") == "ADMIN")
    check("a plain name folds to lower case on a LOWERCASE system", f.("LOWERCASE", "ADMIN") == "admin")
    check("a quoted name keeps its case", f.("UPPERCASE", ~s("MixedCase")) == "MixedCase")
    check("a quoted name needs no identifier_case", f.(nil, ~s("MixedCase")) == "MixedCase")
    check("\"\" is one quote", f.("UPPERCASE", ~s("a""b")) == ~s(a"b))
    check("a single quote inside a quoted name is fine", f.("UPPERCASE", ~s("O'Brien")) == "O'Brien")
    check("a plain name keeps its single quote and is folded", f.("UPPERCASE", "o'brien") == "O'BRIEN")
    check("the fold works on each character: icx_straße is ICX_STRAßE, not ICX_STRASSE", f.("UPPERCASE", "icx_straße") == "ICX_STRAßE")
    check("the lower fold keeps a dotted capital I (its lower form has two characters)", f.("LOWERCASE", "İA") == "İa")
    check("an empty plain name stays empty", f.("UPPERCASE", "") == "")
    for bad <- [~s("abc), ~s("a"b"), ~s("), ~s("abc"d")] do
      check("the quoted name #{bad} is an error", raised(fn -> f.("UPPERCASE", bad) end) =~ "is not complete")
    end
    check("a name that is no text is an error", raised(fn -> f.("UPPERCASE", 5) end) =~ "a name must be text")
    check("an unknown identifier_case is an error, never a guess", raised(fn -> f.("MIXED", "abc") end) =~ "no active identifier_folds row")
    check("a plain name with no identifier_case is an error", raised(fn -> f.(nil, "abc") end) =~ "no active identifier_folds row")
    off = %{doc | "identifier_folds" => %{doc["identifier_folds"] | "rows" => Enum.map(doc["identifier_folds"]["rows"], &%{&1 | "is_active" => false})}}
    check("an inactive row does not count", raised(fn -> Catalog.fold_name(off, "UPPERCASE", "a") end) =~ "no active identifier_folds row")
    swapped = %{doc | "identifier_folds" => %{doc["identifier_folds"] | "rows" => Enum.map(doc["identifier_folds"]["rows"], &if(&1["identifier_case"] == "UPPERCASE", do: %{&1 | "fold" => "lower"}, else: &1))}}
    check("the fold is data: a row that says lower gives lower case on UPPERCASE", Catalog.fold_name(swapped, "UPPERCASE", "ABC") == "abc")

    # 2. A named function folds a plain name and a plain pattern.
    {c, st} = server([["UPPERCASE"]])
    Catalog.tables(c, schema_pattern: "admin", table_pattern: "icx_t%", objtype_pattern: "table")
    sql = Enum.at(seen(st), 2)
    check("tables/2 folds a plain schema and a plain LIKE pattern", sql =~ "schema LIKE 'ADMIN'" and sql =~ "tablename LIKE 'ICX_T%'", sql)
    check("an object type is not a name: it stays as it is", sql =~ "objtype LIKE 'table'", sql)
    Catalog.tables(c, schema_pattern: ~s("admin"), table_pattern: ~s("Mixed_%"))
    sql = List.last(seen(st))
    check("a quoted pattern keeps its case", sql =~ "schema LIKE 'admin'" and sql =~ "tablename LIKE 'Mixed_%'", sql)
    check("identifier_case is read once for the connection", count(st, "SELECT identifier_case") == 1, inspect(seen(st)))
    Catalog.tables(c, table_pattern: "icx_straße")
    check("a plain name with ß folds per character", List.last(seen(st)) =~ "ICX_STRAßE", List.last(seen(st)))
    SmartWire.close(c)
    run2()
  end

  def run2 do
    # 3. The exact lookups fold the name.
    {c, st} = server([["UPPERCASE"]])
    m = raised(fn -> Catalog.columns(c, schema: "admin", relation: "t1") end)
    sql = List.last(seen(st))
    check("columns/2 folds schema and relation (and a missing relation raises)", sql =~ "schema = 'ADMIN'" and sql =~ "= 'T1'" and m =~ "no such object", sql <> " / " <> inspect(m))
    raised(fn -> Catalog.columns(c, schema: ~s("a"), relation: ~s("b")) end)
    check("a quoted name keeps its case in an exact lookup", List.last(seen(st)) =~ "schema = 'a'" and List.last(seen(st)) =~ "= 'b'")
    Catalog.databases(c, database_pattern: "sw%")
    check("databases/2 folds its pattern", List.last(seen(st)) =~ "'SW%'", List.last(seen(st)))
    Catalog.users(c, user_pattern: "ad%")
    check("users/2 folds its pattern", List.last(seen(st)) =~ "'AD%'", List.last(seen(st)))
    SmartWire.close(c)

    # 4. A call with only quoted names sends no identifier_case query; the
    # generic fetch/3 does not fold.
    {c, st} = server([["UPPERCASE"]])
    raised(fn -> Catalog.columns(c, schema: ~s("a"), relation: ~s("b")) end)
    check("a fully quoted call sends no identifier_case query", count(st, "SELECT identifier_case") == 0, inspect(seen(st)))
    Catalog.fetch(c, "tables", schema_pattern: "admin")
    check("fetch/3 does not fold: the name goes as it is, and no identifier_case query", List.last(seen(st)) =~ "schema LIKE 'admin'" and count(st, "SELECT identifier_case") == 0, inspect(seen(st)))
    SmartWire.close(c)

    # 5. A LOWERCASE system folds to lower case.
    {c, st} = server([["LOWERCASE"]])
    raised(fn -> Catalog.columns(c, schema: "ADMIN", relation: "T1") end)
    check("a LOWERCASE server folds to lower case", List.last(seen(st)) =~ "schema = 'admin'" and List.last(seen(st)) =~ "= 't1'", List.last(seen(st)))
    SmartWire.close(c)

    # 6. An unknown or broken identifier_case is an error before the query.
    {c, st} = server([["MIXED"]])
    m = raised(fn -> Catalog.tables(c, schema_pattern: "admin") end)
    check("an unknown identifier_case is an error and the list query is not sent", m =~ "no active identifier_folds row" and count(st, "_v_table") == 0, inspect({m, seen(st)}))
    SmartWire.close(c)
    {c, st} = server([])
    m = raised(fn -> Catalog.tables(c, schema_pattern: "admin") end)
    check("an identifier_case query with no row is an error", is_binary(m) and m =~ "identifier_case", inspect(m))
    check("and the list query is not sent", count(st, "_v_table") == 0)
    SmartWire.close(c)

    # 7. keys/2 of a table that is not there raises; of a table with no key it gives four empty lists.
    trow = Catalog.query_row("table", [11, 2])
    present = fn sql -> if sql =~ "_v_table ", do: {trow["columns"], [Enum.map(trow["columns"], fn _ -> "x" end)]} end
    {c, st} = server([["UPPERCASE"]])
    m = raised(fn -> Catalog.keys(c, schema: "admin", relation: "nope") end)
    check("keys/2 of a table that is not there raises a not-found error", is_binary(m) and m =~ "no such object", inspect(m))
    check("and no key query is sent", Enum.count(seen(st), &(&1 =~ "_v_relation_key")) == 0 and Enum.all?(seen(st), &(&1 =~ "version()" or &1 =~ "identifier_case" or &1 =~ "_v_table")), inspect(seen(st)))
    check("the table query had the folded names", List.last(seen(st)) =~ "schema = 'ADMIN'" and List.last(seen(st)) =~ "= 'NOPE'", List.last(seen(st)))
    SmartWire.close(c)
    {c, st} = server([["UPPERCASE"]], present)
    k = Catalog.keys(c, schema: "admin", relation: "t1")
    check("keys/2 of an existing table with no key gives four empty lists",
          k == %{primary_key: [], unique_keys: [], foreign_keys: [], referencing_keys: []}, inspect(k))
    check("and it sent the table query, then the four key queries",
          Enum.count(seen(st), &(&1 =~ "_v_relation_key")) >= 1 and length(seen(st)) >= 7, inspect(seen(st)))
    SmartWire.close(c)

    # 8. ddl/3 and export_ddl/3 fold.
    {c, st} = server([["UPPERCASE"]])
    raised(fn -> Catalog.ddl(c, :view, schema: "admin", view: "v1") end)
    check("ddl/3 folds the schema and the object name", List.last(seen(st)) =~ "'ADMIN'" and List.last(seen(st)) =~ "'V1'", List.last(seen(st)))
    m = raised(fn -> Catalog.export_ddl(c, "admin", database: "swtest") end)
    sent = List.last(seen(st))
    check("export_ddl/3 folds the schema and the database (the export of admin is the export of ADMIN)",
          sent =~ "\"SWTEST\".._v_schema" and sent =~ "'ADMIN'" and m =~ "found no schema \"ADMIN\"", inspect({sent, m}))
    m = raised(fn -> Catalog.export_ddl(c, ~s("admin")) end)
    check("export_ddl/3 of a quoted lower-case schema is not found on an UPPERCASE system", m =~ "found no schema \"admin\"", inspect(m))
    clear(st)
    check("export_ddl/3 with an empty schema raises and sends nothing", raised(fn -> Catalog.export_ddl(c, "") end) =~ "needs a schema" and seen(st) == [])
    check("export_ddl/3 with an incomplete quoted schema raises", raised(fn -> Catalog.export_ddl(c, ~s("abc)) end) =~ "is not complete")
    r = raised(fn -> Catalog.all_databases(c, "tables", schema_pattern: "admin") end)
    check("all_databases/3 folds the patterns of the caller", List.last(seen(st)) =~ "schema LIKE 'ADMIN'", inspect({r, List.last(seen(st))}))
    SmartWire.close(c)

    # 9. fold_name/2 (the connection) is the function for the load: it reads
    # identifier_case only for a plain name.
    {c, st} = server([["UPPERCASE"]])
    check("fold_name/2 folds a plain name with the case of the server", Catalog.fold_name(c, "abc") == "ABC")
    check("fold_name/2 keeps a quoted name", Catalog.fold_name(c, ~s("aBc")) == "aBc")
    check("it read identifier_case once", count(st, "SELECT identifier_case") == 1)
    SmartWire.close(c)
    {c, st} = server([["UPPERCASE"]])
    check("fold_name/2 of a quoted name reads nothing from the server", Catalog.fold_name(c, ~s("aBc")) == "aBc" and seen(st) == [])
    SmartWire.close(c)

    IO.puts("pass names")
  end
end

CatalogNamesB1Test.run()
