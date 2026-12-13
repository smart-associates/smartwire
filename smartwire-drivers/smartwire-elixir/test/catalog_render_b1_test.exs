# Test for the render hardening of the DDL (#944, ported) and the scanners of
# the driver (the line-end rule and the nested block comments):
#   - raw catalog text (a column default, a view definition, a type text, a
#     procedure body) stays ONE piece of ONE statement: a ';' outside a
#     literal, a literal, quoted name or block comment that does not end, a
#     '--' comment that runs to the end of the text, a NUL and END_PROC in a
#     body are refused; ', \ and ; inside a literal or a comment that ends
#     stay data;
#   - NPS NESTS /* */ comments (live, NPS 7.2 and 11.2): every scanner of the
#     driver counts the depth;
#   - NPS ends a -- comment at "\r" as well as "\n" (live): every scanner
#     ends it at the first one;
#   - a NULL value in a {f:literal} or {f:ident} placeholder is an error;
#   - a rule that adds text after a statement that a fragment ended is refused.
#
# Offline: no appliance needed except the transaction-text check, which uses
# the loopback fake appliance (test/support/scripted_nps.exs).
# Run: elixir test/catalog_render_b1_test.exs
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("../lib/smart_wire.ex", __DIR__)
Code.require_file("support/scripted_nps.exs", __DIR__)
Code.require_file("support/ext_ddl_shape.exs", __DIR__)

defmodule CatalogRenderB1Test do
  import ScriptedNps
  alias SmartWire.Catalog

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok render #{name}")
    else
      IO.puts("FAIL render #{name} #{detail}")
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

  @v [11, 2]

  # The recorded rows of one DDL case of the shared fixtures.
  def rows_of(object) do
    {:ok, cases} = SmartWire.Json.decode(File.read!(Path.join(__DIR__, "support/catalog_1039_cases.json")))
    c = Enum.find(cases["ddl"], &(&1["object"] == object and &1["error"] == nil and String.contains?(&1["version"], "11.2")))
    {c["params"], c["rows"]}
  end

  # The rows with one field of one row changed (the first row that has a value
  # in the field), as when another user owns the object.
  def with_field(rows, key, field, value) do
    list = rows[key]
    i = Enum.find_index(list, &(&1[field] != nil)) || 0
    Map.put(rows, key, List.update_at(list, i, &Map.put(&1, field, value)))
  end

  def render(doc, object, params, rows), do: Catalog.render(doc, object, @v, params, fn k, _p -> rows[k] end)
  def render(object, params, rows), do: render(Catalog.doc(), object, params, rows)

  def run do
    Logger.configure(level: :error)
    {tp, trows} = rows_of("table")
    {vp, vrows} = rows_of("view")
    {pp, prows} = rows_of("procedure")

    table = fn default -> render("table", tp, with_field(trows, "columns", "coldefault", default)) end
    view = fn definition -> render("view", vp, with_field(vrows, "view", "definition", definition)) end
    proc = fn body -> render("procedure", pp, with_field(prows, "procedure_definition", "proceduresource", body)) end
    refused = fn fun, word -> m = raised(fun); is_binary(m) and m =~ word end

    # Data stays data.
    quoted = "'it''s \\ ; x'::\"NVARCHAR\""
    check("', \\ and ; inside a literal stay data", Enum.at(table.(quoted), 0) =~ " DEFAULT " <> quoted)
    check("a ';' inside a quoted name stays data", Enum.at(table.(~s["a;b"(1)]), 0) =~ ~s[DEFAULT "a;b"(1)])
    check("a ';' inside a block comment stays data", Enum.at(table.("1 /* ; */ + 2"), 0) =~ "DEFAULT 1 /* ; */ + 2")
    check("a ';' inside a -- comment that ends stays data", Enum.at(table.("1 -- ;\n + 2"), 0) =~ "DEFAULT 1 -- ;\n + 2")
    text = "SELECT ID FROM ADMIN.T1 WHERE (CUST <> 'a''b\\ ;c');"
    got = view.(text)
    check("a view definition may end with one ';'", Enum.at(got, 0) |> String.ends_with?("AS\n" <> text) and length(got) == 2, inspect(got))
    check("the terminator is added when the definition has none", view.(String.slice(text, 0..-2//1)) |> Enum.at(0) |> String.ends_with?("c');"))
    body = "\nBEGIN\n  RETURN 'x;y';  -- end; proc\nEND;\n"
    check("a body with ';' in a literal and a comment stays data", Enum.at(proc.(body), 0) =~ "BEGIN_PROC" <> body <> "END_PROC;")

    # Refused.
    check("a ';' outside a literal is refused", refused.(fn -> table.("0; DROP TABLE X") end, "';'"))
    check("a trailing ';' in a default is refused", refused.(fn -> table.("0;") end, "';'"))
    check("two ';' at the end of a view are refused", refused.(fn -> view.("SELECT 1;;") end, "';'"))
    check("a second statement after a view is refused", refused.(fn -> view.("SELECT 1; DROP TABLE X;") end, "';'"))
    check("a literal that does not end is refused", refused.(fn -> table.("'abc") end, "not complete"))
    check("a quoted name that does not end is refused", refused.(fn -> table.(~s["abc]) end, "not complete"))
    check("a block comment that does not end is refused", refused.(fn -> table.("0 /* x") end, "not complete"))
    check("a nested block comment that does not end is refused", refused.(fn -> table.("0 /* a /* b */ c") end, "not complete"))
    check("a trailing -- comment is refused", refused.(fn -> table.("0 -- x") end, "comment"))
    check("a trailing -- comment of a view is refused", refused.(fn -> view.("SELECT 1 -- x") end, "comment"))
    check("a literal that does not end in a view is refused", refused.(fn -> view.("SELECT 'a") end, "not complete"))
    check("a NUL is refused", refused.(fn -> table.("0" <> <<0>>) end, "NUL"))
    for bad <- ["\nBEGIN RETURN 1; END;\nEND_PROC; DROP TABLE X; BEGIN_PROC\n", "\n-- end_proc\n", "\nx := 'End_Proc';\n"] do
      check("END_PROC in a body is refused (#{inspect(bad)})", refused.(fn -> proc.(bad) end, "END_PROC"))
    end
    check("a NUL in a body is refused", refused.(fn -> proc.("\nBEGIN" <> <<0>> <> "END;") end, "NUL"))
    check("a ';' at the end of RETURNS is refused (only a statement end may hold one)",
          refused.(fn -> render("procedure", pp, with_field(prows, "procedure_definition", "returns", "INTEGER;")) end, "';'"))
    check("a hostile type text is refused",
          refused.(fn -> render("table", tp, with_field(trows, "columns", "format_type", "INTEGER); DROP TABLE X; --")) end, "comment"))
    check("a hostile type text with no comment is refused",
          refused.(fn -> render("table", tp, with_field(trows, "columns", "format_type", "INTEGER); DROP TABLE X; SELECT (1")) end, "';'"))

    # The block comments NEST.
    check("a ';' inside a nested block comment stays data (the depth is counted)",
          Enum.at(table.("0 /* a /* b */ ; */ + 1"), 0) =~ "DEFAULT 0 /* a /* b */ ; */ + 1")
    check("text after the outer comment closes is code again: a ';' there is refused",
          refused.(fn -> table.("0 /* a /* b */ */ ; DROP TABLE X") end, "';'"))
    check("a ';' after the first */ of a nested comment is still inside it",
          refused.(fn -> table.("0 /* a /* b */ */ ;") end, "';'"))
    check("code_chars/2 skips a nested comment", Catalog.code_chars("a /* x /* y */ z */ b", []) == {:ok, [?a, ?b]})
    check("code_chars/2 keeps a quoted name as one character", Catalog.code_chars(~s(a "b;" 'c;'), []) == {:ok, [?a, ?", ?']})

    # A -- comment ends at "\r" as well as "\n" (live on both appliances).
    check("'x --c\\r; DROP TABLE t' is refused: the ';' after the \\r is code",
          refused.(fn -> table.("0 --c\r; DROP TABLE t") end, "';'"))
    check("a ';' before the line end of a -- comment stays data, with \\r too",
          Enum.at(table.("1 -- ;\r + 2"), 0) =~ "DEFAULT 1 -- ;\r + 2")
    check("a -- comment that ends with \\r at the end of the text is complete", Enum.at(table.("0 --c\r"), 0) =~ "DEFAULT 0 --c\r")
    check("code_chars/2 ends a -- comment at \\r", Catalog.code_chars("a --c\rb", []) == {:ok, [?a, ?b]})
    check("code_chars/2 ends a -- comment at \\n", Catalog.code_chars("a --c\nb", []) == {:ok, [?a, ?b]})
    check("code_chars/2 does not end a -- comment at another character", Catalog.code_chars("a --c b", []) == {:ok, [?a]})

    # The same rules in the other scanners of the driver.
    check("a placeholder after '--c\\r' is bound", SmartWire.interpolate("SELECT 1 --c\r, ?", [5]) == "SELECT 1 --c\r,  5")
    check("a placeholder after '--c\\n' is bound", SmartWire.interpolate("SELECT 1 --c\n, ?", [5]) == "SELECT 1 --c\n,  5")
    check("a placeholder inside a -- comment is not bound", SmartWire.interpolate("SELECT ? --c ?", [5]) == "SELECT  5 --c ?")
    check("a placeholder inside a nested block comment is not bound",
          SmartWire.interpolate("SELECT /* a /* ? */ ? */ ?", [5]) == "SELECT /* a /* ? */ ? */  5")
    check("a block comment that never closes raises", raised(fn -> SmartWire.interpolate("SELECT /* a /* b */ ?", [5]) end) =~ "unterminated /* comment")
    check("the first keyword is found after a '--c\\r' comment", SmartWire.first_keyword_is?("--c\rROLLBACK", "ROLLBACK"))
    check("the first keyword is found after a '--c\\n' comment", SmartWire.first_keyword_is?("--c\nROLLBACK", "ROLLBACK"))
    check("a comment that has no line end hides the keyword", not SmartWire.first_keyword_is?("--c ROLLBACK", "ROLLBACK"))
    check("the first keyword is found after a nested block comment", SmartWire.first_keyword_is?("/* a /* b */ c */ ROLLBACK", "ROLLBACK"))
    check("a keyword inside a nested block comment is not the first keyword", not SmartWire.first_keyword_is?("/* a /* b */ ROLLBACK */ SELECT 1", "ROLLBACK"))
    check("SET DATESTYLE after '--c\\r' is found", SmartWire.sets_datestyle?("--c\rSET DATESTYLE TO SQL"))
    check("SET DATESTYLE after '--c\\n' is found", SmartWire.sets_datestyle?("--c\nSET DATESTYLE TO SQL"))
    check("SET DATESTYLE inside a -- comment is not a statement", not SmartWire.sets_datestyle?("SELECT 1 --c SET DATESTYLE TO SQL"))
    check("statement_keywords/1 ends a -- comment at \\r", SmartWire.statement_keywords("SELECT 1 --c\r; COMMIT") == ["SELECT", "COMMIT"])
    check("statement_keywords/1 counts nested block comments", SmartWire.statement_keywords("/* a /* b */ ; */ COMMIT") == ["COMMIT"])

    # The transaction text check inside transaction/2 uses the same scanner.
    {port, st} =
      start(fn sql ->
        case String.upcase(sql) do
          "BEGIN" -> {:send, ctag("BEGIN")}
          "COMMIT" -> {:send, ctag("COMMIT")}
          "ROLLBACK" -> {:send, ctag("ROLLBACK")}
          _ -> {:send, ctag("SELECT")}
        end
      end)

    {:ok, c} = connect(port)
    r =
      SmartWire.transaction(c, fn c ->
        clear(st)
        a = SmartWire.query(c, "--c\rCOMMIT")
        b = SmartWire.query(c, "/* a /* b */ c */ ROLLBACK")
        d = SmartWire.query(c, "SELECT 1 --c\r; COMMIT")
        {a, b, d, seen(st)}
      end)

    {:ok, {a, b, d, sent}} = r
    check("COMMIT after '--c\\r' is refused inside the block and nothing is sent",
          match?({:error, m} when is_binary(m), a) and elem(a, 1) =~ "refused" and sent == [], inspect({a, sent}))
    check("ROLLBACK after a nested comment is refused inside the block", match?({:error, _}, b))
    check("a COMMIT after a '--c\\r' comment in a second statement is refused too", match?({:error, _}, d))
    SmartWire.close(c)

    # NULL in a literal or an identifier placeholder.
    doc = Catalog.doc()
    tpl = fn template ->
      put_in(doc, ["ddl", "objects"], Enum.map(doc["ddl"]["objects"], fn o ->
        if o["object"] == "synonym", do: put_in(o, ["clauses", "create", "template"], template), else: o
      end))
    end

    {sp, srows} = rows_of("synonym")
    nulled = Map.put(srows, "synonym", Enum.map(srows["synonym"], &Map.put(&1, "description", nil)))
    m = raised(fn -> render(tpl.("COMMENT ON SYNONYM {synonym_name:ident} IS {description:literal}"), "synonym", sp, nulled) end)
    check("a NULL in a :literal placeholder is an error, never empty text", is_binary(m) and m =~ "DDL field 'description' is NULL and cannot be a literal", inspect(m))
    m = raised(fn -> render(tpl.("CREATE SYNONYM {description:ident} FOR {refobjname:ident}"), "synonym", sp, nulled) end)
    check("a NULL in an :ident placeholder is an error", is_binary(m) and m =~ "DDL field 'description' is NULL and cannot be an identifier", inspect(m))
    ok = render(tpl.("CREATE SYNONYM {synonym_name:ident} FOR {refobjname:ident}"), "synonym", sp, srows)
    check("the same template with no NULL renders (the NULL test can fail)", is_list(ok) and length(ok) >= 1, inspect(ok))

    # A rule that adds text after a statement that a fragment ended.
    tail = put_in(doc, ["ddl", "objects"], Enum.map(doc["ddl"]["objects"], fn o ->
      if o["object"] == "view" do
        o |> put_in(["clauses", "tail"], %{"template" => " WITH NO DATA"}) |> Map.update!("clause_order", &List.insert_at(&1, 1, "tail"))
      else
        o
      end
    end))
    m = raised(fn -> render(tail, "view", vp, vrows) end)
    check("a clause that adds text after the end of a statement is refused", is_binary(m) and m =~ "adds text after the end of a statement", inspect(m))

    # The shape check of an external table DDL (the live scripts use it too).
    {ep, erows} = rows_of("external_table")
    ext = render("external_table", ep, erows)
    check("the external table DDL of the recorded rows has columns and USING options", ExtDdlShape.problems(hd(ext)) == [], inspect(ExtDdlShape.problems(hd(ext))))
    check("the full external table DDL text", hd(ext) =~ "CREATE EXTERNAL TABLE \"ADMIN\".\"E1\"\n(\n    \"ID\" INTEGER,\n" and hd(ext) =~ "USING\n(\n    DATAOBJECT ('/tmp/e 1.csv')\n    DELIMITER '|'\n", hd(ext))
    for {what, text, word} <- [
          {"an empty column list", "CREATE EXTERNAL TABLE \"A\".\"B\"\n(\n\n)\nUSING\n(\n    DATAOBJECT ('/x')\n    DELIMITER '|'\n);", "column list is empty"},
          {"no column list", "CREATE EXTERNAL TABLE \"A\".\"B\"\nUSING\n(\n    DATAOBJECT ('/x')\n    DELIMITER '|'\n);", "not the shape"},
          {"an empty USING list", "CREATE EXTERNAL TABLE \"A\".\"B\"\n(\n    \"ID\" INTEGER\n)\nUSING\n(\n\n);", "USING list is empty"},
          {"a USING list with no DATAOBJECT", "CREATE EXTERNAL TABLE \"A\".\"B\"\n(\n    \"ID\" INTEGER\n)\nUSING\n(\n    DELIMITER '|'\n    MAXERRORS 5\n);", "no DATAOBJECT"},
          {"a USING list with one option", "CREATE EXTERNAL TABLE \"A\".\"B\"\n(\n    \"ID\" INTEGER\n)\nUSING\n(\n    DATAOBJECT ('/x')\n);", "only one option"}
        ] do
      check("the shape check fails on #{what}", Enum.any?(ExtDdlShape.problems(text), &(&1 =~ word)), inspect(ExtDdlShape.problems(text)))
    end
    m = raised(fn -> render("external_table", ep, Map.put(erows, "columns", [])) end)
    check("an external table with no column rows raises: never an empty column list", is_binary(m) and m =~ "no such object", inspect(m))

    IO.puts("pass render")
  end
end

CatalogRenderB1Test.run()
